# frozen_string_literal: true

require_relative "test_helper"

class EmissionPortablePatternTest < Minitest::Test
  def test_production_context_lowers_ecmascript_anchors_before_emission
    context = PayCompiler::Emission::Context.new(
      EmissionFixture.production_compilation,
      strict_mir: true
    )

    assert_equal "\\A7\\d{10}\\z", context.phone_pattern
    regexp = Regexp.new(context.phone_pattern, timeout: 0.05)
    assert_match(regexp, "79001234567")
    refute_match(regexp, "prefix\n79001234567\nsuffix")
  end

  def test_generated_mock_validation_schema_uses_the_same_lowered_pattern
    schema = PayCompiler::Conformance::SpecTools.validation_schema(
      "type" => "string",
      "pattern" => "^7\\d{10}$"
    )

    assert_equal "\\A7\\d{10}\\z", schema.fetch("pattern")
  end
end
