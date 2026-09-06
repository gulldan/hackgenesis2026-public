# frozen_string_literal: true

require_relative "test_helper"

class DriftComparatorTest < Minitest::Test
  def test_the_novapay_upgrade_reports_exactly_its_five_semantic_changes
    changes = DriftFixtures.novapay_upgrade

    assert_equal 5, changes.length, changes.join("\n")
    assert_equal 3, changes.count(&:breaking?)
    assert_equal 1, changes.count(&:risky?)
    assert_equal 1, changes.count(&:compatible?)
  end

  # `on_hold` is in the shared status dictionary, so the upgrade adds a status
  # the platform already understands. That is the compatible half of the
  # detector; the breaking half is below.
  def test_a_new_provider_status_the_dictionary_already_reads_is_compatible
    change = DriftFixtures.change(DriftFixtures.novapay_upgrade, :provider_status_added, "on_hold")

    assert_equal :compatible, change.severity
    assert_equal "DRIFT-STATUS-001", change.code
    assert_equal "(absent)", change.before
    assert_equal "on_hold -> in_progress", change.after
    assert_equal "#/components/schemas/PayoutResponse/properties/status/enum", change.pointer
    assert_includes change.remediation, "already maps onto in_progress"
  end

  # A status that reaches the comparator still unresolved - the operator
  # answered `unresolved`, or no assumption covered it - is a breaking upgrade:
  # the compiled map_status stops instead of guessing.
  def test_a_new_provider_status_without_a_platform_meaning_is_breaking
    baseline = DriftFixtures.compilation("novapay")
    candidate = baseline.with(
      mappings: baseline.mappings.merge(statuses: baseline.mappings[:statuses].merge("quarantined" => "unresolved"))
    )
    change = DriftFixtures.change(
      PayCompiler::Drift::Comparator.call(baseline: baseline, candidate: candidate),
      :provider_status_added, "quarantined"
    )

    assert_equal :breaking, change.severity
    assert_equal "DRIFT-STATUS-001", change.code
    assert_equal "(absent)", change.before
    assert_equal "quarantined -> unresolved", change.after
    assert_includes change.remediation, "no Space Payments meaning"
  end

  def test_a_field_that_became_required_is_breaking_and_reported_once
    changes = DriftFixtures.novapay_upgrade.select { |item| item.kind == :field_required_added }

    assert_equal 1, changes.length, changes.join("\n")
    change = changes.first
    assert_equal :breaking, change.severity
    assert_equal "Recipient.bank_name", change.subject
    assert_equal "optional", change.before
    assert_equal "required", change.after
    assert_equal "#/components/schemas/Recipient/required", change.pointer
  end

  def test_a_new_mandatory_header_is_breaking
    change = DriftFixtures.change(DriftFixtures.novapay_upgrade, :parameter_added_required)

    assert_equal :breaking, change.severity
    assert_equal "createPayout header X-NovaPay-Account", change.subject
    assert_equal "required", change.after
    assert_equal "#/paths/~1payouts/post/parameters/1", change.pointer
    assert_includes change.remediation, "never sent"
  end

  def test_an_idempotency_key_becoming_mandatory_is_risky_but_an_improvement
    change = DriftFixtures.change(DriftFixtures.novapay_upgrade, :parameter_required_added)

    assert_equal :risky, change.severity
    assert_equal "createPayout header Idempotency-Key", change.subject
    assert_equal "optional", change.before
    assert_equal "required", change.after
    assert_includes change.remediation, "hardening change, not a regression"
    assert_includes change.remediation, "no code change is required"
    assert_includes change.remediation, "PAY-IDEMP-001"
  end

  # The point of the whole exercise: a threshold is a business limit, and a
  # business limit is expressed in the platform's currency, not in the
  # provider's minor units.
  def test_a_raised_threshold_is_compared_in_platform_units
    change = DriftFixtures.change(DriftFixtures.novapay_upgrade, :money_threshold_changed)

    assert_equal :breaking, change.severity
    assert_equal "minimum operation amount", change.subject
    assert_equal "1000 RUB", change.before
    assert_equal "2500 RUB", change.after
    refute_equal "100000", change.before
    assert_includes change.remediation, "100000"
    assert_includes change.remediation, "250000"
    assert_includes change.remediation, "minor units"
  end

  def test_ordering_is_breaking_then_risky_then_compatible_and_stable_by_pointer
    changes = DriftFixtures.change_order_fixture
    ranks = changes.map { |item| PayCompiler::Drift::SEVERITY_ORDER.fetch(item.severity) }

    assert_equal ranks.sort, ranks
    changes.each_cons(2) do |left, right|
      next unless left.severity == right.severity

      assert left.pointer.to_s <= right.pointer.to_s, "#{left.pointer} should sort before #{right.pointer}"
    end
  end

  def test_comparison_is_deterministic
    first = PayCompiler::Drift::Comparator.call(
      baseline: DriftFixtures.compilation("novapay"),
      candidate: DriftFixtures.compilation("novapay_v11", provider_name: "novapay")
    )
    second = PayCompiler::Drift::Comparator.call(
      baseline: DriftFixtures.compilation("novapay"),
      candidate: DriftFixtures.compilation("novapay_v11", provider_name: "novapay")
    )

    assert_equal first.map(&:to_h), second.map(&:to_h)
  end

  def test_a_version_compared_with_itself_has_no_drift
    DriftFixtures::SPECS.each_key do |key|
      compilation = DriftFixtures.compilation(key)

      assert_empty PayCompiler::Drift::Comparator.call(baseline: compilation, candidate: compilation), key
    end
  end

  def test_removed_operations_money_units_and_auth_are_detected
    changes = PayCompiler::Drift::Comparator.call(
      baseline: DriftFixtures.compilation("novapay"),
      candidate: DriftFixtures.compilation("steppepay")
    )

    removed = DriftFixtures.change(changes, :operation_removed, "createPayout")
    assert_equal :breaking, removed.severity
    assert_equal "POST /payouts", removed.before
    assert_equal "DRIFT-SURFACE-001", removed.code

    money = DriftFixtures.change(changes, :money_unit_changed)
    assert_equal :breaking, money.severity
    assert_equal "RUB minor integer, x100", money.before
    assert_equal "MULTI major integer, x1", money.after

    auth = DriftFixtures.change(changes, :auth_scheme_changed)
    assert_equal :breaking, auth.severity
    assert_includes auth.after, "X-Merchant-Id"

    callback = DriftFixtures.change(changes, :callback_support_changed)
    assert_equal :breaking, callback.severity
    assert_equal "(absent)", callback.after
  end

  def test_a_changed_signature_scheme_is_breaking
    changes = PayCompiler::Drift::Comparator.call(
      baseline: DriftFixtures.compilation("novapay"),
      candidate: DriftFixtures.compilation("fintrail")
    )
    change = DriftFixtures.change(changes, :callback_signature_changed)

    assert_equal :breaking, change.severity
    assert_equal "X-NovaPay-Signature / hmac-sha256", change.before
    assert_equal "Fintrail-Signature / jws-rs256", change.after
    assert_equal "DRIFT-SIGN-001", change.code
  end

  def test_every_pair_of_bundled_specifications_compares_without_raising
    DriftFixtures::SPECS.keys.combination(2).each do |left, right|
      changes = PayCompiler::Drift::Comparator.call(
        baseline: DriftFixtures.compilation(left),
        candidate: DriftFixtures.compilation(right)
      )

      changes.each do |change|
        assert_includes PayCompiler::Drift::SEVERITIES, change.severity, "#{left}->#{right}"
        refute_empty change.subject, "#{left}->#{right}"
        assert_match(/\ADRIFT-/, change.code, "#{left}->#{right}")
      end
    end
  end

  def test_comparator_requires_both_sides
    compilation = DriftFixtures.compilation("novapay")

    assert_raises(ArgumentError) { PayCompiler::Drift::Comparator.call(baseline: nil, candidate: compilation) }
    assert_raises(ArgumentError) { PayCompiler::Drift::Comparator.call(baseline: compilation, candidate: nil) }
  end

  def test_change_rejects_an_unknown_severity
    assert_raises(ArgumentError) do
      PayCompiler::Drift::Change.new(kind: :operation_added, severity: :annoying, subject: "x")
    end
  end
end
