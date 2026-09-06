# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module IR
    class PassManagerTest < Minitest::Test
      include IRTestSupport

      # A pass that quietly drops the HTTP call: the terminator still switches on
      # %response.status, so the pipeline must be rejected rather than shipped.
      class BrokenPass
        def name
          :broken_pass
        end

        def call(program)
          Program.new(
            provider_name: program.provider_name,
            procedures: program.procedures.map do |procedure|
              Procedure.new(
                name: procedure.name,
                parameters: procedure.parameters,
                return_type: procedure.return_type,
                instructions: procedure.instructions.reject { |instruction| instruction.opcode == :http_request },
                terminator: procedure.terminator,
                metadata: procedure.metadata
              )
            end,
            metadata: program.metadata
          )
        end
      end

      def test_unknown_level_is_rejected
        error = assert_raises(ArgumentError) { PassManager.new(level: :O9) }
        assert_includes error.message, "unknown optimization level"
      end

      def test_o0_only_verifies_and_leaves_the_program_untouched
        original = lowered(:novapay)
        result = optimize(original, level: :O0)

        assert_predicate result, :success?
        assert_same original, result.program
        assert_empty result.statistics.entries
        assert_equal 0, result.statistics.removed_total
        assert_equal instruction_count(original), result.statistics.instructions_after
      end

      def test_o1_runs_the_documented_pipeline_in_order
        assert_equal(
          %i[constant_fold common_subexpression_elimination redundant_check_elimination dead_code_elimination],
          PassManager.new(level: :O1).pass_names
        )
      end

      def test_o1_output_verifies_for_every_specification
        IRTestSupport::SPECIFICATIONS.each_key do |provider|
          result = optimize(lowered(provider), profile: profile)

          assert_predicate result, :success?, "#{provider}: #{result.diagnostics.join("\n")}"
          verification = Verifier.new.call(result.program)
          assert_predicate verification, :success?, "#{provider}: #{verification.diagnostics.join("\n")}"
        end
      end

      def test_o1_never_drops_an_effect_unless_a_pass_proved_it_redundant
        IRTestSupport::SPECIFICATIONS.each_key do |provider|
          original = lowered(provider)
          result = optimize(original, profile: profile)

          proven = result.statistics.removals.map(&:opcode)
          expected = effect_signature(original).reject { |opcode, _effects| proven.include?(opcode) }

          assert_equal expected, effect_signature(result.program),
            "#{provider}: an instruction with effects disappeared without a recorded proof"
        end
      end

      def test_o1_keeps_every_procedure_and_terminator
        IRTestSupport::SPECIFICATIONS.each_key do |provider|
          original = lowered(provider)
          result = optimize(original, profile: profile)

          assert_equal original.procedures.map(&:name), result.program.procedures.map(&:name)
          assert_equal original.procedures.map(&:terminator), result.program.procedures.map(&:terminator)
        end
      end

      # The demo assertion: -O1 is strictly smaller than -O0 and the statistics
      # say exactly which pass removed what.
      def test_o1_is_strictly_smaller_than_o0_and_statistics_explain_the_difference
        original = lowered(:novapay)
        result = optimize(original, profile: profile)
        statistics = result.statistics

        assert_operator instruction_count(result.program), :<, instruction_count(original)
        assert_equal instruction_count(original), statistics.instructions_before
        assert_equal instruction_count(result.program), statistics.instructions_after
        assert_operator statistics.removed_total, :>, 0
        assert_predicate statistics, :explained?

        statistics.entries.each do |entry|
          assert_equal entry.removed, entry.removals.length,
            "#{entry.pass} removed #{entry.removed} instructions but recorded #{entry.removals.length} reasons"
        end
        assert(statistics.removals.all? { |removal| !removal.reason.empty? })
        assert_operator statistics.removed_by(:constant_fold), :>, 0
      end

      def test_every_specification_shrinks_at_o1
        IRTestSupport::SPECIFICATIONS.each_key do |provider|
          original = lowered(provider)
          result = optimize(original, profile: profile)

          assert_operator instruction_count(result.program), :<, instruction_count(original), provider.to_s
          assert_predicate result.statistics, :explained?, provider.to_s
        end
      end

      def test_the_pipeline_is_byte_for_byte_deterministic
        IRTestSupport::SPECIFICATIONS.each_key do |provider|
          first = optimize(lowered(provider), profile: profile)
          second = optimize(lowered(provider), profile: profile)

          assert_equal printed(first.program), printed(second.program), provider.to_s
          assert_equal first.statistics.to_h, second.statistics.to_h, provider.to_s
          assert_equal first.diagnostics.map(&:to_s), second.diagnostics.map(&:to_s), provider.to_s
        end
      end

      def test_a_pass_that_breaks_verification_is_reported_and_rolled_back
        original = lowered(:novapay)
        result = optimize(original, passes: [BrokenPass.new])

        refute_predicate result, :success?
        assert_includes diagnostic_codes(result), "MIR-PASS-001"
        assert_same original, result.program
        assert(fatal_messages(result).any? { |message| message.include?("undefined value %response.status") })
      end

      def test_a_program_that_does_not_verify_is_never_optimized
        broken = program(
          procedure(
            name: :create_request,
            instructions: [instruction(result: "%x", opcode: :load, arguments: { path: "%missing" })]
          )
        )
        result = optimize(broken)

        refute_predicate result, :success?
        assert_empty result.statistics.entries
        assert_same broken, result.program
      end

      def test_verification_diagnostics_are_not_reported_twice
        result = optimize(lowered(:novapay), profile: profile)

        codes = diagnostic_codes(result)
        assert_equal codes.uniq.length, codes.length, result.diagnostics.join("\n")
      end
    end
  end
end
