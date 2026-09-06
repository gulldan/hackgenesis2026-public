# frozen_string_literal: true

require "minitest/autorun"
require "yaml"

require_relative "runner"

# Shared plumbing for the two fuzz suites.
#
# The fuzzer is a regression harness, not a lottery: `rake test` walks a small
# fixed slice of seeds, and every counterexample that has already been found is
# recorded in corpus/cases.yml with the invariant it breaks. A violation whose
# signature is on that list is reported but does not fail the build — it is a
# filed bug. A violation with a new signature fails, because that is a new bug.
module FuzzTestSupport
  CORPUS = File.join(PayCompilerFuzz::ROOT, "test", "fuzz", "corpus")
  MANIFEST = File.join(CORPUS, "cases.yml")

  class << self
    def cases
      @cases ||= begin
        loaded = File.file?(MANIFEST) ? YAML.safe_load_file(MANIFEST) : nil
        Array(loaded && loaded["cases"])
      end
    end

    # Signatures of invariant failures that are already filed as bugs. `aliases`
    # carries the other names the same defect answers to: a SystemStackError is
    # an unhandled exception inline and a backtrace on stderr in a subprocess.
    def known_signatures
      @known_signatures ||= cases.select { |entry| entry["status"] == "open" }
        .flat_map { |entry| [entry["signature"], *Array(entry["aliases"])] }
        .compact.uniq
    end
  end

  def known?(violation)
    FuzzTestSupport.known_signatures.include?("#{violation.number}-#{violation.invariant}")
  end

  def describe_violation(sample, violation)
    headline = violation.detail.to_s.lines.first.to_s.strip
    "I#{violation.number} #{violation.invariant}: #{headline}\n    " \
      "repro: ruby script/fuzz.rb --base #{sample.base} --seed #{sample.seed} " \
      "--iterations 1 --mutations #{sample.mutations.join(',')}"
  end
end
