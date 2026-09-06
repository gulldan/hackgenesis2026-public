# frozen_string_literal: true

require_relative "../../patterns/ecma262"

module PayCompiler
  module Emission
    module ContextParts
      class RequestContract
        def initialize(schema:, create_operation:)
          @schema = schema
          @create_operation = create_operation
          freeze
        end

        def phone_pattern
          source = constraint(%w[recipient phone], :pattern) || constraint(%w[phone], :pattern)
          source && Patterns::ECMA262.to_ruby_source(source)
        rescue Patterns::ECMA262::Unsupported => error
          raise InvalidCompilation, "compiled phone pattern is not executable: #{error.message}"
        end

        def external_id_max_length
          constraint(%w[external_id], :maxLength, :max_length)
        end

        def recipient_types
          Array(constraint(%w[recipient type], :enum)).map(&:to_s).sort
        end

        def default_recipient_type
          recipient_types.one? ? recipient_types.first : nil
        end

        def request_payload_contract
          payload_contract_for(create_operation) || { "required" => [], "fields" => {} }.freeze
        end

        # The same compilation for any operation that sends a body, so a
        # request the create path does not build is still checked against the
        # schema its own operation declares. Nil when the operation declares no
        # request schema: nothing to check is not the same as nothing allowed.
        def payload_contract_for(operation)
          schema.payload_contract(operation&.request_schema)
        end

        private

        attr_reader :schema, :create_operation

        def constraint(path, *keys)
          schema.constraint(create_operation&.request_schema, path, *keys)
        end
      end
    end
  end
end
