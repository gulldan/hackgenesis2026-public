# frozen_string_literal: true

require "minitest/autorun"
require_relative "conformance_loop"

# The generated self-consistency loop as a regression test: every specification
# listed in expectations.yml is compiled into a temporary directory and its
# `conformance/run.rb` is executed as a subprocess. The service and mock share a
# compilation context, so this deliberately does not claim provider certification.
#
# The recorded "N checks, M failures" per specification, the ratchet rules and
# the PAYCOMPILER_CONFORMANCE switch are documented in expectations.yml.
#
# Nothing here reads the repository's `output/` directory and no port is
# pinned, so the cases are independent of each other and of the checkout state.
class ConformanceEndToEndTest < Minitest::Test
  EXPECTATIONS = ConformanceLoop.expectations
  SKIP_REASON = "not selected; use PAYCOMPILER_CONFORMANCE and PAYCOMPILER_SPLIT explicitly"

  def test_every_expectation_points_at_a_specification_that_exists
    missing = EXPECTATIONS.reject { |expectation| File.file?(expectation.spec_path) }

    assert_empty(missing.map(&:spec), "expectations.yml lists specifications that are not in the repository")
  end

  def test_expectations_name_each_provider_once
    duplicates = EXPECTATIONS.map(&:provider).tally.select { |_provider, count| count > 1 }.keys

    assert_empty(duplicates, "expectations.yml lists the same provider twice")
  end

  def test_recorded_placeholders_fit_inside_the_recorded_checks
    impossible = EXPECTATIONS.reject { |expectation| expectation.not_applicable? || expectation.rejected? }
      .select { |expectation| expectation.placeholder > expectation.checks }

    assert_empty(impossible.map(&:provider), "expectations.yml records more placeholders than checks")
  end

  EXPECTATIONS.each do |expectation|
    define_method("test_#{expectation.group}_#{expectation.provider}_conformance") do
      selected = ConformanceLoop.selected_expectations(
        expectations: [expectation], groups: ConformanceLoop.selected_groups
      )
      skip(SKIP_REASON) if selected.empty?

      verdict = ConformanceLoop.verdict(ConformanceLoop.run(expectation))

      assert(verdict.ok?, verdict.message)
    end
  end
end
