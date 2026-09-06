# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Harness
      class HeaderEmitter
        def initialize(context:, output:)
          @context = context
          @output = output
        end

        def emit
          output << "# frozen_string_literal: true"
          output << ""
          output << "# Generated deterministically by PayCompiler. Do not edit by hand."
          output << "#"
          output << "# Stubs of the target platform contract (#{context.provider_name} integration)."
          output << "# The generated service subclasses Provider::BaseService and calls"
          output << "# success/failure and the atomic callback transition on it; those hooks plus"
          output << "# the HTTP client and the operation double are all that it needs to run."
          output << "require \"bigdecimal\""
          output << "require \"json\""
          output << "require \"net/http\""
          output << "require \"uri\""
          output << ""
        end

        private

        attr_reader :context, :output
      end
    end
  end
end
