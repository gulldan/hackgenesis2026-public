# frozen_string_literal: true

require_relative "test_helper"
require_relative "../../examples/rules/operation_budget"

class ExternalRuleTest < Minitest::Test
  def test_external_rule_is_enforced_at_compilation_and_rechecked_in_artifact_emission
    root = File.expand_path("../..", __dir__)
    profile = PayCompiler::Domain::TargetProfile.load(File.join(root, "profiles/space_payments.v1.yml"))
    policy = policy_for(20)
    compiler = PayCompiler::Application::CompileSpecification.new(release_policy: policy)
    args = { spec_path: File.join(root, "docs/provider_api.yaml"), provider_name: "house", profile: profile }
    compiled = compiler.call(**args)
    assert compiled.success?, compiled.diagnostics.join("\n")
    assert_equal 9, compiled.compilation.metadata.fetch(:safety).fetch(:counts).values.sum
    Dir.mktmpdir do |directory|
      result = PayCompiler::Emission::Pipeline.call(compilation: compiled.compilation, output_dir: directory, release_policy: policy)
      assert_includes File.read(result["SAFETY.md"]), "ORG-OPERATION-BUDGET-001"
      changed = PayCompiler::Emission::Pipeline.call(compilation: compiled.compilation, output_dir: directory, release_policy: policy_for(1))
      assert_includes File.read(changed["SAFETY.md"]), "UNSAFE"
    end
    blocked = PayCompiler::Application::CompileSpecification.new(release_policy: policy_for(1)).call(**args)
    refute blocked.releasable?
    assert_includes blocked.diagnostics.map(&:code), "COMPILE-SAFETY-001"
  end

  private

  def policy_for(limit)
    auditor = PayCompiler::Safety::Auditor.new(rules: PayCompiler::Safety::Auditor::DEFAULT + [HouseRules::OperationBudget.new(limit: limit)])
    PayCompiler::Application::ReleasePolicy.new(auditor: auditor)
  end
end
