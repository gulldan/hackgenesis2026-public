# frozen_string_literal: true

require_relative "test_helper"

class SafetyAuditorTest < Minitest::Test
  RULE_CODES = %w[
    PAY-ERRMAP-001 PAY-EVENT-001 PAY-FINAL-001 PAY-IDEMP-001
    PAY-MONEY-001 PAY-REPLAY-001 PAY-RETRY-001 PAY-SIGN-001
  ].freeze

  def test_every_bundled_provider_is_audited_without_raising
    SafetyFixtures::SPECS.each_key do |provider|
      report = SafetyFixtures.report(provider)

      assert_equal RULE_CODES, report.findings.map(&:code).sort, provider
      assert_includes PayCompiler::Safety::REPORT_STATUSES, report.status, provider
      report.findings.each do |finding|
        refute_includes finding.message, "could not be evaluated", "#{provider} #{finding.code}"
        refute_empty finding.message, "#{provider} #{finding.code}"
        refute_empty finding.evidence, "#{provider} #{finding.code}"
      end
    end
  end

  def test_findings_are_ordered_worst_first_then_by_code
    report = SafetyFixtures.report("novapay")
    ranks = report.findings.map { |finding| PayCompiler::Safety::FINDING_ORDER.fetch(finding.status) }

    assert_equal ranks.sort, ranks
    report.findings.each_cons(2) do |left, right|
      next unless left.status == right.status

      assert left.code <= right.code, "#{left.code} should sort before #{right.code}"
    end
  end

  def test_the_same_compilation_produces_an_identical_report
    first = PayCompiler::Safety::Auditor.new.call(SafetyFixtures.compilation("novapay"))
    second = PayCompiler::Safety::Auditor.new.call(SafetyFixtures.compilation("novapay"))

    assert_equal first.to_h, second.to_h
    assert_equal first.findings.map(&:to_s), second.findings.map(&:to_s)
  end

  def test_report_status_is_derived_from_the_worst_finding
    assert_equal :ok, build_report(%i[pass pass]).status
    assert_equal :manual_review_required, build_report(%i[pass warn]).status
    assert_equal :unsafe, build_report(%i[warn fail]).status
    assert_equal "UNSAFE", build_report(%i[fail]).label
    assert_equal({ fail: 1, warn: 1, pass: 1, not_applicable: 0 }, build_report(%i[fail warn pass]).counts)
  end

  # A rule the build never reaches is not a rule the build satisfies: it is
  # counted, labelled and summarised apart from the passes.
  def test_a_not_applicable_rule_is_never_counted_as_a_pass
    report = build_report(%i[pass not_applicable not_applicable])

    assert_equal :ok, report.status
    assert_equal({ fail: 0, warn: 0, pass: 1, not_applicable: 2 }, report.counts)
    assert_equal "N/A", report.findings.last.label
    assert_includes report.summary, "1 pass"
    assert_includes report.summary, "2 n/a"
  end

  def test_registry_is_extensible_and_rejects_duplicate_codes
    auditor = PayCompiler::Safety::Auditor.new(rules: PayCompiler::Safety::Auditor::DEFAULT + [HouseRule.new])
    report = auditor.call(SafetyFixtures.compilation("novapay"))

    assert_includes report.findings.map(&:code), "HOUSE-001"
    assert_equal RULE_CODES.length + 1, report.findings.length

    error = assert_raises(ArgumentError) do
      PayCompiler::Safety::Auditor.new(rules: [HouseRule.new, HouseRule.new])
    end
    assert_includes error.message, "HOUSE-001"
    assert_raises(ArgumentError) { PayCompiler::Safety::Auditor.new(rules: []) }
  end

  def test_a_rule_that_raises_is_contained_and_blocks_release
    auditor = PayCompiler::Safety::Auditor.new(rules: [BrokenRule.new])
    report = auditor.call(SafetyFixtures.compilation("novapay"))

    assert_equal :unsafe, report.status
    assert_equal :fail, report.findings.first.status
    assert_includes report.findings.first.message, "could not be evaluated"
    assert_includes report.findings.first.message, "RuntimeError"
    refute_includes report.findings.first.message, "boom"
  end

  def test_auditor_requires_a_compilation
    assert_raises(ArgumentError) { PayCompiler::Safety::Auditor.new.call(nil) }
  end

  def test_finding_rejects_an_unknown_status
    assert_raises(ArgumentError) do
      PayCompiler::Safety::Finding.new(code: "X-1", title: "t", status: :maybe, message: "m")
    end
  end

  def test_finding_coerces_plain_evidence_strings
    finding = PayCompiler::Safety::Finding.new(
      code: "pay_x_1", title: "t", status: :pass, message: "m", evidence: ["a plain fact"]
    )

    assert_equal "PAY-X-1", finding.code
    assert_equal "a plain fact", finding.evidence.first.fact
    assert_nil finding.evidence.first.pointer
  end

  def test_safety_value_graph_is_deeply_immutable_without_freezing_caller_strings
    fact = +"mutable fact"
    message = +"mutable message"
    finding = PayCompiler::Safety::Finding.new(
      code: "pay_x_2",
      title: "title",
      status: :warn,
      message: message,
      evidence: [PayCompiler::Safety::Evidence.new(fact: fact, pointer: "#/path")],
      remediation: "review"
    )
    report = PayCompiler::Safety::Report.build(provider_name: "provider", findings: [finding])

    refute fact.frozen?
    refute message.frozen?
    assert report.frozen?
    assert report.provider_name.frozen?
    assert report.findings.frozen?
    assert report.findings.first.message.frozen?
    assert report.findings.first.evidence.frozen?
    assert report.findings.first.evidence.first.fact.frozen?
    assert_raises(FrozenError) { report.findings.first.message << " changed" }
    assert_raises(FrozenError) { report.findings.first.evidence.first.fact << " changed" }
  end

  private

  def build_report(statuses)
    findings = statuses.each_with_index.map do |status, index|
      PayCompiler::Safety::Finding.new(
        code: format("PAY-T-%03d", index), title: "t", status: status, message: "m"
      )
    end
    PayCompiler::Safety::Report.build(provider_name: "test", findings: findings)
  end

  class HouseRule < PayCompiler::Safety::Rule
    def code
      "HOUSE-001"
    end

    def title
      "House rule"
    end

    def call(compilation)
      verdict(:pass, "audited #{compilation.provider_name}", evidence: [fact("house policy")])
    end
  end

  class BrokenRule < PayCompiler::Safety::Rule
    def code
      "BROKEN-001"
    end

    def title
      "Broken rule"
    end

    def call(_compilation)
      raise "boom"
    end
  end
end
