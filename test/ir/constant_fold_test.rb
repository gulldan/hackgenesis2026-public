# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module IR
    module Passes
      class ConstantFoldTest < Minitest::Test
        include IRTestSupport

        def setup
          @pass = ConstantFold.new
        end

        def scaled_check(extra_use: false)
          instructions = [
            instruction(result: "%amount", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
            instruction(result: "%provider_amount", opcode: :scale, arguments: { input: "%amount", factor: 100, rounding: :half_even }, type: MINOR_MONEY),
            instruction(result: "%minimum", opcode: :const, arguments: { value: 100_000 }, type: MINOR_MONEY),
            instruction(result: "%amount_ok", opcode: :compare_gte, arguments: { left: "%provider_amount", right: "%minimum" }, type: BOOLEAN),
            instruction(opcode: :guard, arguments: { predicate: "%amount_ok", failure: "amount_too_low" }, type: RESULT, effects: [:control])
          ]
          instructions << instruction(result: "%body", opcode: :object, arguments: { fields: { amount: "%provider_amount" } }) if extra_use
          program(procedure(name: :check_conditions, instructions: instructions))
        end

        def test_it_reports_its_name
          assert_equal :constant_fold, @pass.name
        end

        def test_it_rewrites_the_threshold_into_platform_units
          optimized = @pass.call(scaled_check).procedure(:check_conditions)

          assert_equal %w[%amount %minimum %amount_ok], optimized.instructions.filter_map(&:result)
          minimum = optimized.instructions.find { |item| item.result == "%minimum" }
          assert_equal "1000", minimum.arguments[:value]
          assert_equal MONEY, minimum.type
          comparison = optimized.instructions.find { |item| item.result == "%amount_ok" }
          assert_equal "%amount", comparison.arguments[:left]
          assert_predicate Verifier.new.call(@pass.call(scaled_check)), :success?
        end

        def test_it_records_the_removed_conversion_with_a_reason
          @pass.call(scaled_check)

          assert_equal ["%provider_amount"], @pass.removals.map(&:result)
          assert_equal :constant_fold, @pass.removals.first.pass
          assert_includes @pass.removals.first.reason, "threshold rewritten to Money<RUB,major,decimal>"
        end

        def test_a_conversion_with_another_consumer_survives_the_fold
          optimized = @pass.call(scaled_check(extra_use: true)).procedure(:check_conditions)

          assert_includes optimized.instructions.map(&:result), "%provider_amount"
          assert_empty @pass.removals
        end

        def test_removals_are_reset_between_calls
          @pass.call(scaled_check)
          @pass.call(program(minimum_amount_check))

          assert_empty @pass.removals
        end
      end
    end
  end
end
