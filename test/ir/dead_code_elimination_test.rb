# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module IR
    module Passes
      class DeadCodeEliminationTest < Minitest::Test
        include IRTestSupport

        def setup
          @pass = DeadCodeElimination.new
        end

        def test_it_reports_its_name
          assert_equal :dead_code_elimination, @pass.name
        end

        def test_it_removes_a_chain_of_dead_definitions_in_one_call
          source = program(
            procedure(
              name: :create_request,
              instructions: [
                instruction(result: "%a", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
                instruction(result: "%b", opcode: :scale, arguments: { input: "%a", factor: 100 }, type: MINOR_MONEY),
                instruction(result: "%c", opcode: :format_decimal, arguments: { input: "%b" }, type: MINOR_MONEY)
              ]
            )
          )

          optimized = @pass.call(source)

          assert_empty optimized.procedure(:create_request).instructions
          assert_equal %w[%a %b %c], @pass.removals.map(&:result).sort
          assert(@pass.removals.all? { |removal| removal.pass == :dead_code_elimination })
          assert(@pass.removals.all? { |removal| removal.reason.include?("never read") })
        end

        def test_it_keeps_values_that_feed_an_effectful_instruction
          source = program(
            procedure(
              name: :create_request,
              instructions: [
                instruction(result: "%a", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
                instruction(result: "%body", opcode: :object, arguments: { fields: { amount: "%a" } }),
                instruction(result: "%dead", opcode: :const, arguments: { value: "1" }),
                instruction(result: "%response", opcode: :http_request, arguments: { body: "%body" }, type: RESPONSE, effects: %i[io raises])
              ],
              terminator: terminator(opcode: :switch, arguments: { value: "%response.status" }, targets: { "200" => "success", "_" => "unknown" })
            )
          )

          optimized = @pass.call(source)

          assert_equal %w[%a %body %response], optimized.procedure(:create_request).instructions.map(&:result)
          assert_equal ["%dead"], @pass.removals.map(&:result)
        end

        def test_it_never_removes_an_instruction_with_a_protected_effect
          effects = { io: :http_request, crypto: :verify_signature, raises: :parse, control: :guard }
          instructions = effects.map do |effect, opcode|
            instruction(result: "%#{effect}", opcode: opcode, arguments: {}, type: RESULT, effects: [effect])
          end
          source = program(procedure(name: :create_request, instructions: instructions))

          optimized = @pass.call(source)

          assert_equal instructions, optimized.procedure(:create_request).instructions
          assert_empty @pass.removals
        end

        def test_it_never_removes_control_flow_instructions_without_a_result
          instructions = [
            instruction(opcode: :guard, arguments: { predicate: "%ok", failure: "nope" }, type: RESULT, effects: [:control]),
            instruction(opcode: :unsupported, arguments: { reason: "no status operation" }, type: RESULT, effects: [:control])
          ]
          source = program(procedure(name: :fetch_status, instructions: instructions))

          assert_equal instructions, @pass.call(source).procedure(:fetch_status).instructions
        end

        def test_a_terminator_field_access_keeps_the_whole_value_alive
          source = program(
            procedure(
              name: :fetch_status,
              instructions: [instruction(result: "%response", opcode: :const, arguments: { value: "x" }, type: RESPONSE)],
              terminator: terminator(opcode: :switch, arguments: { value: "%response.status" }, targets: { "_" => "unknown" })
            )
          )

          optimized = @pass.call(source)

          assert_equal ["%response"], optimized.procedure(:fetch_status).instructions.map(&:result)
        end

        def test_it_leaves_a_program_with_no_dead_code_alone
          source = program(minimum_amount_check)

          optimized = @pass.call(source)

          assert_equal source.procedure(:check_conditions), optimized.procedure(:check_conditions)
          assert_empty @pass.removals
        end

        def test_removals_are_reset_between_calls
          source = program(
            procedure(name: :create_request, instructions: [instruction(result: "%a", opcode: :const, arguments: { value: "1" })])
          )

          @pass.call(source)
          assert_equal 1, @pass.removals.length

          @pass.call(@pass.call(source))
          assert_empty @pass.removals
        end

        def test_it_records_the_pass_in_program_metadata
          optimized = @pass.call(program(minimum_amount_check))

          assert_includes optimized.metadata[:passes], "dce"
          assert optimized.metadata[:optimized]
        end
      end
    end
  end
end
