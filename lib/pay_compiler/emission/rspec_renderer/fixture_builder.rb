# frozen_string_literal: true

module PayCompiler
  module Emission
    class RSpecFixtureBuilder
      UNDECLARED_STATUSES = RSpecRenderer::UNDECLARED_STATUSES
      NON_FINAL_STATUS = RSpecRenderer::NON_FINAL_STATUS

      def initialize(context)
        @context = context
      end

      def operation_attributes
        @operation_attributes ||= build_operation_attributes.freeze
      end

      def expected_request_payload
        @expected_request_payload ||= build_expected_payload.freeze
      end

      def build_operation_attributes
        example = request_example
        {
          id: default_external_id(example),
          amount: default_amount(example),
          currency: sample_currency(example),
          payout_requisite: default_requisite(example),
          provider_operation_id: default_provider_operation_id
        }
      end

      def sample_currency(example)
        # The operation belongs to the target platform, whose nominal Money
        # currency is authoritative. Provider examples may be nested or may
        # advertise several wire currencies; choosing the first one would make
        # the generated regression violate its own platform contract. The
        # contract resolves the whole chain, down to the reviewed registry when
        # no side of the compilation named a currency at all.
        context.fixture_currency(read_path(example, "currency"))
      end

      def request_example
        value = SchemaExamples.all(context.create_operation&.request_schema).first
        plain = Support.canonical(Support.plain(value || {}))
        plain.is_a?(Hash) ? plain : {}
      end

      def default_external_id(example)
        mapping = context.field_mappings.find { |field| field.source == "id" }
        value = mapping && read_path(example, mapping.target)
        candidate = value.nil? ? "op_example" : value.to_s
        maximum = integer_or_nil(context.external_id_max_length)
        maximum && candidate.length > maximum ? candidate[0, maximum] : candidate
      end

      def default_amount(example)
        mapping = context.field_mappings.find { |field| field.source == "amount" }
        raw = mapping && read_path(example, mapping.target)
        candidate = amount_from_example(raw)
        candidate = nil unless candidate&.finite? && candidate.positive?
        minimum = context.minimum_amount && BigDecimal(context.minimum_amount)
        minimum = nil unless minimum&.finite? && minimum.positive?
        return minimum if minimum && (candidate.nil? || candidate < minimum)

        candidate || BigDecimal("100")
      rescue ArgumentError, TypeError
        BigDecimal("100")
      end

      # A `{ value:, currency:, exponent: }` money object is the provider's own
      # encoding of a major-unit amount; anything numeric goes through the
      # compiled scale factor.
      def amount_from_example(raw)
        if raw.is_a?(Hash)
          value = read_path(raw, "value")
          exponent = read_path(raw, "exponent")
          return nil unless decimal?(value) && integer_like?(exponent)

          return BigDecimal(value.to_s) / (BigDecimal("10")**Integer(exponent))
        end
        return nil unless decimal?(raw)

        BigDecimal(decode_money(raw))
      end

      def default_requisite(example)
        requisite = {}
        context.field_mappings.each do |field|
          next unless field.source == "payout_requisite" || field.source.start_with?("payout_requisite.")

          value = read_path(example, field.target)
          next if value.nil?

          if field.source == "payout_requisite"
            requisite = requisite.merge(rewrap_requisite(value))
          else
            requisite = write_path(requisite, field.source.delete_prefix("payout_requisite."), value)
          end
        end
        requisite
      end

      # The service re-flattens `{ type => attributes }` into the provider's
      # discriminated shape, so the double stores the platform-side nesting -
      # under the same condition `normalize_requisite` unwraps it again. A
      # method the platform keeps flat is stored flat, which is the provider's
      # own shape already.
      def rewrap_requisite(value)
        return { "requisite" => value } unless value.is_a?(Hash)

        type = value["type"].to_s
        return value if type.empty? || !context.nests_requisite?(type)

        { type => value.reject { |key, _| key == "type" } }
      end

      def default_provider_operation_id
        operation = context.create_operation || context.status_operation
        path = context.response_provider_id_path(operation)
        candidates = context.response_pairs(operation).sort_by { |status, _| status.to_s }
        value = candidates.filter_map { |_status, response| read_path(response_example(response), path) }.first
        (value || "provider_operation_example").to_s
      end

      def build_expected_payload
        payload = {}
        context.field_mappings.each do |field|
          variable = Domain::SemanticFieldClassifier.configuration_variable(field.source)
          value = variable ? context.configuration_values.fetch(variable) : read_path(operation_attributes_hash, field.source)
          next if value.nil?

          value = transform_value(value, resolved_transform(field))
          payload = write_path(payload, field.target, value)
        end
        payload["currency"] ||= context.currencies.first if context.currencies.one?
        if context.default_recipient_type && payload["recipient"].is_a?(Hash)
          payload["recipient"]["type"] ||= context.default_recipient_type
        end
        compact_hash(payload)
      end

      def operation_attributes_hash
        operation_attributes.each_with_object({}) { |(key, value), output| output[key.to_s] = value }
      end

      def resolved_transform(field)
        return field.transform if field.transform

        last = field.target.split(".").last
        return "money" if last == "amount"
        return "recipient" if last == "recipient"

        nil
      end

      def transform_value(value, transform)
        return encode_money(value, operation_attributes_hash) if transform.to_s.match?(/money|minor|major|scale/i)
        return normalize_requisite(value) if transform.to_s == "recipient"

        value
      end

      def normalize_requisite(value)
        return value unless value.is_a?(Hash)

        candidate = value.keys.map(&:to_s).sort.find do |type|
          value[type].is_a?(Hash) && context.nests_requisite?(type)
        end
        return value unless candidate

        value.fetch(candidate).merge("type" => candidate)
      end

      def compact_hash(value)
        value.each_with_object({}) do |(key, item), output|
          compacted = item.is_a?(Hash) ? compact_hash(item) : item
          output[key] = compacted unless compacted.nil? || compacted == {}
        end
      end

      def callback_body(provider_status)
        body = callback_base_payload(provider_status)
        body = write_path(body, context.callback_status_path, provider_status) if context.callback_status_path
        body = write_path(body, context.callback_provider_id_path, callback_provider_id) if context.callback_provider_id_path
        event = callback_event_for(provider_status)
        body = write_path(body, context.callback_event_path, event) if event && context.callback_event_path
        body
      end

      # Prefer the provider's own example for that status before falling back to
      # the first one; the examples are contract evidence, not invented data.
      def callback_base_payload(provider_status)
        match = callback_example_payloads.find do |payload|
          read_path(payload, context.callback_status_path).to_s == provider_status.to_s
        end
        match || callback_example_payloads.first || {}
      end

      def callback_example_payloads
        @callback_example_payloads ||= SchemaExamples.all(context.callback_operation&.request_schema).filter_map do |payload|
          plain = Support.canonical(Support.plain(payload))
          plain if plain.is_a?(Hash)
        end
      end

      def callback_event_for(provider_status)
        events = context.callback_events
        return nil if events.empty?

        callback_event_matching(provider_status) || events.first
      end

      def callback_event_matching(provider_status)
        context.callback_events.find { |event| event.split(".").last == provider_status.to_s } ||
          context.callback_events.find { |event| event.include?(provider_status.to_s) }
      end

      def later_callback_status(current_platform)
        candidates = context.status_map.reject { |_provider, platform| platform == current_platform || platform == "unresolved" }
        ordered = candidates.sort_by do |provider, platform|
          [platform == NON_FINAL_STATUS ? 0 : 1, provider.to_s]
        end
        ordered.find do |provider, _platform|
          context.callback_events.empty? || callback_event_matching(provider)
        end&.reverse
      end

      def callback_provider_id
        @callback_provider_id ||= begin
          value = read_path(callback_example_payloads.first || {}, context.callback_provider_id_path)
          (value || operation_attributes[:provider_operation_id]).to_s
        end
      end

      # A provider status that maps to `platform`, preferring one the webhook
      # vocabulary can actually announce.
      def provider_status_for(platform)
        candidates = context.status_map.select { |_provider, mapped| mapped == platform }.keys
        return nil if candidates.empty?

        candidates.find { |candidate| context.callback_events.any? { |event| event.include?(candidate) } } || candidates.first
      end

      def preferred_provider_status
        provider_status_for(NON_FINAL_STATUS) || context.status_map.keys.first
      end

      # SPEC-EXAMPLE-001: a placeholder example ("example" for a string typed
      # amount) is not a decimal, so it is replaced by the compiled encoding of
      # the operation amount rather than crashing the generated extractor.
      def consistent_success_response(body, operation)
        values = {
          context.response_provider_id_path(operation) => operation_attributes[:provider_operation_id],
          context.response_platform_id_path(operation) => operation_attributes[:id],
          context.response_currency_path(operation) => operation_attributes[:currency]
        }
        output = values.reduce(body) do |candidate, (path, value)|
          path.to_s.empty? ? candidate : write_path(candidate, path, value)
        end
        amount_path = context.response_amount_path(operation)
        return output if amount_path.to_s.empty?

        encoded = encode_money(operation_attributes[:amount], operation_attributes_hash)
        currency_path = context.response_currency_path(operation).to_s
        if encoded.is_a?(Hash) && !currency_path.start_with?("#{amount_path}.")
          encoded = encoded[context.money_object_fields.fetch("value")]
        end
        write_path(output, amount_path, encoded)
      end

      def decoded_amount(body, path)
        value = read_path(body, path)
        return nil if value.nil? || !decimal?(value)

        decode_money(value, operation_attributes_hash)
      end

      def response_example(response)
        plain = Support.canonical(Support.plain(SchemaExamples.all(response).first || {}))
        plain.is_a?(Hash) ? plain : {}
      end

      def undeclared_status(codes)
        UNDECLARED_STATUSES.find { |code| !codes.include?(code) } || 599
      end

      def interpolated_status_path
        operation = context.status_operation
        return nil unless operation

        encoded = URI.encode_www_form_component(operation_attributes[:provider_operation_id].to_s)
        operation.path.gsub(/\{[^}]+\}/) { encoded }
      end

      # ------------------------------------------------------------- provenance
      def money_key(key)
        Support.read(context.money, key, default: nil)
      end

      # The codec lives on the context, which derives it from the lowered money
      # instruction. Re-implementing it here would let the generated suite and
      # the generated service disagree about what an encoded amount is.
      def encode_money(value, attributes = nil)
        context.encode_money(value, attributes)
      end

      def decode_money(value, attributes = nil)
        context.decode_money(value, attributes)
      end

      def extract_provider_error(body)
        %w[error.code error_code code errors.0.code].each do |path|
          value = read_path(body, path)
          return value unless value.nil?
        end
        nil
      end

      def map_error(http_status, provider_code)
        context.error_map[provider_code.to_s] || context.error_map[http_status.to_s] || "provider_error"
      end

      def broken_phone_requisite
        requisite = Domain::Immutable.deep_dup(operation_attributes[:payout_requisite])
        nested = context.nested_recipient_types.map { |type| "payout_requisite.#{type}.phone" }
        path = (nested + %w[payout_requisite.phone phone]).find do |candidate|
          !read_path({ "payout_requisite" => requisite }, candidate).nil?
        end
        return nil unless path

        write_path(requisite, path.delete_prefix("payout_requisite."), "not-a-phone")
      end

      def read_path(object, path)
        return nil if path.to_s.empty?

        path.to_s.split(".").reduce(object) do |current, segment|
          if current.is_a?(Hash)
            current.key?(segment) ? current[segment] : current[segment.to_sym]
          elsif current.is_a?(Array) && segment.match?(/\A\d+\z/)
            current[segment.to_i]
          end
        end
      end

      def write_path(object, path, value)
        return object if path.to_s.empty?

        copy = Domain::Immutable.deep_dup(object)
        segments = path.to_s.split(".")
        leaf = segments.pop
        parent = segments.reduce(copy) do |current, segment|
          current[segment] = {} unless current[segment].is_a?(Hash)
          current[segment]
        end
        parent[leaf] = value
        copy
      end

      def decimal?(value)
        return false if value.nil? || value.is_a?(Hash) || value.is_a?(Array)

        BigDecimal(value.to_s)
        true
      rescue ArgumentError, TypeError
        false
      end

      def integer_like?(value)
        Integer(value)
        true
      rescue ArgumentError, TypeError
        false
      end

      def integer_or_nil(value)
        Integer(value)
      rescue ArgumentError, TypeError
        nil
      end

      def trim(value)
        BigDecimal(value).frac.zero? ? BigDecimal(value).to_i.to_s : BigDecimal(value).to_s("F")
      rescue ArgumentError
        value.to_s
      end

      private

      attr_reader :context
    end
  end
end
