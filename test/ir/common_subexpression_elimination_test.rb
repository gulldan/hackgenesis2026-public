# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module IR
    module Passes
      class CommonSubexpressionEliminationTest < Minitest::Test
        include IRTestSupport

        PLATFORM_ID = Domain::Types::Identifier.new(domain: :platform)
        PROVIDER_ID = Domain::Types::Identifier.new(domain: :provider)

        def setup
          @pass = CommonSubexpressionElimination.new
        end

        def test_it_reports_its_name
          assert_equal :common_subexpression_elimination, @pass.name
        end

        def test_it_collapses_a_repeated_load_and_rewrites_every_use
          source = program(
            procedure(
              name: :create_request,
              instructions: [
                instruction(result: "%id", opcode: :load, arguments: { path: "operation.id" }, type: PLATFORM_ID),
                instruction(result: "%id_again", opcode: :load, arguments: { path: "operation.id" }, type: PLATFORM_ID),
                instruction(result: "%key", opcode: :uuid5, arguments: { namespace: "novapay", name: "%id_again" }),
                instruction(result: "%body", opcode: :object, arguments: { fields: { external_id: "%id_again", key: "%key" } })
              ],
              terminator: terminator(arguments: { value: "%id_again" })
            )
          )

          optimized = @pass.call(source).procedure(:create_request)

          assert_equal %w[%id %key %body], optimized.instructions.map(&:result)
          assert_equal "%id", optimized.instructions[1].arguments[:name]
          assert_equal({ external_id: "%id", key: "%key" }, optimized.instructions[2].arguments[:fields])
          assert_equal "%id", optimized.terminator.arguments[:value]
          assert_equal ["%id_again"], @pass.removals.map(&:result)
          assert_includes @pass.removals.first.reason, "recomputes %id"
        end

        def test_it_collapses_chains_in_a_single_forward_walk
          source = program(
            procedure(
              name: :create_request,
              instructions: [
                instruction(result: "%a", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
                instruction(result: "%b", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
                instruction(result: "%sa", opcode: :scale, arguments: { input: "%a", factor: 100 }, type: MINOR_MONEY),
                instruction(result: "%sb", opcode: :scale, arguments: { input: "%b", factor: 100 }, type: MINOR_MONEY),
                instruction(result: "%body", opcode: :object, arguments: { fields: { amount: "%sb" } })
              ]
            )
          )

          optimized = @pass.call(source).procedure(:create_request)

          assert_equal %w[%a %sa %body], optimized.instructions.map(&:result)
          assert_equal({ amount: "%sa" }, optimized.instructions.last.arguments[:fields])
          assert_equal %w[%b %sb], @pass.removals.map(&:result).sort
        end

        def test_identical_shape_but_different_type_is_a_different_expression
          source = program(
            procedure(
              name: :process_callback,
              instructions: [
                instruction(result: "%a", opcode: :extract, arguments: { input: "payload", path: "id" }, type: PLATFORM_ID),
                instruction(result: "%b", opcode: :extract, arguments: { input: "payload", path: "id" }, type: PROVIDER_ID)
              ],
              terminator: terminator(arguments: { left: "%a", right: "%b" })
            )
          )

          optimized = @pass.call(source).procedure(:process_callback)

          assert_equal %w[%a %b], optimized.instructions.map(&:result)
          assert_empty @pass.removals
        end

        def test_effectful_instructions_are_never_merged
          call = instruction(result: "%r1", opcode: :http_request, arguments: { method: "POST", path: "/payouts" }, type: RESPONSE, effects: %i[io raises])
          again = instruction(result: "%r2", opcode: :http_request, arguments: { method: "POST", path: "/payouts" }, type: RESPONSE, effects: %i[io raises])
          source = program(procedure(name: :create_request, instructions: [call, again]))

          optimized = @pass.call(source).procedure(:create_request)

          assert_equal [call, again], optimized.instructions
          assert_empty @pass.removals
        end

        def test_argument_order_does_not_hide_a_common_subexpression
          source = program(
            procedure(
              name: :create_request,
              instructions: [
                instruction(result: "%a", opcode: :scale, arguments: { input: "operation.amount", factor: 100 }, type: MINOR_MONEY),
                instruction(result: "%b", opcode: :scale, arguments: { factor: 100, input: "operation.amount" }, type: MINOR_MONEY)
              ],
              terminator: terminator(arguments: { value: "%b" })
            )
          )

          optimized = @pass.call(source).procedure(:create_request)

          assert_equal ["%a"], optimized.instructions.map(&:result)
          assert_equal "%a", optimized.terminator.arguments[:value]
        end

        def test_the_surviving_object_type_no_longer_names_a_deleted_value
          fields = { external_id: "%id_again" }
          source = program(
            procedure(
              name: :create_request,
              instructions: [
                instruction(result: "%id", opcode: :load, arguments: { path: "operation.id" }, type: PLATFORM_ID),
                instruction(result: "%id_again", opcode: :load, arguments: { path: "operation.id" }, type: PLATFORM_ID),
                instruction(
                  result: "%body", opcode: :object, arguments: { fields: fields },
                  type: Domain::Types::Object.new(name: "ProviderRequest", fields: fields)
                )
              ]
            )
          )

          optimized = @pass.call(source).procedure(:create_request)

          assert_equal({ external_id: "%id" }, optimized.instructions.last.type.fields)
        end

        def test_it_preserves_the_program_when_there_is_nothing_to_merge
          source = program(minimum_amount_check)

          assert_equal source.procedure(:check_conditions), @pass.call(source).procedure(:check_conditions)
          assert_empty @pass.removals
        end

        def test_novapay_mir_survives_the_pass_unchanged_but_verified
          optimized = @pass.call(lowered(:novapay))

          assert_predicate Verifier.new.call(optimized), :success?
        end
      end
    end
  end
end
