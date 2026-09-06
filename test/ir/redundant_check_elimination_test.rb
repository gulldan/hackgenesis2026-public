# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module IR
    module Passes
      class RedundantCheckEliminationTest < Minitest::Test
        include IRTestSupport

        STRING = Domain::Types::STRING
        CONTRACT_PARAMETERS = { operation: "Operation", request_method: "RequestMethod" }.freeze

        def setup
          @pass = RedundantCheckElimination.new
        end

        def test_it_reports_its_name
          assert_equal :redundant_check_elimination, @pass.name
        end

        # check_conditions proves "amount >= 1000" and "requisite matches ^7\d{10}$";
        # create_request re-checks both, and the profile guarantees the order.
        def test_checks_proven_by_check_conditions_are_removed_from_create_request
          source = program(
            guarded_procedure(:check_conditions, "a"),
            guarded_procedure(:create_request, "b")
          )

          optimized = @pass.call(source)

          assert_equal 7, optimized.procedure(:check_conditions).instructions.length
          assert_empty optimized.procedure(:create_request).instructions.select { |item| item.opcode == :guard }
          assert_equal %i[guard guard], @pass.removals.map(&:opcode)
          assert(@pass.removals.all? { |removal| removal.procedure == :create_request })
          assert_includes @pass.removals.first.reason, "check_conditions:guard(amount_too_low)"
          assert_includes @pass.removals.last.reason, "check_conditions:guard(invalid_requisite)"
        end

        def test_the_dead_operands_of_a_removed_check_are_cleaned_up_by_the_pipeline
          source = program(
            guarded_procedure(:check_conditions, "a"),
            guarded_procedure(:create_request, "b")
          )

          result = optimize(source, profile: profile)

          assert_predicate result, :success?
          assert_empty result.program.procedure(:create_request).instructions
          assert_equal 2, result.statistics.removed_by(:redundant_check_elimination)
          assert_equal 5, result.statistics.removed_by(:dead_code_elimination)
          assert_includes result.diagnostics.map(&:code), "MIR-OPT-001"
        end

        def test_a_check_the_contract_does_not_dominate_is_kept
          %i[fetch_status process_callback].each do |name|
            source = program(guarded_procedure(:check_conditions, "a"), guarded_procedure(name, "b"))

            optimized = @pass.call(source)

            assert_equal 2, optimized.procedure(name).instructions.count { |item| item.opcode == :guard }, name.to_s
            assert_empty @pass.removals, name.to_s
          end
        end

        def test_a_different_threshold_is_a_different_fact
          source = program(
            minimum_amount_check(minimum: "1000"),
            minimum_amount_check(procedure_name: :create_request, minimum: "2000")
          )

          optimized = @pass.call(source)

          assert_equal 1, optimized.procedure(:create_request).instructions.count { |item| item.opcode == :guard }
          assert_empty @pass.removals
        end

        def test_a_predicate_derived_from_an_effectful_value_is_never_provable
          body = lambda do |name|
            procedure(
              name: name,
              parameters: CONTRACT_PARAMETERS,
              instructions: [
                instruction(result: "%live", opcode: :http_request, arguments: { path: "/limits" }, type: RESPONSE, effects: %i[io raises]),
                instruction(result: "%ok", opcode: :compare_gte, arguments: { left: "%live", right: "%live" }, type: BOOLEAN),
                instruction(opcode: :guard, arguments: { predicate: "%ok", failure: "over_limit" }, type: RESULT, effects: [:control])
              ],
              terminator: terminator(opcode: :switch, arguments: { value: "%live.status" }, targets: { "_" => "unknown" })
            )
          end
          source = program(body.call(:check_conditions), body.call(:create_request))

          @pass.call(source)

          assert_empty @pass.removals
        end

        def test_a_fact_does_not_cross_a_boundary_that_rebinds_its_contract_root
          source = program(
            minimum_amount_check,
            minimum_amount_check(procedure_name: :create_request, parameters: { operation: "RefundOperation", request_method: "RequestMethod" })
          )

          @pass.call(source)

          assert_empty @pass.removals
        end

        def test_a_repeated_check_inside_one_procedure_is_removed
          instructions = minimum_amount_check.instructions
          source = program(
            procedure(
              name: :process_callback,
              parameters: { payload: "CallbackEnvelope" },
              instructions: instructions + [instructions.last]
            )
          )

          optimized = @pass.call(source)

          assert_equal 4, optimized.procedure(:process_callback).instructions.length
          assert_equal 1, @pass.removals.length
          assert_includes @pass.removals.first.reason, "process_callback:guard(amount_too_low)"
        end

        def test_a_check_whose_result_is_still_read_is_kept
          check = instruction(result: "%checked", opcode: :constrain, arguments: { predicate: "%amount_ok" }, type: RESULT, effects: [:control])
          instructions = minimum_amount_check.instructions[0..2] + [check, check.with(result: "%checked_again")] +
                         [instruction(result: "%body", opcode: :object, arguments: { fields: { proof: "%checked_again" } })]
          source = program(procedure(name: :create_request, parameters: CONTRACT_PARAMETERS, instructions: instructions))

          optimized = @pass.call(source)

          assert_equal %w[%checked %checked_again], optimized.procedure(:create_request).instructions.select { |item| item.opcode == :constrain }.map(&:result)
          assert_empty @pass.removals
        end

        def test_without_guarantee_edges_the_pass_is_purely_intraprocedural
          source = program(guarded_procedure(:check_conditions, "a"), guarded_procedure(:create_request, "b"))

          pass = RedundantCheckElimination.new(guarantees: {})
          pass.call(source)

          assert_empty pass.removals
        end

        def test_the_guarantee_edges_come_from_the_target_profile_contract
          pass = RedundantCheckElimination.for_profile(profile)

          assert_equal({ create_request: %i[check_conditions] }, pass.guarantees)
        end

        def test_a_profile_without_the_contract_flow_yields_no_guarantees
          empty = Struct.new(:contract).new(
            { "procedures" => { "create_request" => [], "check_conditions" => [] } }
          )

          assert_empty RedundantCheckElimination.for_profile(empty).guarantees
        end

        def test_the_real_specifications_have_no_provably_redundant_check
          IRTestSupport::SPECIFICATIONS.each_key do |provider|
            pass = RedundantCheckElimination.for_profile(profile)
            pass.call(lowered(provider))

            assert_empty pass.removals, "#{provider}: a check was removed without a matching proof"
          end
        end

        private

        # The shape create_request would have if the lowerer re-emitted the
        # preconditions it already lowered into check_conditions.
        def guarded_procedure(name, prefix)
          procedure(
            name: name,
            parameters: name == :process_callback ? { payload: "CallbackEnvelope" } : CONTRACT_PARAMETERS,
            instructions: [
              instruction(result: "%#{prefix}1", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
              instruction(result: "%#{prefix}2", opcode: :const, arguments: { value: "1000" }, type: MONEY),
              instruction(result: "%#{prefix}3", opcode: :compare_gte, arguments: { left: "%#{prefix}1", right: "%#{prefix}2" }, type: BOOLEAN),
              instruction(opcode: :guard, arguments: { predicate: "%#{prefix}3", failure: "amount_too_low" }, type: RESULT, effects: [:control]),
              instruction(result: "%#{prefix}4", opcode: :load, arguments: { path: "operation.payout_requisite" }, type: STRING),
              instruction(result: "%#{prefix}5", opcode: :match_pattern, arguments: { input: "%#{prefix}4", pattern: "^7\\d{10}$" }, type: BOOLEAN),
              instruction(opcode: :guard, arguments: { predicate: "%#{prefix}5", failure: "invalid_requisite" }, type: RESULT, effects: [:control])
            ]
          )
        end
      end
    end
  end
end
