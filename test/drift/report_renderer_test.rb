# frozen_string_literal: true

require_relative "test_helper"

class DriftReportRendererTest < Minitest::Test
  def test_text_output_is_a_compiler_style_listing
    output = renderer.render_text

    assert_includes output, "Semantic drift: novapay  1.0.0 -> 1.1.0"
    assert_includes output, "3 breaking, 1 risky, 1 compatible"
    assert_match(/^COMPATIBLE  DRIFT-STATUS-001    provider status on_hold$/, output)
    assert_match(/^RISKY       DRIFT-CONTRACT-001  createPayout header Idempotency-Key$/, output)
    assert_includes output, "  before   1000 RUB"
    assert_includes output, "  after    2500 RUB"
    assert_includes output, "  pointer  #/components/schemas/Recipient/required"
    assert_includes output, "Verdict: BREAKING - 3 changes must be resolved"
    assert output.end_with?("\n")
  end

  def test_text_output_never_reports_a_threshold_in_provider_units
    output = renderer.render_text

    refute_match(/^  before   100000/, output)
    refute_match(/^  after    250000/, output)
  end

  def test_markdown_output_carries_the_same_facts
    output = renderer.render_markdown

    assert_includes output, "# Semantic Drift: novapay 1.0.0 -> 1.1.0"
    assert_includes output, "| Severity | Code | Subject | Before | After |"
    assert_includes output, "| BREAKING | `DRIFT-LIMIT-001` | minimum operation amount | 1000 RUB | 2500 RUB |"
    assert_includes output, "### RISKY  DRIFT-CONTRACT-001  createPayout header Idempotency-Key"
    assert_includes output, "hardening change, not a regression"
    assert_includes output, "## Verdict"
    assert_includes output, "Verdict: BREAKING"
    assert output.end_with?("\n")
  end

  def test_render_dispatches_on_format
    assert_equal renderer.render_text, renderer.render
    assert_equal renderer.render_markdown, renderer.render(:markdown)
  end

  def test_rendering_is_byte_for_byte_deterministic
    assert_equal renderer.render_text, renderer.render_text
    assert_equal renderer.render_markdown, renderer.render_markdown
  end

  def test_an_empty_comparison_renders_a_compatible_verdict
    compilation = DriftFixtures.compilation("novapay")
    output = PayCompiler::Drift::ReportRenderer.new([], baseline: compilation, candidate: compilation)

    assert_includes output.render_text, "No semantic change."
    assert_includes output.render_text, "Verdict: COMPATIBLE"
    assert_includes output.render_markdown, "No semantic change was detected."
    refute output.breaking?
  end

  def test_counts_and_breaking_predicate
    assert_equal({ breaking: 3, risky: 1, compatible: 1 }, renderer.counts)
    assert renderer.breaking?
  end

  def test_renders_without_compilation_metadata
    output = PayCompiler::Drift::ReportRenderer.new(DriftFixtures.novapay_upgrade).render_text

    assert_includes output, "Semantic drift: integration  unknown -> unknown"
    assert_includes output, "not recorded"
  end

  private

  def renderer
    @renderer ||= PayCompiler::Drift::ReportRenderer.new(
      DriftFixtures.novapay_upgrade,
      baseline: DriftFixtures.compilation("novapay"),
      candidate: DriftFixtures.compilation("novapay_v11", provider_name: "novapay")
    )
  end
end
