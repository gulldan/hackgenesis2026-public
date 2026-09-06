# frozen_string_literal: true

require "psych"
require_relative "test_helper"

# The per-operation error list in INTEGRATION.md documents the HTTP action
# tables the service actually carries: outbound operations that declare error
# responses. An operation with none has no table of its own, and the inbound
# callback never issues a request at all.
class IntegrationGuideErrorsTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  def test_the_per_operation_list_names_only_operations_that_have_a_table
    entries = per_operation_entries(guide_for(File.join(ROOT, "docs/provider_api.yaml")))

    assert_equal %w[cancelPayout createPayout getPayoutStatus], entries.keys.sort
    refute_includes entries.keys, "getBalance", "getBalance declares no error response"
    entries.each { |operation_id, actions| refute_empty actions, "#{operation_id} rendered an empty bullet" }
  end

  def test_the_inbound_callback_is_not_listed_as_an_outgoing_operation
    Dir.mktmpdir("paycompiler-guide-errors") do |directory|
      spec_path = File.join(directory, "spec.yaml")
      document = Psych.safe_load(File.binread(File.join(ROOT, "docs/provider_api.yaml")), aliases: true)
      document["paths"]["/webhooks/payout"]["post"]["responses"]["401"] = { "description" => "Bad signature" }
      File.binwrite(spec_path, Psych.dump(document))

      refute_includes per_operation_entries(guide_for(spec_path)).keys, "payoutWebhook"
    end
  end

  private

  def per_operation_entries(guide)
    section = guide[/^Per-operation HTTP actions:\n\n(.*?)\n\n/m]

    return {} unless section

    section.scan(/^- `([^`]+)`:(.*)$/).to_h { |operation_id, actions| [operation_id, actions.strip] }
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
