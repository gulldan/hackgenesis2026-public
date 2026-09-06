# frozen_string_literal: true

require_relative "../../emission/support"
require_relative "../spec_tools"

module PayCompiler
  module Conformance
    module MockServer
      class FixtureDerivation
        def initialize(context)
          @context = context
          @registry = SpecTools.registry(context)
        end

        def machine
          @machine ||= SpecTools.state_machine(
            context.status_map,
            preferred_states: context.callback_event_status_map.values
          )
        end

        def routes
          outbound_operations.map do |operation|
            pattern, params = SpecTools.path_pattern(operation.path)
            success_status, success_response = success_response_for(operation)
            {
              "operation_id" => operation.id,
              "role" => operation.role,
              "method" => operation.method,
              "path" => operation.path,
              "pattern" => pattern,
              "params" => params,
              "authenticated" => authenticated?(operation),
              "success_code" => success_status,
              "success_headers" => success_headers(success_response),
              "status_path" => context.response_status_path(operation),
              "identifier_path" => context.response_provider_id_path(operation),
              "platform_id_path" => context.response_platform_id_path(operation),
              "amount_path" => context.response_amount_path(operation),
              "currency_path" => context.response_currency_path(operation),
              "request_media_type" => operation.request_media_type,
              "request_schema" => validation_schema(operation),
              "success_body" => SpecTools.example_for(success_response, registry) || {}
            }
          end
        end

        def idempotency_parameter
          create = context.create_operation
          return nil unless create

          parameters = Emission::Support.plain(create.parameters)
          Array(parameters).find do |parameter|
            parameter.is_a?(Hash) &&
              parameter["name"].to_s.match?(/idempot/i) &&
              (parameter["in"].nil? || parameter["in"].to_s == "header")
          end
        end

        def replay_code
          create = context.create_operation
          return nil unless create

          code = context.response_pairs(create).map do |status, _response|
            Emission::Support.numeric_status(status)
          end.compact.find { |number| number == 409 }
          code && context.success_codes(create).include?(409) ? 409 : code
        end

        def error_code_for(preferred, fallback)
          declared = outbound_operations.flat_map do |operation|
            context.response_pairs(operation).map { |status, _response| status.to_s }
          end
          preferred.find { |code| declared.include?(code) }&.to_i || fallback
        end

        def error_shape
          @error_shape ||= begin
            schema = error_responses.keys.sort.filter_map do |status|
              candidate = SpecTools.media_schema(SpecTools.resolve(error_responses[status], registry))
              candidate unless candidate.empty?
            end.first || {}
            {
              "code" => SpecTools.field_path(schema, SpecTools::ERROR_CODE_NAMES),
              "message" => message_path(schema),
              "status" => SpecTools.typed_field_path(schema, SpecTools::ERROR_STATUS_NAMES, "integer")
            }
          end
        end

        def error_bodies
          error_responses.each_with_object({}) do |(status, response), output|
            next unless declared_example?(response)

            example = SpecTools.example_for(response, registry)
            output[status] = example if example.is_a?(Hash)
          end
        end

        def error_codes
          path = error_shape["code"]
          return {} unless path

          codes = error_bodies.each_with_object({}) do |(status, body), output|
            value = read_example_path(body, path)
            output[status] = value.to_s unless value.nil?
          end
          default_error_codes.each { |status, value| codes[status] ||= value }
          codes
        end

        def identifier_prefix
          create = context.create_operation
          return "mock_" unless create

          _status, response = success_response_for(create)
          example = SpecTools.example_for(response, registry)
          identifier = read_example_path(example, context.response_provider_id_path(create).to_s)
          prefix = identifier.to_s[/\A[a-z]{1,6}[_-]/]
          prefix || "#{context.provider_slug[0, 3]}_"
        end

        def request_amount_path
          SpecTools.field_path(request_schema, SpecTools::AMOUNT_NAMES)
        end

        def request_reference_path
          context.field_mappings.find { |mapping| mapping.source == "id" }&.target
        end

        def request_currency_path
          context.field_mappings.find { |mapping| mapping.source == "currency" }&.target
        end

        def callback_reference_path
          return nil unless context.callback?

          SpecTools.field_path(callback_schema, SpecTools::REFERENCE_NAMES)
        end

        def callback_amount_path
          return nil unless context.callback?

          SpecTools.field_path(callback_schema, SpecTools::AMOUNT_NAMES)
        end

        def callback_template
          return {} unless context.callback?

          example = SpecTools.example_for(context.callback_operation.request_schema, registry)
          example.is_a?(Hash) ? example : {}
        end

        def final_states
          mapped = context.status_map.select do |_provider, platform|
            %w[approved rejected].include?(platform)
          end.keys.sort
          mapped | [machine["success"], machine["failure"], machine["cancel"]].compact
        end

        def reason_phrases
          {
            200 => "OK", 201 => "Created", 202 => "Accepted", 204 => "No Content",
            400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden",
            404 => "Not Found", 409 => "Conflict", 422 => "Unprocessable Entity",
            429 => "Too Many Requests", 500 => "Internal Server Error"
          }
        end

        private

        attr_reader :context, :registry

        def outbound_operations
          @outbound_operations ||= context.operations.select do |operation|
            operation.direction == "outbound" && operation.role.to_s != "unknown" &&
              operation.path.to_s.start_with?("/")
          end
        end

        def validation_schema(operation)
          resolved = SpecTools.resolve(operation.request_schema, registry)
          SpecTools.validation_schema(SpecTools.media_schema(resolved))
        end

        def authenticated?(operation)
          auth = operation.auth
          !(auth.nil? || auth == {} || auth == [])
        end

        def success_response_for(operation)
          candidates = context.response_pairs(operation).filter_map do |status, response|
            number = Emission::Support.numeric_status(status)
            [number, response] if number && number.between?(200, 299)
          end
          return [200, {}] if candidates.empty?

          candidates.min_by(&:first)
        end

        def success_headers(response)
          headers = Emission::Support.read(response, :headers, default: {})
          return {} unless headers.is_a?(Hash)

          status_path = context.status_operation&.path
          headers.keys.map(&:to_s).sort.each_with_object({}) do |name, output|
            next unless name.casecmp?("location") && status_path

            output[name] = status_path
          end
        end

        def error_responses
          @error_responses ||= outbound_operations.each_with_object({}) do |operation, output|
            success = context.success_codes(operation)
            context.response_pairs(operation).each do |status, response|
              number = Emission::Support.numeric_status(status)
              next if number.nil? || number < 400 || success.include?(number)
              next if output.key?(number.to_s)

              output[number.to_s] = response
            end
          end
        end

        def declared_example?(response)
          resolved = SpecTools.resolve(response, registry)
          return false unless resolved.is_a?(Hash)
          return true if resolved.key?("example") || resolved.key?("examples")

          content = resolved["content"]
          return false unless content.is_a?(Hash) && !content.empty?

          media = content[MediaTypes.preferred(content)]
          media.is_a?(Hash) && (media.key?("example") || media.key?("examples"))
        end

        def message_path(schema)
          code_path = SpecTools.field_path(schema, SpecTools::ERROR_CODE_NAMES)
          candidates = SpecTools.field_paths(schema, SpecTools::ERROR_MESSAGE_NAMES).reject do |path|
            path == code_path
          end
          candidates.min_by do |path|
            segments = path.split(".")
            [
              SpecTools::ERROR_MESSAGE_NAMES.index(segments.last) || SpecTools::ERROR_MESSAGE_NAMES.length,
              segments.length,
              path
            ]
          end
        end

        def default_error_codes
          enum = error_code_enum
          {
            "400" => pick_code(enum, /valid|bad|request/i, "bad_request"),
            "401" => pick_code(enum, /auth|credential|token|key/i, "unauthorized"),
            "403" => pick_code(enum, /forbid|permission|scope/i, "forbidden"),
            "404" => pick_code(enum, /not_?found|missing|unknown/i, "not_found"),
            "409" => pick_code(enum, /conflict|duplicate|status|state/i, "conflict"),
            "422" => pick_code(enum, /valid|unprocess/i, "validation_error"),
            "429" => pick_code(enum, /rate|limit|throttl/i, "rate_limit_exceeded"),
            "500" => pick_code(enum, /internal|server|unexpected/i, "internal_error")
          }
        end

        def error_code_enum
          path = error_shape["code"]
          return [] unless path

          schema = error_responses.keys.sort.filter_map do |status|
            candidate = SpecTools.media_schema(SpecTools.resolve(error_responses[status], registry))
            candidate unless candidate.empty?
          end.first || {}
          Array(SpecTools.node_at(schema, path)["enum"]).compact.map(&:to_s)
        end

        def pick_code(enum, hints, fallback)
          return fallback if enum.empty?

          enum.find { |code| code.match?(hints) } || fallback
        end

        def read_example_path(body, path)
          path.to_s.split(".").reduce(body) do |current, segment|
            current.is_a?(Hash) ? current[segment] : nil
          end
        end

        def request_schema
          @request_schema ||= begin
            resolved = SpecTools.resolve(context.create_operation&.request_schema, registry)
            SpecTools.media_schema(resolved)
          end
        end

        def callback_schema
          @callback_schema ||= begin
            resolved = SpecTools.resolve(context.callback_operation&.request_schema, registry)
            SpecTools.media_schema(resolved)
          end
        end
      end
    end
  end
end
