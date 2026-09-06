# frozen_string_literal: true

require_relative "test_helper"

# Deterministic fuzzing of the compiler's front door.
#
# Seeds SEED..SEED+ITERATIONS-1 are walked over every base specification in the
# repository. The generator is a pure function of the seed, so this suite runs
# the same inputs on every machine; `ruby script/fuzz.rb --iterations 2000` runs
# the same generator over a much longer prefix of the same sequence.
#
# The nine invariants are documented on PayCompilerFuzz::Runner.
class FuzzInvariantsTest < Minitest::Test
  include FuzzTestSupport

  ITERATIONS = Integer(ENV.fetch("FUZZ_ITERATIONS", "5"))
  SEED = Integer(ENV.fetch("FUZZ_SEED", "0"))
  SUBPROCESS_SEEDS = [3, 12, 27].freeze

  def test_mutated_specifications_never_break_an_unfiled_invariant
    unexpected = []
    filed = []

    PayCompilerFuzz.base_specs.each do |base|
      ITERATIONS.times do |offset|
        sample = PayCompilerFuzz::Mutator.sample(base, seed: SEED + offset)
        outcome = runner.call(sample)
        outcome.violations.each do |violation|
          bucket = known?(violation) ? filed : unexpected
          bucket << describe_violation(sample, violation)
        end
      end
    end

    unless filed.empty?
      # Not a failure: these are the counterexamples already recorded in
      # test/fuzz/corpus. They are printed so a green run still says what is
      # broken.
      warn("\nfuzz: #{filed.length} known counterexample(s) still reproduce:")
      filed.uniq.first(10).each { |line| warn("  #{line}") }
    end

    assert_empty(
      unexpected,
      "the fuzzer found #{unexpected.length} violation(s) with no recorded corpus case:\n  #{unexpected.join("\n  ")}",
    )
  end

  # Invariant 1 and 3 are only fully observable from outside the interpreter: a
  # C-level hang cannot be interrupted by Timeout, and the exit status of the
  # process is not the return value of CLI.start. A few samples therefore go
  # through the real binary.
  def test_the_real_binary_exits_with_a_documented_status
    external = PayCompilerFuzz::Runner.new(mode: :subprocess, timeout: 30, check_determinism: false)
    base = PayCompilerFuzz.base_specs.first

    SUBPROCESS_SEEDS.each do |seed|
      sample = PayCompilerFuzz::Mutator.sample(base, seed: seed)
      outcome = external.call(sample)
      unexpected = outcome.violations.reject { |violation| known?(violation) }
      assert_empty(unexpected, "subprocess run of seed #{seed}: #{unexpected.join('; ')}")
      assert_includes(
        PayCompilerFuzz::Runner::ALLOWED_EXIT_CODES,
        outcome.exit_code,
        "seed #{seed} exited #{outcome.exit_code.inspect}",
      )
    end
  end

  def test_the_generator_is_byte_for_byte_reproducible
    base = PayCompilerFuzz.base_specs.first
    first = PayCompilerFuzz::Mutator.sample(base, seed: 4242)
    second = PayCompilerFuzz::Mutator.sample(base, seed: 4242)

    assert_equal(first.mutations, second.mutations)
    assert_equal(first.content.b, second.content.b, "the same seed must produce the same bytes")
    refute_equal(
      first.content.b,
      PayCompilerFuzz::Mutator.sample(base, seed: 4243).content.b,
      "different seeds should not collapse onto one input",
    )
  end

  # A mutation that silently stops applying stops finding bugs, and nothing else
  # would notice. Each one is exercised once against a base specification.
  def test_every_mutation_produces_an_input_the_compiler_accepts_as_a_file
    base = PayCompilerFuzz.base_specs.first
    baseline = File.read(base, mode: "rb")

    PayCompilerFuzz::Mutator::ALL.each do |mutation|
      sample = PayCompilerFuzz::Mutator.sample(base, seed: 11, mutations: [mutation], format: :yaml)

      assert_equal([mutation], sample.mutations)
      refute_empty(sample.content, "#{mutation} produced empty bytes")
      refute_equal(baseline, sample.content, "#{mutation} left the specification unchanged")
    end
  end

  def test_nested_server_object_is_diagnosed_without_masking_a_type_error
    base = PayCompilerFuzz.base_specs.find { |path| File.basename(path) == "steppepay.yaml" }
    sample = PayCompilerFuzz::Mutator.sample(base, seed: 280)
    document = JSON.parse(sample.content)

    assert_equal %i[drop_operation_id retype_to_array], sample.mutations
    assert_equal [[{ "url" => "https://gate.steppepay.example" }]], document.fetch("servers")
    refute document.dig("paths", "/transfers/{transfer_id}", "get").key?("operationId")

    outcome = PayCompilerFuzz::Runner.new(mode: :inline, check_determinism: false).call(sample)

    assert_equal 1, outcome.exit_code
    assert_nil outcome.error
    assert_empty outcome.violations
    # An unprovable server origin blocks the release, it does not withhold the
    # report that names it: the allowlist compiled into the service is empty,
    # so the service refuses every base URL it is given.
    assert_includes outcome.artifacts.keys, "SAFETY.md"
    assert_includes outcome.artifacts.fetch("fuzzprovider_service.rb").fetch(:body),
      "ALLOWED_PROVIDER_ORIGINS = []"
    assert_includes outcome.stdout, "WARNING [SPEC-SHAPE-001] server must be an object, found an array"
    assert_includes outcome.stdout, "ERROR [WIRE-SERVER-SCOPE-001]"
    refute_match(/CLI-001|no implicit conversion/, outcome.stdout + outcome.stderr)
  end

  def test_rejected_currency_enums_do_not_reenter_emission_after_lowering
    cases = {
      "steppepay.yaml" => [17, %i[weird_enum empty_container]],
      "certgate.yaml" => [117, %i[huge_enum fractional_minimum drop_operation_id]]
    }

    cases.each do |basename, (seed, mutations)|
      base = PayCompilerFuzz.base_specs.find { |path| File.basename(path) == basename }
      sample = PayCompilerFuzz::Mutator.sample(base, seed: seed)

      assert_equal mutations, sample.mutations
      outcome = PayCompilerFuzz::Runner.new(mode: :inline, check_determinism: false).call(sample)

      assert_equal 1, outcome.exit_code
      assert_nil outcome.error
      assert_empty outcome.violations
      assert_includes outcome.stdout, "[MONEY-CURRENCY-INVALID]"
      refute_match(/CLI-001|UnknownCurrency/, outcome.stdout + outcome.stderr)
      assert_includes outcome.artifacts.keys, "fuzzprovider_service.rb"
    end
  end

  def test_composed_mutations_remain_total_after_an_object_is_retyped
    base = PayCompilerFuzz.base_specs.first

    sample = PayCompilerFuzz::Mutator.sample(base, seed: 5915)

    assert_equal %i[retype_to_array deep_nesting plant_secret], sample.mutations
    refute_empty sample.content
    outcome = PayCompilerFuzz::Runner.new(mode: :inline, check_determinism: false).call(sample)
    assert_empty outcome.violations
  end

  def test_text_mutations_accept_a_truncation_inside_a_multibyte_character
    base = PayCompilerFuzz.base_specs.first

    sample = PayCompilerFuzz::Mutator.sample(base, seed: 4238)

    assert_equal %i[drop_random_key truncate_bytes tab_indentation], sample.mutations
    refute_empty sample.content
    refute sample.content.dup.force_encoding(Encoding::UTF_8).valid_encoding?
    outcome = PayCompilerFuzz::Runner.new(mode: :inline, check_determinism: false).call(sample)
    assert_empty outcome.violations
  end

  # Invariant 8, first half: a compilation that never produced a verified
  # program owes the operator nothing on disk, and a half-written tree left
  # behind after a fatal is the failure mode the invariant exists to catch.
  def test_fuzzer_flags_output_published_after_a_fatal_compilation
    outcome = publishing_runner(
      exit_code: 1,
      stdout: "Compilation failed.\n",
      files: {
        "partial.rb" => "class Partial; end\n",
        "diagnostics.json" => JSON.generate([{ "code" => "SPEC-LOAD-001", "severity" => "fatal", "message" => "x" }]),
      },
    ).call(sample_for_invariant_test)

    finding = outcome.violations.find { |violation| violation.number == 8 }
    refute_nil finding
    assert_equal :failed_compilation_published_output, finding.invariant
    assert_includes finding.detail, "SPEC-LOAD-001"
  end

  # Invariant 8, second half: publishing the integration is not the same as
  # clearing it. An open decision that nobody answered is not an error, so it
  # is exactly the blocker a "silent success" would slip past.
  def test_fuzzer_flags_a_release_cleared_while_a_decision_is_still_open
    outcome = publishing_runner(
      exit_code: 0,
      stdout: "",
      files: {
        "SAFETY.md" => "# Audit\n\n- Result: SAFE\n",
        "diagnostics.json" => JSON.generate(
          [{ "code" => "STATUS-UNMAPPED-001", "severity" => "warning", "message" => "no safe mapping" }]
        ),
      },
    ).call(sample_for_invariant_test)

    finding = outcome.violations.find { |violation| violation.number == 8 }
    refute_nil finding
    assert_equal :blocked_release_published_as_success, finding.invariant
    assert_includes finding.detail, "STATUS-UNMAPPED-001"
  end

  # And the shape the compiler is supposed to produce: everything written, the
  # blocker named in the artifacts, exit 1. No violation.
  def test_fuzzer_accepts_a_published_integration_that_is_not_cleared_for_release
    outcome = publishing_runner(
      exit_code: 1,
      stdout: "Not cleared for production. Artifacts were written; resolve these first:\n",
      files: {
        "SAFETY.md" => "# Audit\n\n- Result: REVIEW\n",
        "diagnostics.json" => JSON.generate(
          [{ "code" => "FIELD-REQUIRED-UNMAPPED-001", "severity" => "error", "message" => "unmapped" }]
        ),
      },
    ).call(sample_for_invariant_test)

    assert_empty outcome.violations.select { |violation| violation.number == 8 }
  end

  # The mirror image of a fatal publishing its half-written tree: the CLI says
  # the artifacts are there for the operator to read, and there is nothing.
  def test_fuzzer_flags_a_blocked_release_that_announced_artifacts_and_wrote_none
    outcome = publishing_runner(
      exit_code: 1,
      stdout: "Not cleared for production. Artifacts were written; resolve these first:\n",
      files: {},
    ).call(sample_for_invariant_test)

    finding = outcome.violations.find { |violation| violation.number == 8 }
    refute_nil finding
    assert_equal :blocked_release_withheld_output, finding.invariant
  end

  # The fuzzer's own list of release-blocking decisions has to be the
  # compiler's list; a code added on one side and not the other would make the
  # oracle quietly stop looking.
  def test_the_fuzzer_knows_every_decision_that_blocks_a_release
    PayCompilerFuzz.cli # loads the compiler into this process

    assert_equal(
      PayCompiler::UNRESOLVED_DECISION_CODES.sort,
      PayCompilerFuzz::Runner::UNRESOLVED_DECISION_CODES.sort,
    )
  end

  def test_fuzzer_flags_an_unsafe_successful_release
    runner_class = Class.new(PayCompilerFuzz::Runner) do
      private

      def run_inline(_spec_path, output_dir)
        FileUtils.mkdir_p(output_dir)
        File.write(File.join(output_dir, "SAFETY.md"), "# Audit\n\n- Result: UNSAFE — 1 fail\n")
        { exit_code: 0, stdout: "", stderr: "", error: nil }
      end
    end
    outcome = runner_class.new(check_determinism: false).call(sample_for_invariant_test)

    finding = outcome.violations.find { |violation| violation.number == 9 }
    refute_nil finding
    assert_equal :unsafe_build_published, finding.invariant
  end

  private

  def runner
    @runner ||= PayCompilerFuzz::Runner.new(mode: :inline)
  end

  def sample_for_invariant_test
    base = PayCompilerFuzz.base_specs.first
    PayCompilerFuzz::Mutator.sample(base, seed: 0, mutations: [:drop_required_key])
  end

  # A runner whose compile step is replaced by a canned publication, so one
  # invariant can be exercised without hunting for an input that triggers it.
  def publishing_runner(exit_code:, stdout:, files:)
    runner_class = Class.new(PayCompilerFuzz::Runner) do
      define_method(:canned) { [exit_code, stdout, files] }

      private

      def run_inline(_spec_path, output_dir)
        code, out, contents = canned
        contents.each do |name, body|
          path = File.join(output_dir, name)
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, body)
        end
        { exit_code: code, stdout: out, stderr: "", error: nil }
      end
    end
    runner_class.new(check_determinism: false)
  end
end
