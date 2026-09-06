# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Runner
      class Document
        attr_reader :context, :writer, :registry, :machine

        def initialize(context)
          @context = context
          @writer = Emission::LineWriter.new
          @registry = SpecTools.registry(context)
          @machine = SpecTools.state_machine(
            context.status_map,
            preferred_states: context.callback_event_status_map.values
          )
        end

        def emit(text, indent: 0)
          pad = "  " * indent
          text.chomp.split("\n", -1).each { |line| writer << (line.empty? ? "" : "#{pad}#{line}") }
        end

        def ruby(value)
          Emission::Support.ruby_string(value)
        end

        def create_operation
          context.create_operation
        end

        def status_operation
          context.status_operation
        end

        def mock_module
          "#{context.provider_class}Mock"
        end

        def service_class
          "Provider::#{context.provider_class}Service"
        end

        def signed_callbacks?
          context.callback? && context.signature_header &&
            %w[hmac-sha256 jws-rs256].include?(context.signature_algorithm.to_s)
        end

        def unsigned_callbacks?
          context.callback? && context.signature_header.to_s.empty?
        end

        def callback_drivable?
          callback_drive_blocker.nil?
        end

        def callback_drive_blocker
          unless signed_callbacks? || unsigned_callbacks?
            return "callback signing is #{context.signature_algorithm || 'unresolved'}"
          end

          event_map = context.callback_event_status_map
          return if event_map.empty? || event_map.value?(machine["success"])

          "no callback event maps to terminal approved state #{machine['success']}"
        end

        def seed_state
          machine["initial"]
        end

        def seed_platform_status
          context.status_map[seed_state] || "in_progress"
        end

        def seeded_scenarios?
          return false if create_operation || seed_state.nil?

          !status_operation.nil? || (context.callback? && !machine["success"].nil?)
        end

        def provider_headers
          auth = context.auth
          return "{}" unless auth["header"]

          value = auth["scheme"] ? "\"#{auth["scheme"]} \#{API_KEY}\"" : "API_KEY"
          "{ #{ruby(auth["header"])} => #{value} }"
        end

        def idempotency_supported?
          create = create_operation
          return false unless create

          Array(Emission::Support.plain(create.parameters)).any? do |parameter|
            parameter.is_a?(Hash) && parameter["name"].to_s.match?(/idempot/i)
          end
        end

        def replay_code
          create = create_operation
          return nil unless create

          codes = context.response_pairs(create).filter_map do |status, _response|
            Emission::Support.numeric_status(status)
          end
          codes.include?(409) ? 409 : nil
        end

        def invalid_request
          broken_request["payload"]
        end

        def invalid_request_description
          broken_request["description"]
        end

        def invalid_request_operation
          broken_request["operation"]
        end

        def response_amount_is_object?
          amount_path = context.response_amount_path(status_operation).to_s
          currency_path = context.response_currency_path(status_operation).to_s
          !amount_path.empty? && currency_path.start_with?("#{amount_path}.")
        end

        private

        def broken_request
          @broken_request ||= validation_candidates.lazy.filter_map do |operation|
            broken_request_for(operation)
          end.first || {}
        end

        def validation_candidates
          others = context.operations.select do |operation|
            operation.direction == "outbound" &&
              operation != create_operation &&
              %w[POST PUT PATCH].include?(operation.method.to_s.upcase) &&
              operation.path.to_s.start_with?("/") &&
              !operation.path.to_s.include?("{")
          end
          [create_operation].compact + others.sort_by do |operation|
            [operation.path.to_s, operation.method.to_s, operation.id.to_s]
          end
        end

        def broken_request_for(operation)
          resolved = SpecTools.resolve(operation.request_schema, registry)
          schema = SpecTools.media_schema(resolved)
          example = Emission::SchemaExamples.all(resolved).first
          example = example.is_a?(Hash) ? Emission::Support.plain(example) : {}
          return nil if schema.empty? || example.empty?

          below_minimum_request(operation, schema, example) || missing_field_request(operation, schema, example)
        end

        def below_minimum_request(operation, schema, example)
          amount_path = SpecTools.field_path(schema, SpecTools::AMOUNT_NAMES)
          node = amount_path ? SpecTools.node_at(schema, amount_path) : {}
          return nil unless node["minimum"].is_a?(Numeric)

          {
            "payload" => write_path(Domain::Immutable.deep_dup(example), amount_path, 1),
            "description" => "an amount below the provider minimum of #{node['minimum']} (the classic unit-conversion mistake)",
            "operation" => operation
          }
        end

        def missing_field_request(operation, schema, example)
          required = Array(schema["required"]).map(&:to_s)
          name = required.find { |field| example.key?(field) } || required.first
          return nil unless name

          {
            "payload" => Domain::Immutable.deep_dup(example).reject { |key, _value| key == name },
            "description" => "a request missing the required #{name} field",
            "operation" => operation
          }
        end

        def write_path(document, path, value)
          segments = path.to_s.split(".")
          leaf = segments.pop
          parent = segments.reduce(document) do |current, segment|
            current[segment] = {} unless current[segment].is_a?(Hash)
            current[segment]
          end
          parent[leaf] = value
          document
        end
      end
    end
  end
end
