# frozen_string_literal: true

module PayCompiler
  module Emission
    module ContextParts
      class Normalizer
        def initialize(mir:, money_opcodes:)
          @mir = mir
          @money_opcodes = money_opcodes
          freeze
        end

        def operations(raw_operations)
          pairs = if raw_operations.is_a?(Hash)
                    raw_operations.to_a
                  else
                    Array(raw_operations).each_with_index.map { |operation, index| [index, operation] }
                  end

          pairs.map do |key, raw|
            id = Support.read(raw, :id, :operation_id, :operationId, default: key).to_s
            method = Support.read(raw, :method, :http_method, :verb, default: "GET").to_s.upcase
            path = Support.read(raw, :path, :endpoint, :url, default: "/").to_s
            direction = Support.read(raw, :direction, default: infer_direction(id, path)).to_s.downcase
            role = Support.read(raw, :role, :kind, default: infer_role(id, method, path, direction)).to_s.downcase
            lowered = mir.request_for_operation_id(id, strict: false) if mir.available?
            if lowered
              arguments = mir.arguments(lowered)
              method = Support.read(arguments, :method).to_s.upcase
              path = Support.read(arguments, :path).to_s
              role = Support.read(arguments, :role, default: role).to_s.downcase
              if method.empty? || path.empty?
                raise InvalidCompilation, "MIR HTTP contract is incomplete for operation #{id.inspect}"
              end
            elsif mir.required? && direction == "outbound" && %w[create status follow_up].include?(role)
              raise InvalidCompilation, "MIR has no HTTP contract for operation #{id.inspect}"
            end

            Operation.new(
              id: id,
              method: method,
              path: path,
              direction: direction,
              role: role,
              request_schema: Support.plain(Support.read(raw, :request_schema, :request_body, :request, default: {})),
              request_media_type: request_media_type(raw),
              responses: Support.plain(Support.read(raw, :responses, default: {})),
              parameters: Support.plain(Support.read(raw, :parameters, default: [])),
              auth: Support.plain(Support.read(raw, :auth, :security, default: {})),
              source: Support.plain(Support.read(raw, :source, :provenance, :span, default: {}))
            ).then { |operation| Domain::Immutable.deep_freeze(operation) }
          end.sort_by { |operation| [operation.path, operation.method, operation.id] }.freeze
        end

        # The media type the request schema was read from. Anything that is not
        # form-encoded is sent as JSON: that was the only encoding before, and
        # an operation without a declared body keeps it.
        def request_media_type(raw)
          value = Support.read(raw, :request_media_type, default: nil).to_s
          MediaTypes.form?(value) ? MediaTypes::FORM : "application/json"
        end

        def mapping(raw, kind)
          plain = Support.plain(raw)
          pairs = case plain
                  when Hash
                    plain.map do |source, target|
                      target_value = if target.is_a?(Hash)
                                       Support.read(target, :target, :to, :platform, :value, :action, default: target)
                                     else
                                       target
                                     end
                      [source.to_s, target_value.to_s]
                    end
                  when Array
                    plain.map do |item|
                      source = Support.read(item, :source, :from, :provider, :code, :status, :http)
                      target = Support.read(item, :target, :to, :platform, :action, :value)
                      [source.to_s, target.to_s]
                    end
                  else
                    []
                  end

          pairs.reject { |source, target| source.empty? || target.empty? }
            .sort_by { |source, target| [source, target] }
            .to_h
            .freeze
        rescue TypeError
          raise InvalidCompilation, "#{kind} mappings must be a Hash or Array"
        end

        def money(raw)
          value = raw.is_a?(Array) ? raw.first : raw
          normalized = Support.plain(value || {})
          Domain::Immutable.deep_freeze(normalized.is_a?(Hash) ? normalized : {})
        end

        def webhook(raw)
          normalized = Support.plain(raw || {})
          Domain::Immutable.deep_freeze(normalized.is_a?(Hash) ? normalized : {})
        end

        def currency_exponents(raw)
          return {}.freeze unless raw.is_a?(Hash)

          raw.each_with_object({}) do |(currency, exponent), result|
            code = currency.to_s.upcase
            value = Integer(exponent)
            next unless code.match?(/\A[A-Z]{3}\z/) && value.between?(0, 9)

            result[code.freeze] = value
          end.freeze
        rescue ArgumentError, TypeError
          {}.freeze
        end

        def fields(raw)
          lowered, unresolved = lowered_fields
          unresolved = unresolved.sort.freeze
          return [sorted_fields(lowered), unresolved] unless lowered.nil? || lowered.empty?

          plain = Support.plain(raw)
          fields = case plain
                   when Array
                     plain.map { |item| field_from_item(item) }
                   when Hash
                     plain.map { |key, value| field_from_pair(key, value) }
                   else
                     []
                   end.compact
          fields = conventional_fields if fields.empty?
          [sorted_fields(fields), unresolved]
        end

        def diagnostics(raw, unresolved:, create_operation:)
          entries = Array(raw) + unmapped_field_diagnostics(unresolved, create_operation)
          normalized = entries.map do |diagnostic|
            source = Support.redact_sensitive(Support.plain(
              Support.read(diagnostic, :source, :span, :provenance, default: {})
            ))
            pointer = Support.read(diagnostic, :pointer, default: nil)
            source = { "pointer" => pointer.to_s } if (source == {} || source.nil?) && pointer
            {
              "code" => Support.read(diagnostic, :code, :id, default: "UNSPECIFIED").to_s,
              "severity" => Support.read(diagnostic, :severity, :level, default: "warning").to_s,
              "message" => Support.sanitize_text(
                Support.read(diagnostic, :message, :description, default: diagnostic.to_s)
              ),
              "source" => source,
              "hint" => Support.read(diagnostic, :hint, :help, :suggestion)&.then do |hint|
                Support.sanitize_text(hint)
              end
            }.compact
          end.sort_by { |diagnostic| [diagnostic["severity"], diagnostic["code"], diagnostic["message"]] }
          Domain::Immutable.deep_freeze(normalized)
        end

        private

        attr_reader :mir, :money_opcodes

        def sorted_fields(fields)
          Domain::Immutable.deep_freeze(fields.sort_by { |field| [field.target, field.source] })
        end

        def lowered_fields
          instructions = mir.instructions(:create_request)
          payload = instructions.find { |item| mir.opcode(item) == "object" }
          fields = payload && Support.read(mir.arguments(payload), :fields, default: nil)
          return [nil, []] unless fields.is_a?(Hash)

          definitions = instructions.each_with_object({}) do |item, output|
            result = Support.read(item, :result, default: nil)
            output[result.to_s] = item unless result.nil?
          end

          unresolved = []
          mappings = fields.filter_map do |target, value|
            resolved = resolve_lowered_value(value, definitions)
            unless resolved
              unresolved << target.to_s
              next
            end

            FieldMapping.new(
              source: resolved.fetch(:source),
              target: normalize_target_path(target),
              transform: resolved[:transform],
              source_info: {}
            )
          end
          [mappings, unresolved]
        end

        def resolve_lowered_value(value, definitions, transform = nil, depth = 0)
          text = value.to_s
          return nil if depth > 8 || text.start_with?("TODO(")
          return { source: text, transform: nil } if text.start_with?(Domain::SemanticFieldClassifier::CONFIGURATION)

          if text.start_with?("%")
            instruction = definitions[text]
            return nil unless instruction

            transform = "money" if money_opcodes.key?(mir.opcode(instruction))
            input = Support.read(mir.arguments(instruction), :input, :path, :value, default: nil)
            return nil if input.nil?

            return resolve_lowered_value(input, definitions, transform, depth + 1)
          end
          return nil unless text.start_with?("operation.")

          { source: Support.normalize_source_path(text), transform: transform }
        end

        def field_from_item(item)
          source = Support.read(item, :source, :from, :platform, :operation)
          target = Support.read(item, :target, :to, :provider, :field)
          return nil if source.to_s.empty? || target.to_s.empty?

          FieldMapping.new(
            source: Support.normalize_source_path(source),
            target: normalize_target_path(target),
            transform: Support.read(item, :transform, :conversion, :rule)&.to_s,
            source_info: Support.plain(Support.read(item, :source_info, :provenance, :span, default: {}))
          )
        end

        def field_from_pair(key, value)
          return field_from_item(value.merge("target" => key)) if value.is_a?(Hash)

          key_text = key.to_s
          value_text = value.to_s
          source, target = if explicit_operation_path?(key_text)
                             [key_text, value_text]
                           elsif explicit_operation_path?(value_text)
                             [value_text, key_text]
                           elsif operation_path?(key_text) && !operation_path?(value_text)
                             [key_text, value_text]
                           else
                             [value_text, key_text]
                           end
          return nil if source.empty? || target.empty?

          FieldMapping.new(
            source: Support.normalize_source_path(source),
            target: normalize_target_path(target),
            transform: nil,
            source_info: {}
          )
        end

        def conventional_fields
          [
            FieldMapping.new(source: "amount", target: "amount", transform: "money", source_info: {}),
            FieldMapping.new(source: "currency", target: "currency", transform: nil, source_info: {}),
            FieldMapping.new(source: "id", target: "external_id", transform: nil, source_info: {}),
            FieldMapping.new(source: "payout_requisite.sbp.type", target: "recipient.type", transform: nil, source_info: {}),
            FieldMapping.new(source: "payout_requisite.sbp.phone", target: "recipient.phone", transform: nil, source_info: {}),
            FieldMapping.new(source: "payout_requisite.sbp.bank_code", target: "recipient.bank_code", transform: nil, source_info: {}),
            FieldMapping.new(source: "payout_requisite.sbp.bank_name", target: "recipient.bank_name", transform: nil, source_info: {})
          ]
        end

        def normalize_target_path(value)
          value.to_s.sub(/\A(?:request|body|payload)\.?/, "").tr("/", ".").gsub(/\A\.+|\.+\z/, "")
        end

        def operation_path?(value)
          value.start_with?("operation.") || value.match?(/\A(?:amount|currency|id|payout_requisite)(?:\.|\z)/)
        end

        def explicit_operation_path?(value)
          value.start_with?("operation.")
        end

        def unmapped_field_diagnostics(unresolved, create_operation)
          pointer = Support.read(create_operation&.source, :pointer, default: nil).to_s
          unresolved.map do |field|
            {
              "code" => "FIELD-UNMAPPED-001",
              "severity" => "warning",
              "message" => "Provider request field #{field} has no resolved platform source and is not sent",
              "pointer" => pointer.empty? ? nil : "#{pointer}/requestBody/#{field}",
              "hint" => "Record the source for #{field} in decisions.lock.yml, or confirm that the provider treats it as optional."
            }.compact
          end
        end

        def infer_direction(id, path)
          "#{id} #{path}".match?(/webhook|callback|notification/i) ? "inbound" : "outbound"
        end

        def infer_role(id, method, path, direction)
          text = "#{id} #{path}"
          return "callback" if direction == "inbound" || text.match?(/webhook|callback|notification/i)
          return "status" if text.match?(/status|get.*(?:payout|payment|transfer)/i) && method == "GET"
          return "cancel" if text.match?(/cancel/i)
          return "balance" if text.match?(/balance/i)
          return "create" if method == "POST" && text.match?(/create|payout|payment|transfer|deposit/i)

          "unknown"
        end
      end
    end
  end
end
