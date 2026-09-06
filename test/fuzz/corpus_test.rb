# frozen_string_literal: true

require_relative "test_helper"

# Replays every counterexample recorded in test/fuzz/corpus.
#
# Each case is pinned to the invariants it is known to break. The assertion is
# a subset check, not an equality check, so:
#
#   * a case that still breaks its recorded invariant stays green and is printed
#   * a case that breaks a *different* invariant fails, because that is a
#     regression the corpus was put there to catch
#   * a case that stops breaking anything stays green, so fixing a bug never
#     turns the suite red — flip its `status` to `fixed` and the fix is locked in
#
# corpus/README.md carries the prose: what each input is and what it breaks.
class FuzzCorpusTest < Minitest::Test
  include FuzzTestSupport

  def test_the_corpus_is_described
    FuzzTestSupport.cases.each do |entry|
      path = File.join(FuzzTestSupport::CORPUS, entry.fetch("file"))

      assert_path_exists(path, "corpus case #{entry['file']} is listed in cases.yml but missing on disk")
      assert_includes(%w[open fixed], entry["status"], "#{entry['file']}: status must be open or fixed")
      refute_empty(entry["detail"].to_s, "#{entry['file']}: needs a one line description")
    end

    readme = File.join(FuzzTestSupport::CORPUS, "README.md")

    assert_path_exists(readme)
    text = File.read(readme)
    FuzzTestSupport.cases.each do |entry|
      assert_includes(text, entry.fetch("file"), "corpus/README.md does not describe #{entry['file']}")
    end
  end

  def test_recorded_counterexamples_break_nothing_new
    still_open = []

    FuzzTestSupport.cases.each do |entry|
      sample = sample_for(entry)
      outcome = runner.call(sample)
      allowed = Array(entry["invariant"])
      surprises = outcome.violations.reject { |violation| allowed.include?(violation.number) }

      assert_empty(
        surprises,
        "#{entry['file']} now breaks an invariant it was not filed for: #{surprises.join('; ')}",
      )
      # A case filed for invariant 2 has no exit status at all in inline mode:
      # the exception escapes CLI.start instead of being turned into one.
      assert(
        outcome.exit_code.nil? || PayCompilerFuzz::Runner::ALLOWED_EXIT_CODES.include?(outcome.exit_code),
        "#{entry['file']} exited #{outcome.exit_code.inspect}, outside {0, 1, 2}",
      )

      reproduced = outcome.violations.map(&:number).uniq
      still_open << "#{entry['file']}: I#{reproduced.join(',I')} — #{entry['detail']}" unless reproduced.empty?
      next unless entry["status"] == "fixed"

      assert_empty(
        outcome.violations,
        "#{entry['file']} is marked fixed but still violates #{outcome.violations.join('; ')}",
      )
    end

    return if still_open.empty?

    warn("\nfuzz corpus: #{still_open.length} open counterexample(s):")
    still_open.each { |line| warn("  #{line}") }
  end

  private

  def sample_for(entry)
    path = File.join(FuzzTestSupport::CORPUS, entry.fetch("file"))
    PayCompilerFuzz::Sample.new(
      id: File.basename(entry.fetch("file"), ".*"),
      seed: entry["seed"],
      base: entry["base"].to_s,
      format: File.extname(path) == ".json" ? :json : :yaml,
      mutations: Array(entry["mutations"]).map(&:to_sym),
      content: File.binread(path),
    )
  end

  def runner
    @runner ||= PayCompilerFuzz::Runner.new(mode: :inline)
  end
end
