# frozen_string_literal: true

require "psych"
require_relative "test_helper"

# A provider field the platform contract has no counterpart for is never
# guessed: the compiler refuses it, the generated service carries a
# FIELD-UNMAPPED-001 comment instead of a value, and INTEGRATION.md has to name
# the field and the answer that maps it. Blocking without saying where to write
# the mapping leaves the operator with a red build and no next step.
class UnmappedFieldGuideTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  UNKNOWN_FIELD = "settlement_batch"

  def test_the_guide_names_an_unmapped_required_field_and_the_answer_that_maps_it
    guide = guide_with_unknown_required_field

    assert_includes guide, UNKNOWN_FIELD, "the guide must name the field it refused to map"
    assert_includes guide, "field.source.#{UNKNOWN_FIELD}",
      "the guide must name the subject an operator records the mapping under"
    assert_includes guide, "field_source", "the overridable axis must be listed with the others"
  end

  def test_a_fully_mapped_specification_gets_no_unmapped_section
    refute_includes guide_for(File.join(ROOT, "docs/provider_api.yaml")), "## Unmapped provider fields"
  end

  private

  def guide_with_unknown_required_field
    Dir.mktmpdir("paycompiler-unmapped-guide") do |directory|
      spec_path = File.join(directory, "spec.yaml")
      document = Psych.safe_load(File.binread(File.join(ROOT, "docs/provider_api.yaml")), aliases: true)
      schema = document.dig("components", "schemas", "CreatePayoutRequest")
      schema["required"] << UNKNOWN_FIELD
      schema["properties"][UNKNOWN_FIELD] = { "type" => "string" }
      File.binwrite(spec_path, Psych.dump(document))

      guide_for(spec_path)
    end
  end

  def guide_for(spec_path)
    profile = PayCompiler::Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
    compiled = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: spec_path,
      provider_name: "nova_pay",
      profile: profile
    )
    raise compiled.diagnostics.map(&:message).join("\n") unless compiled.success?

    context = PayCompiler::Emission::Context.new(compiled.compilation)
    PayCompiler::Emission::DocumentationRenderer.new(context).render
  end
end
