# frozen_string_literal: true

require_relative "../support"
require_relative "action_table"

module PayCompiler
  module Emission
    module RubyService
      class BaseEmitter
        def initialize(context:, writer:)
          @context = context
          @writer = writer
        end

        private

        attr_reader :context, :writer

        # The compiled meaning of `request_method`, shared by every emitter that
        # writes or reads the dispatch table.
        def actions
          @actions ||= ActionTable.new(context)
        end

        def ruby(value)
          Support.ruby_string(value)
        end

        def deep_frozen_literal(value)
          case value
          when Hash
            entries = value.map { |key, item| "#{deep_frozen_literal(key)}=>#{deep_frozen_literal(item)}" }
            "{#{entries.join(', ')}}.freeze"
          when Array
            "[#{value.map { |item| deep_frozen_literal(item) }.join(', ')}].freeze"
          else
            value.inspect
          end
        end

        def ruby_or_nil(value)
          value.nil? || value.to_s.empty? ? "nil" : ruby(value)
        end

        def integer_or_nil(value)
          value.nil? ? "nil" : Integer(value).to_s
        rescue ArgumentError, TypeError
          "nil"
        end
      end
    end
  end
end
