# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"
require_relative "conformance_loop"

# Unit tests for the ratchet itself. The end-to-end test can only exercise the
# verdicts the compiler happens to produce today, so the classification rules
# are pinned here against hand-built outcomes.
class ConformanceRatchetTest < Minitest::Test
  RECORDED = ConformanceLoop::Expectation.new(
    provider: "example",
    spec: "docs/example.yaml",
    group: "synthetic",
    checks: 10,
    failures: 0,
    placeholder: 1,
    reason: nil,
    rejections: [],
  )
  NOT_APPLICABLE = ConformanceLoop::Expectation.new(
    provider: "capture_only",
    spec: "docs/specs/real/adyen_payout_v68.yaml",
    group: "real",
    checks: nil,
    failures: nil,
    placeholder: nil,
    reason: "the specification has no operation that creates a payment",
    rejections: [],
  )
  REJECTED = ConformanceLoop::Expectation.new(
    provider: "ambiguous",
    spec: "docs/ambiguous.yaml",
    group: "synthetic",
    checks: nil,
    failures: nil,
    placeholder: nil,
    reason: "money semantics are not declared",
    rejections: ["MONEY-UNIT-UNRESOLVED"],
  )
  TEST_SPLIT = ConformanceLoop::Expectation.new(
    provider: "yookassa",
    spec: "docs/specs/real/yookassa.yaml",
    group: "real",
    checks: nil,
    failures: nil,
    placeholder: nil,
    reason: "test split example",
    rejections: ["EXPECTED-REJECTION"],
  )

  def test_conformance_measures_the_train_split_by_default
    selected = ConformanceLoop.selected_expectations(
      expectations: [RECORDED, NOT_APPLICABLE, TEST_SPLIT],
      groups: ConformanceLoop::GROUPS,
      environment: {}
    )

    assert_equal [RECORDED, NOT_APPLICABLE], selected
  end

  def test_conformance_requires_an_explicit_split_to_measure_test_specifications
    only = ConformanceLoop.selected_expectations(
      expectations: [RECORDED, TEST_SPLIT],
      groups: ConformanceLoop::GROUPS,
      environment: { "PAYCOMPILER_SPLIT" => "test" }
    )
    included = ConformanceLoop.selected_expectations(
      expectations: [RECORDED, TEST_SPLIT],
      groups: ConformanceLoop::GROUPS,
      environment: { "PAYCOMPILER_SPLIT" => "all" }
    )

    assert_equal [TEST_SPLIT], only
    assert_equal [RECORDED, TEST_SPLIT], included
  end

  def test_conformance_rejects_an_unknown_split
    error = assert_raises(ArgumentError) do
      ConformanceLoop.selected_expectations(
        expectations: [RECORDED], groups: ConformanceLoop::GROUPS,
        environment: { "PAYCOMPILER_SPLIT" => "maybe" }
      )
    end

    assert_includes error.message, "PAYCOMPILER_SPLIT must be one of"
  end

  def test_matching_numbers_pass
    assert_predicate(verdict(RECORDED, checks: 10, failures: 0, placeholder: 1), :ok?)
  end

  def test_any_runtime_failure_is_a_regression_and_cannot_be_recorded_as_progress
    outcome = verdict(RECORDED, checks: 10, failures: 1, placeholder: 1)

    assert_equal(:regression, outcome.status)
    assert_includes(outcome.message, "10 checks, 1 failures")
    assert_includes(outcome.message, "cannot be recorded as a baseline")
  end

  def test_only_exactly_zero_failures_can_pass_the_categorical_gate
    assert_equal(:regression, verdict(RECORDED, checks: 10, failures: -1, placeholder: 1).status)
  end

  def test_fewer_checks_is_a_regression
    assert_equal(:scenarios_lost, verdict(RECORDED, checks: 9, failures: 0, placeholder: 1).status)
  end

  def test_more_checks_asks_for_the_expectation_to_be_updated
    assert_equal(:scenarios_gained, verdict(RECORDED, checks: 11, failures: 0, placeholder: 1).status)
  end

  def test_a_regression_outranks_new_scenarios
    assert_equal(:regression, verdict(RECORDED, checks: 11, failures: 1, placeholder: 1).status)
  end

  def test_placeholder_drift_alone_is_reported
    assert_equal(:placeholder_drift, verdict(RECORDED, checks: 10, failures: 0, placeholder: 0).status)
  end

  # Losing every substantive scenario is the collapse the ratchet exists to
  # catch. It is a judgement call rather than an ordinary count regression, so
  # it gets its own verdict and spells out both readings.
  def test_losing_every_substantive_scenario_is_neither_pass_nor_plain_regression
    outcome = verdict(RECORDED, checks: 0, failures: 0, placeholder: 0)

    assert_equal(:scenarios_collapsed, outcome.status)
    assert_includes(outcome.message, "lifecycle: not_applicable")
    assert_includes(outcome.message, "иначе сценарии потеряны и это регрессия")
  end

  # The collapse is measured, not inferred: a run whose only remaining checks
  # are placeholders asserts nothing either, however healthy the count looks.
  def test_a_run_left_with_only_placeholders_has_collapsed_too
    assert_equal(:scenarios_collapsed, verdict(RECORDED, checks: 3, failures: 0, placeholder: 3).status)
  end

  # The paypal case. The mock seeds a resource when nothing creates one, so an
  # unresolved create role no longer means there is nothing to drive; the
  # diagnostic explains a result and must never decide one.
  def test_an_unresolved_create_role_does_not_by_itself_fail_a_numeric_expectation
    assert_predicate(verdict(RECORDED, checks: 10, failures: 0, placeholder: 1, create_unresolved: true), :ok?)
  end

  def test_an_unresolved_create_role_does_not_excuse_a_regression
    assert_equal(
      :regression,
      verdict(RECORDED, checks: 10, failures: 1, placeholder: 1, create_unresolved: true).status,
    )
  end

  def test_a_specification_recorded_as_not_applicable_passes_while_nothing_substantive_runs
    assert_predicate(verdict(NOT_APPLICABLE, checks: 0, failures: 0, placeholder: 0), :ok?)
    assert_predicate(verdict(NOT_APPLICABLE, checks: 2, failures: 0, placeholder: 2), :ok?)
  end

  # It passes on the measurement alone — the diagnostic is not required for it,
  # and its absence is not evidence against it.
  def test_not_applicable_does_not_depend_on_the_diagnostic
    assert_predicate(verdict(NOT_APPLICABLE, checks: 0, failures: 0, placeholder: 0, create_unresolved: true), :ok?)
  end

  def test_scenarios_appearing_under_not_applicable_fails
    outcome = verdict(NOT_APPLICABLE, checks: 6, failures: 1, placeholder: 0)

    assert_equal(:regression, outcome.status)
    assert_includes(outcome.message, "6 checks, 1 failures")
  end

  def test_expectations_loader_rejects_a_nonzero_failure_baseline
    Dir.mktmpdir("paycompiler-conformance-expectations-") do |directory|
      path = File.join(directory, "expectations.yml")
      File.write(path, <<~YAML)
        ---
        specifications:
          - provider: unsafe
            spec: docs/example.yaml
            group: synthetic
            checks: 10
            failures: 1
      YAML

      error = assert_raises(ArgumentError) { ConformanceLoop.expectations(path) }

      assert_includes(error.message, "`failures` must be 0")
      assert_includes(error.message, "cannot be recorded as a passing baseline")
    end
  end

  def test_non_numeric_lifecycles_cannot_hide_a_failure_baseline
    %w[not_applicable rejected].each do |lifecycle|
      Dir.mktmpdir("paycompiler-conformance-expectations-") do |directory|
        path = File.join(directory, "expectations.yml")
        diagnostics = lifecycle == "rejected" ? "\n    diagnostics: [EXPECTED-REJECTION]" : ""
        File.write(path, <<~YAML)
          ---
          specifications:
            - provider: unsafe
              spec: docs/example.yaml
              group: synthetic
              lifecycle: #{lifecycle}
              reason: deliberately inapplicable#{diagnostics}
              failures: 1
        YAML

        error = assert_raises(ArgumentError) { ConformanceLoop.expectations(path) }

        assert_includes(error.message, "cannot carry checks/failures/placeholder")
      end
    end
  end

  def test_a_failed_run_reports_the_error
    outcome = ConformanceLoop.verdict(
      ConformanceLoop::Outcome.new(
        expectation: RECORDED,
        checks: 0,
        failures: 0,
        placeholder: 0,
        create_unresolved: false,
        rejections: [],
        error: "conformance/run.rb timed out after 90s and was killed",
        seconds: 90.0,
        output: "",
      ),
    )

    assert_equal(:error, outcome.status)
    assert_includes(outcome.message, "timed out")
  end

  def test_an_expected_compile_rejection_passes_only_for_the_recorded_codes
    matching = verdict(REJECTED, checks: 0, failures: 0, placeholder: 0,
      rejections: ["MONEY-UNIT-UNRESOLVED"])
    drifted = verdict(REJECTED, checks: 0, failures: 0, placeholder: 0,
      rejections: ["COMPILE-SAFETY-001"])
    released = verdict(REJECTED, checks: 0, failures: 0, placeholder: 0)

    assert_predicate matching, :ok?
    assert_equal :rejection_drift, drifted.status
    assert_equal :unexpected_release, released.status
  end

  def test_only_a_normal_compile_exit_one_can_be_an_expected_rejection
    normal = process_status(exited: true, exitstatus: 1)
    signaled = process_status(exited: false, exitstatus: nil, signaled: true)

    assert(ConformanceLoop::ProcessResult.new(output: "ERROR [EXPECTED]", status: normal, timed_out: false).expected_rejection_exit?)
    refute(ConformanceLoop::ProcessResult.new(output: "ERROR [EXPECTED]", status: normal, timed_out: true).expected_rejection_exit?)
    refute(ConformanceLoop::ProcessResult.new(output: "ERROR [EXPECTED]", status: signaled, timed_out: false).expected_rejection_exit?)
  end

  # The diagnostic that means "no lifecycle" is exactly one code for exactly
  # one role. ROLE-AMBIGUOUS-001 is its neighbour and means the opposite: the
  # role was assigned, the candidates merely tied.
  def test_only_an_unresolved_create_role_marks_a_lifecycle_inapplicable
    cases = {
      [{ "code" => "ROLE-UNRESOLVED-001", "details" => { "role" => "create" } }] => true,
      [{ "code" => "ROLE-AMBIGUOUS-001", "details" => { "role" => "create" } }] => false,
      [{ "code" => "ROLE-UNRESOLVED-001", "details" => { "role" => "status" } }] => false,
      [{ "code" => "ROLE-ASSIGNED-001", "details" => { "role" => "create" } }] => false,
      [] => false,
    }

    Dir.mktmpdir("paycompiler-ratchet-") do |directory|
      path = File.join(directory, "diagnostics.json")
      cases.each do |diagnostics, expected|
        File.write(path, JSON.generate(diagnostics))

        assert_equal(expected, ConformanceLoop.create_unresolved?(path), diagnostics.inspect)
      end
    end
  end

  def test_missing_or_unreadable_diagnostics_do_not_claim_a_lifecycle_is_inapplicable
    Dir.mktmpdir("paycompiler-ratchet-") do |directory|
      unreadable = File.join(directory, "diagnostics.json")
      File.write(unreadable, "{not json")

      refute(ConformanceLoop.create_unresolved?(unreadable))
      refute(ConformanceLoop.create_unresolved?(File.join(directory, "absent.json")))
    end
  end

  private

  def process_status(exited:, exitstatus:, signaled: false)
    Struct.new(:exited?, :exitstatus, :signaled?, :success?, :termsig, keyword_init: true).new(
      exited?: exited,
      exitstatus: exitstatus,
      signaled?: signaled,
      success?: false,
      termsig: signaled ? 9 : nil
    )
  end

  def verdict(expectation, checks:, failures:, placeholder:, create_unresolved: false, rejections: [])
    ConformanceLoop.verdict(
      ConformanceLoop::Outcome.new(
        expectation: expectation,
        checks: checks,
        failures: failures,
        placeholder: placeholder,
        create_unresolved: create_unresolved,
        rejections: rejections,
        error: nil,
        seconds: 0.1,
        output: "",
      ),
    )
  end
end
