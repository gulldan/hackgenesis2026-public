# frozen_string_literal: true

module PayCompiler
  module Emission
    module ContextParts
      class ResponseContract
        PROVIDER_IDENTIFIER_FIELDS = %w[
          payout_id payment_id deposit_id transfer_id settlement_id transaction_id
          pspReference psp_reference provider_reference id
        ].freeze
        LOWERED_ROLES = %w[create status follow_up].freeze
        PATH_KEYS = %w[status provider_id platform_id amount currency].freeze
        IDENTIFIER_KEYS = %w[provider_id platform_id].freeze
        IDENTIFIER_TYPES = %w[string integer].freeze

        # Request parameters the operator sourced from configuration, as
        # [location, name, variable] triples, deduplicated across every lowered
        # request. Read off the program, so what the integration guide
        # documents and what the service sends are the same fact.
        attr_reader :follow_up_steps, :configuration_parameters

        def poll_final_statuses
          poll_snapshot_contract&.fetch(:final_statuses) || []
        end

        # The operation field the poll guard reads, relative to the operation
        # itself. Nil when the target profile binds no status field: then no
        # guard is lowered, none is emitted and nothing documents one.
        def poll_status_path
          poll_snapshot_contract&.fetch(:path)
        end

        def status_request_fields
          return {}.freeze unless status_operation && mir.available?

          request = mir.request_for(status_operation)
          body = Support.read(mir.arguments(request), :body, default: nil)
          return {}.freeze if body.nil?

          object = mir.instructions(:fetch_status).find do |instruction|
            Support.read(instruction, :result, default: nil).to_s == body.to_s && mir.opcode(instruction) == "object"
          end
          fields = object && Support.read(mir.arguments(object), :fields, default: nil)
          unless fields.is_a?(Hash)
            raise InvalidCompilation, "MIR status request body is not backed by an object instruction"
          end

          fields.to_h { |field, source| [field.to_s.freeze, source.to_s.freeze] }.sort.to_h.freeze
        end

        def initialize(operations:, mir:, schema:, normalizer:, field_mappings:, status_operation:, error_map:, operation_error_maps: {})
          @operations = operations
          @mir = mir
          @schema = schema
          @normalizer = normalizer
          @field_mappings = field_mappings
          @status_operation = status_operation
          @error_map = error_map
          @operation_error_maps = operation_error_maps || {}
          @follow_up_steps = Domain::Immutable.deep_freeze(build_follow_up_steps)
          @configuration_parameters = Domain::Immutable.deep_freeze(build_configuration_parameters)
          freeze
        end

        def path_bindings_for(role)
          instruction = mir.first_request(mir.procedure_for_role(role))
          raw = instruction && Support.read(mir.arguments(instruction), :path_parameters, default: {})
          bindings = normalizer.mapping(raw || {}, :path_binding)
          return bindings if instruction

          operation = operation_for(role)
          names = operation&.path.to_s.scan(/\{([^}]+)\}/).flatten.uniq
          names.to_h do |name|
            source = role.to_sym == :status ? "%provider_id" : "operation.#{name}"
            [name, source]
          end.freeze
        end

        def idempotency_header
          instruction = mir.first_request(:create_request)
          headers = instruction && Support.read(mir.arguments(instruction), :headers, default: nil)
          declared = headers.find { |_name, value| value.to_s == "%idempotency_key" }&.first if headers.is_a?(Hash)
          return declared.to_s unless declared.to_s.empty?
          return nil if mir.available?

          parameter = Array(operation_for(:create)&.parameters).find do |item|
            Support.read(item, :in).to_s == "header" && Support.read(item, :name).to_s.match?(/idempoten/i)
          end
          name = Support.read(parameter, :name, default: nil).to_s
          name.empty? ? nil : name
        end

        def response_status_path(operation)
          compiled_path(operation, "status") do
            legacy_field_path(operation, %w[status state])
          end
        end

        def response_status_default(operation)
          return nil unless mir.available? && operation

          value = Support.read(mir.arguments(mir.request_for(operation)), :response_status_default, default: nil)
          unless value.nil? || value.is_a?(String)
            raise InvalidCompilation, "MIR response status default is invalid for operation #{operation.id.inspect}"
          end

          value.to_s.empty? ? nil : value
        end

        def response_provider_id_path(operation)
          compiled_path(operation, "provider_id") do
            legacy_field_path(operation, provider_identifier_fields, prefer_data: true)
          end
        end

        def response_provider_id_type(operation)
          compiled_identifier_type(operation, "provider_id") do
            response_provider_id_path(operation) ? "string" : nil
          end
        end

        def response_platform_id_path(operation)
          compiled_path(operation, "platform_id") do
            fields = field_mappings.select { |mapping| mapping.source == "id" }.map(&:target)
            legacy_field_path(operation, fields)
          end
        end

        def response_platform_id_type(operation)
          compiled_identifier_type(operation, "platform_id") do
            response_platform_id_path(operation) ? "string" : nil
          end
        end

        def response_amount_path(operation)
          compiled_path(operation, "amount") do
            legacy_field_path(operation, %w[amount value], prefer_money: true)
          end
        end

        def response_field_required?(operation, path)
          return false if path.to_s.empty?

          schema.property_required?(success_response_schema(operation), path)
        end

        def response_amount_required?(operation)
          response_field_required?(operation, response_amount_path(operation))
        end

        def response_platform_id_required?(operation)
          response_field_required?(operation, response_platform_id_path(operation))
        end

        def response_currency_required?(operation)
          response_field_required?(operation, response_currency_path(operation))
        end

        def response_currency_path(operation)
          compiled_path(operation, "currency") do
            legacy_field_path(operation, %w[currency currency_code], prefer_money: true)
          end
        end

        def response_retry_policy(operation)
          return "never" unless mir.available? && operation

          Support.read(mir.arguments(mir.request_for(operation)), :retry_policy, default: "never").to_s
        end

        def response_unknown_outcome(operation)
          unless mir.available? && operation
            return {
              "action" => status_operation ? "reconcile" : "manual_review",
              "status_operation_id" => status_operation&.id
            }.compact.freeze
          end

          value = Support.read(mir.arguments(mir.request_for(operation)), :unknown_outcome, default: {})
          Support.plain(value).freeze
        end

        def success_codes(operation)
          strict = mir.required? && LOWERED_ROLES.include?(operation&.role.to_s)
          request = operation && mir.request_for(operation, strict: strict)
          if request
            return Array(Support.read(mir.arguments(request), :success_statuses, default: []))
              .filter_map { |status| Support.numeric_status(status) }
              .uniq
              .sort
          end

          codes = response_pairs(operation).filter_map do |status, _response|
            number = Support.numeric_status(status)
            number if number&.between?(200, 299)
          end
          codes.empty? ? [200, 201, 202] : codes.uniq.sort
        end

        def response_actions(operation)
          strict = mir.required? && LOWERED_ROLES.include?(operation&.role.to_s)
          request = operation && mir.request_for(operation, strict: strict)
          if request.nil? && operation&.role.to_s == "status"
            request = mir.first_request(:fetch_status)
          end
          actions = request && Support.read(mir.arguments(request), :response_actions, default: nil)
          if actions.is_a?(Hash)
            return actions.each_with_object({}) do |(status, action), result|
              result[status.to_s.freeze] = action.to_s.freeze
            end.freeze
          end

          scoped = operation_error_map(operation)
          response_pairs(operation).each_with_object({}) do |(status, _response), result|
            code = status.to_s
            result[code] = if code.match?(/\A2\d\d\z/)
                             "success"
                           else
                             scoped[code] || error_map[code] || "failure"
                           end
          end.freeze
        end

        def response_pairs(operation)
          responses = operation&.responses
          return [] if responses.nil?
          return responses.to_a if responses.is_a?(Hash)

          Array(responses).map do |response|
            [Support.read(response, :status, :status_code, :code), response]
          end
        end

        def provider_identifier_fields
          declared = status_operation&.path.to_s.scan(/\{([^}]+)\}/).flatten
          (declared + PROVIDER_IDENTIFIER_FIELDS).uniq.freeze
        end

        def success_response_schema(operation)
          pair = response_pairs(operation).find do |status, _response|
            number = Support.numeric_status(status)
            number&.between?(200, 299)
          end
          pair&.last
        end

        private

        attr_reader :operations, :mir, :schema, :normalizer, :field_mappings, :status_operation, :error_map,
          :operation_error_maps

        def poll_snapshot_contract
          guards = mir.instructions(:fetch_status).select { |item| mir.opcode(item) == "guard_final_snapshot" }
          return nil if guards.empty?

          arguments = guards.map { |item| mir.arguments(item) }
          phases = arguments.map { |item| Support.read(item, :phase) }.sort
          statuses = arguments.map { |item| Support.read(item, :final_statuses) }
          paths = arguments.map { |item| Support.read(item, :path).to_s }
          unless phases == %w[before_request before_result] && statuses.uniq.one? && statuses.first.is_a?(Array) &&
              paths.uniq.one? && paths.first.start_with?("operation.")
            raise InvalidCompilation, "MIR poll snapshot guards disagree"
          end

          { path: paths.first.delete_prefix("operation."), final_statuses: statuses.first }
        end

        def operation_error_map(operation)
          return {} unless operation

          operation_error_maps[operation.id.to_s] || operation_error_maps[operation.id] || {}
        end

        def compiled_path(operation, key)
          return yield unless mir.available? && LOWERED_ROLES.include?(operation&.role.to_s)

          response_paths = Support.read(mir.arguments(mir.request_for(operation)), :response_paths, default: nil)
          unless response_paths.is_a?(Hash) && PATH_KEYS.all? { |name| mapping_key?(response_paths, name) }
            raise InvalidCompilation, "MIR response paths are incomplete for operation #{operation.id.inspect}"
          end

          value = Support.read(response_paths, key, default: nil)
          unless value.nil? || value.is_a?(String)
            raise InvalidCompilation, "MIR response path #{key} is invalid for operation #{operation.id.inspect}"
          end

          value.to_s.empty? ? nil : value
        end

        def compiled_identifier_type(operation, key)
          return yield unless mir.available? && LOWERED_ROLES.include?(operation&.role.to_s)

          types = Support.read(mir.arguments(mir.request_for(operation)), :response_identifier_types, default: nil)
          unless types.is_a?(Hash) && IDENTIFIER_KEYS.all? { |name| mapping_key?(types, name) }
            raise InvalidCompilation,
              "MIR response identifier types are incomplete for operation #{operation.id.inspect}"
          end

          value = Support.read(types, key, default: nil)
          unless value.nil? || IDENTIFIER_TYPES.include?(value.to_s)
            raise InvalidCompilation,
              "MIR response identifier type #{key} is invalid for operation #{operation.id.inspect}"
          end

          value&.to_s
        end

        def build_configuration_parameters
          return [] unless mir.available?

          %i[create_request fetch_status].flat_map do |procedure|
            mir.instructions(procedure).select { |instruction| mir.opcode(instruction) == "http_request" }
          end.flat_map do |request|
            Domain::SemanticFieldClassifier::CONFIGURATION_PARAMETER_ARGUMENTS.flat_map do |argument, location|
              bound = Support.read(mir.arguments(request), argument, default: {})
              next [] unless bound.is_a?(Hash)

              bound.filter_map do |name, source|
                variable = Domain::SemanticFieldClassifier.configuration_variable(source)
                [location, name.to_s, variable] if variable
              end
            end
          end.uniq.sort
        end

        def build_follow_up_steps
          instructions = mir.instructions(:create_request)
          definitions = instructions.each_with_object({}) do |instruction, result|
            name = Support.read(instruction, :result, default: nil).to_s
            result[name] = instruction unless name.empty?
          end
          requests = instructions.select { |instruction| mir.opcode(instruction) == "http_request" }

          requests.drop(1).map do |request|
            arguments = mir.arguments(request)
            operation_id = Support.read(arguments, :operation_id).to_s
            operation = operations.find { |candidate| candidate.id == operation_id }
            raise InvalidCompilation, "MIR follow-up names unknown operation #{operation_id.inspect}" unless operation

            bindings = Support.read(arguments, :path_parameters, default: {})
            bindings = {} unless bindings.is_a?(Hash)
            normalized_bindings = bindings.to_h do |name, reference|
              extraction = definitions[reference.to_s]
              unless extraction && mir.opcode(extraction) == "extract"
                raise InvalidCompilation,
                  "follow-up path parameter #{name} is not bound from a provider response"
              end

              extraction_arguments = mir.arguments(extraction)
              [
                name.to_s.freeze,
                {
                  "response" => Support.read(extraction_arguments, :input).to_s.freeze,
                  "path" => Support.read(extraction_arguments, :path).to_s.freeze
                }.freeze
              ]
            end.freeze
            headers = Support.read(arguments, :headers, default: {})
            idempotency_header = if headers.is_a?(Hash)
                                   headers.find do |_name, value|
                                     key = definitions[value.to_s]
                                     next false unless key && mir.opcode(key) == "uuid5"

                                     Support.read(mir.arguments(key), :operation_id).to_s == operation_id
                                   end&.first&.to_s
                                 end

            {
              "operation_id" => operation_id.freeze,
              "response" => Support.read(request, :result).to_s.freeze,
              "prerequisite_response" => Support.read(arguments, :prerequisite_response).to_s.freeze,
              "method" => Support.read(arguments, :method).to_s.upcase.freeze,
              "path" => Support.read(arguments, :path).to_s.freeze,
              "path_bindings" => normalized_bindings,
              "idempotency_header" => idempotency_header&.freeze,
              "retry_policy" => Support.read(arguments, :retry_policy).to_s.freeze,
              "unknown_outcome" => Support.plain(
                Support.read(arguments, :unknown_outcome, default: {})
              ).freeze,
              "response_actions" => Support.plain(
                Support.read(arguments, :response_actions, default: {})
              ).freeze,
              "success_codes" => Array(Support.read(arguments, :success_statuses, default: [])).filter_map do |status|
                Support.numeric_status(status)
              end.uniq.sort.freeze,
              "status_path" => response_status_path(operation).to_s.freeze,
              "provider_id_path" => response_provider_id_path(operation)&.to_s&.freeze,
              "provider_id_type" => response_provider_id_type(operation)&.freeze,
              "platform_id_path" => response_platform_id_path(operation)&.to_s&.freeze,
              "platform_id_type" => response_platform_id_type(operation)&.freeze,
              "amount_path" => response_amount_path(operation)&.to_s&.freeze,
              "currency_path" => response_currency_path(operation)&.to_s&.freeze
            }.freeze
          end.freeze
        end

        def legacy_field_path(operation, names, **preferences)
          response_pairs(operation).sort_by { |status, _response| status.to_s }.each do |_status, response|
            path = schema.field_path(response, names, **preferences)
            return path if path
          end
          nil
        end

        def mapping_key?(mapping, key)
          mapping.key?(key) || mapping.key?(key.to_sym)
        end

        def operation_for(role)
          operations.find { |operation| operation.role == role.to_s }
        end
      end
    end
  end
end
