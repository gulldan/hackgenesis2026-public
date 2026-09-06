# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Harness
      class ErrorsEmitter
        def initialize(output)
          @output = output
        end

        def emit
          output.block(<<~'RUBY')
            class Error < StandardError; end

            # Raised by the strict client helpers so a caller can distinguish a
            # throttled provider from a rejected one without inspecting codes.
            class RateLimitError < Error; end
            class UnauthorizedError < Error; end
            class TransportError < Error; end

          RUBY
        end

        private

        attr_reader :output
      end
    end
  end
end
