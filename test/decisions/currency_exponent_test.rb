# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Decisions
    # ISO 4217 gives CLP no minor unit; several payment providers document it
    # with two decimals. The difference is a factor of a hundred on a real
    # transfer, so it is a decision, not a default: the compiler blocks until
    # somebody records the exponent, and nothing about how the operator spelled
    # `--provider` may decide it.
    class CurrencyExponentTest < Minitest::Test
      include DecisionsFixture

      MONEY_CONVERSIONS = %i[scale scale_currency round_integer format_decimal preserve_decimal money_object].freeze
      CONTESTED = "CLP"
      # The platform passes Money<RUB,decimal>; CLP is the currency the provider
      # declares. The exponent that scales it is read at run time out of the
      # table this compilation emitted.
      PLATFORM_CURRENCY = "RUB"

      # The demonstrated defect: two spellings of the same provider, one
      # specification, a hundredfold difference in the amount that leaves.
      def test_provider_spelling_does_not_move_the_decimal_point
        with_spec do |path|
          prefixed = compile_source(path, provider: "adyen_checkout_v71")
          infixed = compile_source(path, provider: "checkout_adyen")

          assert_equal exponent_table(infixed), exponent_table(prefixed)
          assert_equal money_mapping(infixed), money_mapping(prefixed)
          assert_nil money_factor(prefixed), "a contested exponent must not turn into a scaling factor by itself"
        end
      end

      # And the agreement is not a silent agreement on one of the two readings:
      # with nothing recorded the exponent is absent and the money path blocks.
      def test_an_unrecorded_exponent_blocks_the_money_path
        with_spec do |path|
          result = compile_source(path, provider: "adyen_checkout_v71")

          assert_includes codes(result), "MONEY-EXPONENT-CONTESTED-001"
          refute result.releasable?, "an unrecorded money-affecting exponent must not clear release"
          refute exponent_table(result).key?(CONTESTED), "an exponent nobody established must not be emitted"

          # Blocked is not the same as broken: the artifacts that explain the
          # blockage are still written, including the fixtures that would
          # otherwise have to spend a currency nothing can encode.
          written = Dir.mktmpdir do |directory|
            Emission::Pipeline.call(compilation: result.compilation, output_dir: directory)
            Dir.children(directory)
          end

          assert_includes written, "fixtures.json"

          # A blocked bundle still has to agree with itself: the harness seeds the
          # currency the service accepts, so nobody reads the package as broken
          # when it is merely waiting for one recorded answer.
          Dir.mktmpdir do |directory|
            Emission::Pipeline.call(compilation: result.compilation, output_dir: directory)
            harness = File.read(File.join(directory, "conformance", "platform_contract.rb"))
            service = File.read(Dir.glob(File.join(directory, "*_service.rb")).fetch(0))

            assert_includes service, %(ALLOWED_CURRENCIES = ["#{CONTESTED}"])
            assert_includes harness, %(SAMPLE_CURRENCY = "#{CONTESTED}"),
              "the harness must seed the currency the service accepts, never one it refuses"
            refute result.releasable?, "and the package that contains it stays blocked"
          end
        end
      end

      # The question lives on the same axis machinery as every other decision.
      def test_the_exponent_is_asked_as_a_blocking_question_on_its_own_axis
        with_spec do |path|
          resolver = Resolver.new(compile_source(path, provider: "adyen_checkout_v71").compilation)
          question = only(resolver.questions, "MONEY-EXPONENT-CONTESTED-001")

          assert_equal "money.exponent.CLP", question.subject
          assert_equal "currency_exponent", question.axis
          assert_equal %w[0 2 unresolved], question.values.sort
          assert_equal "unresolved", question.default
          assert question.blocking?
          assert_nil question.assumption, "there is no reading of the specification that settles this"
        end
      end

      # A recorded answer survives a recompile, and is refused when the
      # specification's bytes change.
      def test_a_recorded_answer_is_applied_and_goes_stale_on_a_new_specification
        with_spec do |path|
          lock_path = File.join(File.dirname(path), "decisions.lock.yml")
          resolver = Resolver.new(compile_source(path, provider: "adyen_checkout_v71").compilation)
          question = only(resolver.questions, "MONEY-EXPONENT-CONTESTED-001")
          resolver.lockfile_with({ question => "2" }).write(lock_path)

          answered = compile_source(path, provider: "adyen_checkout_v71", lock_path: lock_path)

          assert_equal 2, exponent_table(answered)[CONTESTED]
          assert_equal 100, money_factor(answered)
          refute_includes codes(answered), "MONEY-EXPONENT-CONTESTED-001"

          File.binwrite(path, "#{File.binread(path)}\n# one byte of drift\n")
          drifted = compile_source(path, provider: "adyen_checkout_v71", lock_path: lock_path)

          assert_includes codes(drifted), "DECISION-LOCK-DIGEST-001"
          refute exponent_table(drifted).key?(CONTESTED), "an answer given for other bytes must not move money"
        end
      end

      private

      def with_spec
        Dir.mktmpdir do |directory|
          path = File.join(directory, "spec.yaml")
          File.binwrite(path, vague_spec("Every amount in this API is in minor units.").sub("[EUR]", "[#{CONTESTED}]"))
          yield path
        end
      end

      def compile_source(path, provider:, lock_path: nil)
        Application::CompileSpecification.new.call(
          spec_path: path,
          provider_name: provider,
          profile: TargetProfileFixture.for_currency(PLATFORM_CURRENCY),
          optimize: false,
          lock_path: lock_path
        )
      end

      def codes(result)
        result.diagnostics.map(&:code)
      end

      def money_instruction(result)
        result.compilation.mir.procedure(:create_request).instructions.find do |instruction|
          MONEY_CONVERSIONS.include?(instruction.opcode)
        end
      end

      def exponent_table(result)
        money_instruction(result)&.arguments&.fetch(:currency_exponents, nil) || {}
      end

      def money_mapping(result)
        result.compilation.mappings.fetch(:money)
      end

      def money_factor(result)
        result.compilation.mappings.dig(:money, :factor)
      end

      def only(questions, code)
        matching = questions.select { |question| question.code == code }
        raise "expected exactly one #{code} question, got #{matching.length}" unless matching.one?

        matching.first
      end
    end
  end
end
