# frozen_string_literal: true

require "minitest/autorun"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "pay_compiler"

class DomainImmutabilityTest < Minitest::Test
  def test_ir_instruction_deeply_freezes_arguments
    instruction = PayCompiler::IR::Instruction.new(
      opcode: :object,
      arguments: { fields: { amount: "%amount" } }
    )

    assert_raises(FrozenError) { instruction.arguments[:fields][:amount] = "%other" }
  end

  def test_hir_operation_deeply_freezes_provider_schemas
    operation = PayCompiler::Domain::HIR::Operation.new(
      id: "create", method: "post", path: "/payments", direction: :outbound,
      role: :create, summary: "", parameters: [],
      request_schema: { "properties" => { "amount" => { "type" => "integer" } } },
      responses: {}, auth: [], source: nil
    )

    amount = operation.request_schema["properties"]["amount"]
    assert_raises(FrozenError) { amount["type"] = "string" }
  end

  def test_target_profile_is_deeply_immutable
    profile = PayCompiler::Domain::TargetProfile.load(
      File.expand_path("../profiles/space_payments.v1.yml", __dir__)
    )

    assert_raises(FrozenError) { profile.operation.fetch("amount")["path"] = "other" }
  end

  def test_diagnostic_details_are_deeply_immutable
    diagnostic = PayCompiler::Diagnostics::Diagnostic.new(
      code: "TEST-001", severity: :warning, message: "test", details: { nested: { values: ["x"] } }
    )

    assert_raises(FrozenError) { diagnostic.details.fetch(:nested).fetch(:values) << "y" }
  end

  def test_compilation_metadata_is_deeply_immutable
    compilation = PayCompiler::Compilation.new(
      provider_name: "provider",
      source_path: __FILE__,
      spec_digest: "abc",
      profile: nil,
      hir: nil,
      mir: nil,
      operations: [],
      mappings: { statuses: { "pending" => "in_progress" } },
      diagnostics: [],
      provenance: [],
      metadata: { decision: { alternatives: ["one"] } }
    )

    assert_raises(FrozenError) { compilation.metadata.fetch(:decision).fetch(:alternatives) << "two" }
    assert_raises(FrozenError) { compilation.mappings.fetch(:statuses)["pending"] = "approved" }
  end

  def test_emission_context_copies_and_deeply_freezes_normalized_input
    input = {
      "provider_name" => "immutable",
      "operations" => [
        {
          "id" => "create", "method" => "POST", "path" => "/payouts",
          "direction" => "outbound", "role" => "create",
          "request_schema" => { "properties" => { "amount" => { "type" => "integer" } } }
        }
      ],
      "mappings" => {
        "money" => { "object_fields" => { "amount" => "value" } },
        "webhook" => { "verification" => { "algorithm" => "hmac-sha256" } }
      },
      "metadata" => { "safety" => { "findings" => ["PAY-TEST-001"] } },
      "provenance" => [{ "decision" => { "evidence" => ["schema"] } }]
    }

    context = PayCompiler::Emission::Context.new(input)

    assert context.metadata.dig("safety", "findings").frozen?
    assert context.provenance.dig(0, "decision", "evidence").frozen?
    assert context.money.dig("object_fields").frozen?
    assert context.webhook.dig("verification").frozen?
    assert context.operations.first.request_schema.dig("properties", "amount").frozen?

    input.dig("metadata", "safety", "findings") << "PAY-OTHER-001"
    assert_equal ["PAY-TEST-001"], context.metadata.dig("safety", "findings")
  end
end
