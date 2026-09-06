# frozen_string_literal: true

require_relative "test_helper"

class SafetyReportRendererTest < Minitest::Test
  def test_renders_a_compiler_style_listing_with_evidence_and_a_verdict
    document = render("novapay")

    assert_includes document, "# Payment Safety Audit: novapay"
    assert_includes document, "```text"
    assert_match(/^WARN  PAY-FINAL-001/, document)
    assert_match(/^WARN  PAY-IDEMP-001/, document)
    assert_match(/^WARN  PAY-SIGN-001 /, document)
    assert_includes document, "### WARN  PAY-FINAL-001  Final state rollback"
    assert_includes document, "Evidence:"
    assert_includes document, "`mir:process_callback`"
    assert_includes document, "`#/paths/~1payouts/post/parameters/0`"
    assert_includes document, "Fix: "
    assert_includes document, "## Verdict"
    assert_includes document, "novapay: MANUAL REVIEW REQUIRED"
    assert_match(/fail 0   warn \d   pass \d/, document)
    assert document.end_with?("\n")
  end

  def test_a_provider_without_webhooks_renders_without_placeholders
    document = render("steppepay")

    assert_includes document, "# Payment Safety Audit: steppepay"
    assert_includes document, "no inbound callback"
    refute_includes document, "*(none recorded)*"
    refute_includes document, "#<"
  end

  # The verdict was always honest; the word was not. A rule the build never
  # reaches is shown as N/A everywhere the status is shown, and the pass total
  # never absorbs it.
  def test_an_inapplicable_rule_is_rendered_as_n_a_and_left_out_of_the_pass_total
    document = render("steppepay")

    assert_match(/^N\/A   PAY-SIGN-001/, document)
    assert_includes document, "### N/A  PAY-SIGN-001"
    refute_match(/^PASS  PAY-SIGN-001/, document)
    refute_includes document, "### PASS  PAY-REPLAY-001"
    assert_includes document, "`N/A` the rule's subject does not exist in this build"
    assert_match(/Result: MANUAL REVIEW REQUIRED . 0 fail, 4 warn, 1 pass, 3 n\/a/, document)
    assert_match(/fail 0   warn 4   pass 1   n\/a 3/, document)
  end

  def test_rendering_is_byte_for_byte_deterministic
    assert_equal render("cascade"), render("cascade")
    assert_equal render("fintrail").bytesize, render("fintrail").bytesize
  end

  def test_the_report_never_leaks_a_table_breaking_pipe
    SafetyFixtures::SPECS.each_key do |provider|
      render(provider).each_line do |line|
        next unless line.start_with?("| ")

        refute_match(/[^\\]\|[^ |]/, line, "#{provider}: #{line}")
      end
    end
  end

  def test_an_empty_registry_result_still_renders_a_verdict
    report = PayCompiler::Safety::Report.build(provider_name: "novapay", findings: [])
    document = PayCompiler::Safety::ReportRenderer.new(context("novapay"), report).render

    assert_includes document, "No rules were evaluated."
    assert_includes document, "novapay: OK"
  end

  private

  def context(provider)
    PayCompiler::Emission::Context.new(SafetyFixtures.compilation(provider))
  end

  def render(provider)
    PayCompiler::Safety::ReportRenderer.new(context(provider), SafetyFixtures.report(provider)).render
  end
end
