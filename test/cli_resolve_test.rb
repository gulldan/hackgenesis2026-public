# frozen_string_literal: true

require "stringio"
require "tmpdir"
require "minitest/autorun"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "pay_compiler"
require "pay_compiler/cli"

class CliResolveTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  PROFILE = File.join(ROOT, "profiles/space_payments.v1.yml")
  SPEC = File.join(ROOT, "docs/provider_api.yaml")

  def test_default_missing_lock_is_optional_but_explicit_missing_lock_fails_closed
    Dir.mktmpdir("paycompiler-cli-lock-") do |directory|
      Dir.chdir(directory) do
        default_output = StringIO.new
        default_status = PayCompiler::CLI.start(
          ["analyze", "--spec", SPEC, "--provider", "novapay", "--profile", PROFILE],
          out: default_output,
          err: StringIO.new
        )
        explicit_output = StringIO.new
        explicit_status = PayCompiler::CLI.start(
          [
            "analyze", "--spec", SPEC, "--provider", "novapay", "--profile", PROFILE,
            "--lock", File.join(directory, "missing.lock.yml")
          ],
          out: explicit_output,
          err: StringIO.new
        )

        assert_equal 0, default_status
        refute_includes default_output.string, "decisions lock does not exist"
        assert_equal 1, explicit_status
        assert_includes explicit_output.string, "decisions lock does not exist"
      end
    end
  end

  def test_internal_argument_error_is_not_reclassified_as_cli_input
    cli_class = Class.new(PayCompiler::CLI) do
      private

      def analyze(*)
        raise ArgumentError, "analysis invariant failed"
      end
    end
    error_output = StringIO.new
    cli = cli_class.new(out: StringIO.new, err: error_output)

    status = cli.start(["analyze", "--spec", SPEC, "--provider", "novapay", "--profile", PROFILE])

    assert_equal 1, status
    assert_match(/fatal \[CLI-001\]: internal compiler error ArgumentError \(reference [0-9a-f]{16}\)/, error_output.string)
    refute_includes error_output.string, "analysis invariant failed"
    refute_includes error_output.string, "Run `paycompiler --help`"
  end

  def test_debug_mode_preserves_the_internal_exception_and_backtrace
    cli_class = Class.new(PayCompiler::CLI) do
      private

      def analyze(*)
        raise ArgumentError, "analysis invariant failed"
      end
    end
    error_output = StringIO.new
    cli = cli_class.new(out: StringIO.new, err: error_output)

    previous = ENV[PayCompiler::CLI::INTERNAL_ERROR_DEBUG_ENV]
    ENV[PayCompiler::CLI::INTERNAL_ERROR_DEBUG_ENV] = "1"
    status = cli.start(["analyze", "--spec", SPEC, "--provider", "novapay", "--profile", PROFILE])

    assert_equal 1, status
    assert_includes error_output.string, "analysis invariant failed"
    assert_includes error_output.string, __FILE__
  ensure
    if previous.nil?
      ENV.delete(PayCompiler::CLI::INTERNAL_ERROR_DEBUG_ENV)
    else
      ENV[PayCompiler::CLI::INTERNAL_ERROR_DEBUG_ENV] = previous
    end
  end

  def test_check_fails_and_writes_nothing_when_the_conservative_answer_is_unresolved
    Dir.mktmpdir("paycompiler-resolve-") do |directory|
      lock_path = File.join(directory, "decisions.lock.yml")
      output = StringIO.new
      status = PayCompiler::CLI.start(
        [
          "resolve",
          "--spec", File.join(ROOT, "docs/specs/broken/no-money-evidence.yaml"),
          "--provider", "vague",
          "--lock", lock_path,
          "--non-interactive",
          "--check"
        ],
        out: output,
        err: StringIO.new
      )

      assert_equal 1, status
      refute_path_exists lock_path
      assert_includes output.string, "money.unit.amount = unresolved"
      refute_includes output.string, "Wrote"
    end
  end
end
