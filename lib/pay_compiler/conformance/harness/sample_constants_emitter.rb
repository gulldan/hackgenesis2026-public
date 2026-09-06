# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Harness
      class SampleConstantsEmitter
        def initialize(context:, data:, output:)
          @context = context
          @data = data
          @output = output
        end

        def emit
          output << "  # Sample operation values, inverted from the provider's own request"
          output << "  # example through the compiled field mappings."
          output << "  SAMPLE_OPERATION_ID = #{output.ruby(data.sample_identifier)}"
          output << "  SAMPLE_AMOUNT = BigDecimal(#{output.ruby(data.sample_amount)})"
          output << "  SAMPLE_CURRENCY = #{output.ruby_or_nil(data.sample_currency)}"
          output << "  SAMPLE_PAYOUT_REQUISITE = #{output.literal(data.sample_requisite, 1)}.freeze"
          output << "  MINIMUM_AMOUNT = #{context.minimum_amount ? "BigDecimal(#{output.ruby(context.minimum_amount)})" : "nil"}"
          output << "  BELOW_MINIMUM_AMOUNT = #{data.below_minimum_amount ? "BigDecimal(#{output.ruby(data.below_minimum_amount)})" : "nil"}"
          output << ""
        end

        private

        attr_reader :context, :data, :output
      end
    end
  end
end
