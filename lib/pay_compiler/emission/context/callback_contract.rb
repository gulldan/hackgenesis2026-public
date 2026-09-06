# frozen_string_literal: true

module PayCompiler
  module Emission
    module ContextParts
      class CallbackContract
        INBOUND_AUTH_ENV_SUFFIXES = {
          "basic" => { "username" => "CALLBACK_BASIC_USERNAME", "password" => "CALLBACK_BASIC_PASSWORD" },
          "bearer" => { "token" => "CALLBACK_BEARER_TOKEN" },
          "api_key" => { "key" => "CALLBACK_API_KEY" }
        }.freeze

        def initialize(mir:, schema:, operation:, webhook:, metadata:, status_map:, env_prefix:,
                       provider_identifier_fields:)
          @mir = mir
          @schema = schema
          @operation = operation
          @webhook = webhook
          @metadata = metadata
          @status_map = status_map
          @env_prefix = env_prefix
          @provider_identifier_fields = provider_identifier_fields
          freeze
        end

        # Transport credentials the compiled callback compares in constant time.
        # They come from MIR alone: a webhook mapping that claims one without a
        # lowered instruction would be a credential nothing actually checks.
        def callback_inbound_auth
          credentials = mir.instructions(:process_callback)
            .select { |item| mir.opcode(item) == "verify_inbound_auth" }
            .map { |item| inbound_auth_credential(mir.arguments(item)) }
          audit = Support.read(transition_audit, :inbound_auth, default: nil)
          expected = credentials.map { |item| { scheme: item["scheme"], header: item["header"] } }
          if mir.required? && Array(audit) != expected
            raise InvalidCompilation, "MIR callback inbound authentication audit is inconsistent"
          end

          credentials.freeze
        end

        def signature_header
          if mir.required?
            arguments = strict_signature_arguments
            return nil unless arguments

            return arguments.fetch(:header_name)
          end

          explicit = Support.read(metadata, :callback_signature_header, :signature_header)
          return explicit.to_s unless explicit.to_s.empty?

          mapped = Support.read(webhook, :signature_header)
          return mapped.to_s unless mapped.to_s.empty?
          return nil unless operation

          recursively_find_header(operation.parameters)
        end

        def signature_algorithm
          lowered = strict_or_legacy_signature_arguments&.dig(:algorithm)
          return lowered.to_s.downcase unless lowered.to_s.empty?
          return nil if mir.required?

          explicit = Support.read(metadata, :callback_signature_algorithm, :signature_algorithm)
          return explicit.to_s.downcase unless explicit.to_s.empty?

          mapped = Support.read(webhook, :signature_algorithm)
          mapped.to_s.empty? ? nil : mapped.to_s.downcase
        end

        def signature_encoding
          lowered = strict_or_legacy_signature_arguments&.dig(:encoding)
          return lowered.to_s.downcase unless lowered.to_s.empty?
          return nil if mir.required?

          mapped = Support.read(webhook, :signature_encoding)
          return mapped.to_s.downcase unless mapped.to_s.empty?

          case signature_algorithm
          when "jws-rs256" then "jws_compact"
          end
        end

        def signature_material
          arguments = strict_or_legacy_signature_arguments
          value = arguments&.dig(:material)
          value ||= Support.read(webhook, :signature_material) unless mir.required?
          value.to_s.empty? ? "raw_body" : value.to_s
        end

        # What the generated service does when the platform hands it a parsed
        # body and no raw bytes for a declared signature header. Recorded on the
        # `unverified_callback` axis; anything but the recorded "accept" refuses.
        def callback_unverified_policy
          arguments = strict_or_legacy_signature_arguments
          value = arguments&.dig(:unverified)
          value ||= Support.read(webhook, :unverified_callback) unless mir.required?
          value.to_s == "accept" ? "accept" : "reject"
        end

        def signature_tolerance_seconds
          arguments = strict_or_legacy_signature_arguments
          value = arguments&.dig(:tolerance)
          value ||= Support.read(webhook, :signature_tolerance_seconds) unless mir.required?
          value.nil? ? nil : Integer(value)
        rescue ArgumentError, TypeError
          nil
        end

        def callback_jwks_path
          arguments = strict_or_legacy_signature_arguments
          value = arguments&.dig(:jwks_path)
          value ||= Support.read(webhook, :jwks_path) unless mir.required?
          value.to_s.empty? ? nil : value.to_s
        end

        def callback_status_path
          compiled_path("%provider_status") do
            schema.field_path(operation&.request_schema, %w[status state])
          end
        end

        def callback_provider_id_path
          compiled_path("%provider_id") do
            schema.field_path(
              operation&.request_schema,
              provider_identifier_fields,
              prefer_data: true
            )
          end
        end

        def callback_event_path
          compiled_path("%provider_event") do
            schema.field_path(operation&.request_schema, %w[event event_type type])
          end
        end

        def callback_delivery_id_path
          compiled_path("%delivery_id") do
            value = Support.read(webhook, :delivery_key, default: nil).to_s
            value.empty? ? nil : value
          end
        end

        def callback_platform_id_path
          compiled_path("%platform_id") do
            schema.field_path(
              operation&.request_schema,
              %w[external_id merchant_reference order_id reference]
            )
          end
        end

        def callback_amount_path
          compiled_path("%callback_amount") do
            schema.field_path(operation&.request_schema, %w[amount], prefer_data: true, prefer_money: true)
          end
        end

        def callback_currency_path
          compiled_path("%callback_currency") do
            schema.field_path(
              operation&.request_schema,
              %w[currency currency_code ccy],
              prefer_data: true,
              prefer_money: true
            )
          end
        end

        def callback_event_timestamp_path
          compiled_path("%callback_event_timestamp") do
            schema.field_path(
              operation&.request_schema,
              %w[occurred_at event_timestamp timestamp completed_at created_at updated_at settled_at]
            )
          end
        end

        def callback_events
          agreement = event_status_agreement
          return agreement.fetch(:allowed_events) if agreement

          derivation = status_derivation
          return derivation.keys.sort.freeze if derivation
          return [].freeze if mir.required?

          event_schema = schema.node_at(operation&.request_schema, callback_event_path)
          values = Array(Support.read(event_schema, :enum, default: []))
          const = Support.read(event_schema, :const, default: nil)
          values << const unless const.nil?
          values.map(&:to_s).uniq.sort.freeze
        end

        def callback_event_status_map
          agreement = event_status_agreement
          return agreement.fetch(:table) if agreement

          derivation = status_derivation
          return derivation if derivation
          return {}.freeze if mir.required?

          callback_events.each_with_object({}) do |event, result|
            state = event.split(/[.:]/).last.to_s
            result[event] = state if status_map.key?(state)
          end.freeze
        end

        def callback_transition_method
          value = Support.read(transition_arguments, :method, default: nil).to_s
          value = Domain::TargetProfile::DEFAULT_CALLBACK_TRANSITION_METHOD if value.empty?
          raise InvalidCompilation, "callback transition method is invalid" unless value.match?(/\A[a-z_]\w*[!?]?\z/)

          value
        end

        # The platform's approve/reject helpers, named by the target profile.
        def callback_transition_helpers
          Domain::TargetProfile::DEFAULT_CALLBACK_HELPERS.to_h do |kind, default|
            value = Support.read(transition_arguments, kind.to_sym, default: nil).to_s
            value = default if value.empty?
            raise InvalidCompilation, "callback #{kind} helper name is invalid" unless value.match?(/\A[a-z_]\w*[!?]?\z/)

            [kind, value]
          end.freeze
        end

        private

        attr_reader :mir, :schema, :operation, :webhook, :metadata, :status_map, :env_prefix,
          :provider_identifier_fields

        def inbound_auth_credential(arguments)
          scheme = Support.read(arguments, :scheme, default: nil).to_s
          header = Support.read(arguments, :header_name, default: nil).to_s
          valid = INBOUND_AUTH_ENV_SUFFIXES.key?(scheme) && !header.empty? &&
            Support.read(arguments, :header, default: nil) == "payload.headers[#{header.inspect}]"
          raise InvalidCompilation, "MIR callback inbound authentication contract is invalid" unless valid

          {
            "scheme" => scheme,
            "header" => header,
            "env" => INBOUND_AUTH_ENV_SUFFIXES.fetch(scheme)
              .transform_values { |suffix| "#{env_prefix}_#{suffix}" }.freeze
          }.freeze
        end

        def signature_arguments
          instruction = mir.instructions(:process_callback).find { |item| mir.opcode(item) == "verify_signature" }
          instruction ? mir.arguments(instruction) : {}
        end

        def strict_or_legacy_signature_arguments
          mir.required? ? strict_signature_arguments : signature_arguments
        end

        def strict_signature_arguments
          verifications = mir.instructions(:process_callback).select { |item| mir.opcode(item) == "verify_signature" }
          transition_signature = Support.read(transition_audit, :signature, default: nil)
          if verifications.empty?
            raise InvalidCompilation, "MIR callback audit claims a signature without verification" if transition_signature

            return nil
          end
          raise InvalidCompilation, "MIR callback must contain exactly one signature verification" unless verifications.one?

          arguments = mir.arguments(verifications.first)
          header = Support.read(arguments, :header_name, default: nil)
          algorithm = Support.read(arguments, :algorithm, default: nil).to_s.downcase
          encoding = Support.read(arguments, :encoding, default: nil).to_s.downcase
          material = Support.read(arguments, :material, default: nil).to_s
          executable = if algorithm == "hmac-sha256"
                         %w[hex_lower hex_upper base64 base64url].include?(encoding)
                       else
                         algorithm == "jws-rs256" && encoding == "jws_compact"
                       end
          tolerance = Support.read(arguments, :tolerance, default: nil)
          material_valid = if material == "timestamp.raw_body"
                             algorithm == "hmac-sha256" && tolerance.is_a?(Integer) && tolerance.positive?
                           else
                             material == "raw_body" && tolerance.nil?
                           end
          expected_audit = { header: header, algorithm: algorithm, encoding: encoding }
          valid = header.is_a?(String) && !header.empty? &&
            Support.read(arguments, :header, default: nil) == "payload.headers[#{header.inspect}]" &&
            Support.read(arguments, :body, default: nil) == "payload.raw_body" &&
            material_valid && executable &&
            transition_signature == expected_audit
          raise InvalidCompilation, "MIR callback signature contract is invalid or inconsistent" unless valid

          arguments
        end

        def transition_arguments
          instruction = mir.instructions(:process_callback).find { |item| mir.opcode(item) == "atomic_transition" }
          instruction ? mir.arguments(instruction) : {}
        end

        def transition_audit
          value = Support.read(transition_arguments, :audit, default: {})
          raise InvalidCompilation, "MIR callback transition audit is invalid" unless value.is_a?(Hash)

          value
        end

        def mir_path(result)
          instruction = mir.result_instruction(:process_callback, result, opcode: :extract)
          value = instruction && Support.read(mir.arguments(instruction), :path, default: nil)
          value.to_s.empty? ? nil : value.to_s
        end

        def compiled_path(result)
          return mir_path(result) if mir.available?

          yield
        end

        def status_derivation
          instruction = mir.result_instruction(:process_callback, "%provider_status", opcode: :derive_status)
          return unless instruction

          table = Support.read(mir.arguments(instruction), :table, default: nil)
          raise InvalidCompilation, "MIR callback status derivation table is invalid" unless table.is_a?(Hash)

          table.to_h { |event, status| [event.to_s.freeze, status.to_s.freeze] }.freeze
        end

        def event_status_agreement
          instructions = mir.instructions(:process_callback).select do |item|
            mir.opcode(item) == "assert_event_status_agreement"
          end
          if instructions.empty?
            if mir.required? && mir.result_instruction(:process_callback, "%provider_event", opcode: :extract) &&
                mir.result_instruction(:process_callback, "%provider_status", opcode: :extract)
              raise InvalidCompilation, "MIR callback event/status agreement contract is missing"
            end
            return nil
          end
          if mir.required? && !instructions.one?
            raise InvalidCompilation, "MIR callback must contain exactly one event/status agreement contract"
          end

          arguments = mir.arguments(instructions.first)
          allowed = Support.read(arguments, :allowed_events, default: nil)
          table = Support.read(arguments, :table, default: nil)
          valid = allowed.is_a?(Array) && !allowed.empty? && allowed.all? { |event| event.is_a?(String) && !event.empty? }
          valid &&= allowed.uniq == allowed && table.is_a?(Hash) && !table.empty?
          valid &&= allowed.sort == table.keys.sort if table.is_a?(Hash)
          valid &&= table.all? do |event, status|
            event.is_a?(String) && status.is_a?(String) && status_map.key?(status)
          end if table.is_a?(Hash)
          if mir.required? && !valid
            raise InvalidCompilation, "MIR callback event/status agreement contract is invalid"
          end
          return nil unless valid

          {
            allowed_events: allowed.map { |event| event.to_s.freeze }.freeze,
            table: table.to_h { |event, status| [event.to_s.freeze, status.to_s.freeze] }.freeze
          }.freeze
        end

        def recursively_find_header(value)
          plain = Support.plain(value)
          case plain
          when Array
            plain.each do |item|
              found = recursively_find_header(item)
              return found if found
            end
          when Hash
            name = Support.read(plain, :name, :header, :header_name)
            location = Support.read(plain, :in, :location).to_s
            if !name.to_s.empty? && location == "header" && name.to_s.match?(/signature|hmac|sign/i)
              return name.to_s
            end

            plain.keys.sort.each do |key|
              found = recursively_find_header(plain[key])
              return found if found
            end
          end
          nil
        end
      end
    end
  end
end
