# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Harness
      class OperationDoubleEmitter
        def initialize(output)
          @output = output
        end

        def emit
          output.block(<<~'RUBY')
            # Test double for the platform operation record. Only the fields the
            # target profile binds are present, with the profile's types.
            Operation = Struct.new(:id, :amount, :currency, :payout_requisite, :provider_operation_id, keyword_init: true) do
              def initialize(id: SAMPLE_OPERATION_ID, amount: SAMPLE_AMOUNT, currency: SAMPLE_CURRENCY, payout_requisite: nil, provider_operation_id: nil)
                super(
                  id: id.to_s,
                  amount: amount.nil? ? nil : BigDecimal(amount.to_s),
                  currency: currency,
                  payout_requisite: payout_requisite || Provider.deep_dup(SAMPLE_PAYOUT_REQUISITE),
                  provider_operation_id: provider_operation_id
                )
              end
            end

          RUBY
        end

        private

        attr_reader :output
      end
    end
  end
end
