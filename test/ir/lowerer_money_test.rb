# frozen_string_literal: true

require_relative "test_helper"

class LowererMoneyTest < Minitest::Test
  include IRTestSupport

  def test_provider_inference_does_not_overwrite_the_target_profile_money_type
    program = PayCompiler::IR::Lowerer.new(hir_with_provider_currency("USD"), profile: profile).call
    instructions = program.procedure(:create_request).instructions
    source = instructions.find { |instruction| instruction.result == "%amount" }
    encoded = instructions.find { |instruction| instruction.result == "%provider_amount" }

    assert_equal "Money<RUB,major,decimal>", source.type.to_s
    assert_equal "RUB", encoded.type.currency
    assert(encoded.arguments[:exact])

    # The provider's own currency never becomes the nominal one, and the
    # mismatch is carried through the pipeline as a finding: the operation
    # supplies its currency at run time, so a USD-only provider does not make
    # the lowered program unexecutable.
    verification = PayCompiler::IR::Verifier.new.call(program)
    assert_predicate verification, :success?, verification.diagnostics.map(&:message).join("\n")
    mismatch = verification.diagnostics.find { |item| item.code == "MONEY-CURRENCY-001" }
    refute_nil mismatch
    assert_equal :warning, mismatch.severity
    assert_equal "RUB", mismatch.details.fetch(:nominal_currency)
    assert_equal ["USD"], mismatch.details.fetch(:allowed_currencies)

    compilation = PayCompiler::IR::PassManager.new(level: :O0, profile: profile).call(program)
    assert_predicate compilation, :success?, compilation.diagnostics.map(&:message).join("\n")
    assert_includes compilation.diagnostics.map(&:code), "MONEY-CURRENCY-001"
  end

  def test_global_optional_idempotency_header_is_only_bound_where_the_key_exists
    hir = hir_with_provider_currency("RUB")
    parameter = { "name" => "Idempotency-Key", "in" => "header", "required" => false }
    create = hir.operations.fetch(0).with(parameters: [parameter])
    status = PayCompiler::Domain::HIR::Operation.new(
      id: "getPayment",
      method: "GET",
      path: "/payments/{payment_id}",
      direction: :outbound,
      role: :status,
      summary: "Get payment",
      parameters: [parameter],
      request_schema: {},
      responses: create.responses,
      auth: [],
      source: PayCompiler::Domain::Source.new(path: "spec.yml", pointer: "#/paths/~1payments~1{payment_id}/get")
    )

    program = PayCompiler::IR::Lowerer.new(hir.with(operations: [create, status]), profile: profile).call
    create_request = program.procedure(:create_request).instructions.find { |item| item.opcode == :http_request }
    status_request = program.procedure(:fetch_status).instructions.find { |item| item.opcode == :http_request }

    assert_equal "%idempotency_key", create_request.arguments.fetch(:headers).fetch("Idempotency-Key")
    refute status_request.arguments.fetch(:headers).key?("Idempotency-Key")
    assert_predicate PayCompiler::IR::Verifier.new.call(program), :success?
  end

  def test_request_fields_consume_semantic_bindings_without_reclassifying_substrings
    fields = {
      "amount" => "operation.amount",
      "value" => "operation.amount",
      "checksum" => "unresolved",
      "check_sum" => "unresolved",
      "summary" => "unresolved",
      "summary_value" => "unresolved",
      "reference_currency" => "operation.currency"
    }
    program = PayCompiler::IR::Lowerer.new(hir_with_provider_currency("USD", fields: fields), profile: profile).call
    payload = program.procedure(:create_request).instructions.find { |instruction| instruction.result == "%payload" }
    lowered = payload.arguments.fetch(:fields)

    assert_equal "%provider_amount", lowered.fetch("amount")
    assert_equal "%provider_amount", lowered.fetch("value")
    assert_equal "TODO(checksum)", lowered.fetch("checksum")
    assert_equal "TODO(check_sum)", lowered.fetch("check_sum")
    assert_equal "TODO(summary)", lowered.fetch("summary")
    assert_equal "TODO(summary_value)", lowered.fetch("summary_value")
    assert_equal "operation.currency", lowered.fetch("reference_currency")
  end

  def test_response_only_money_evidence_does_not_leave_dead_request_encoding
    hir = hir_with_provider_currency("USD", fields: { "transaction" => "unresolved" })
    program = PayCompiler::IR::Lowerer.new(hir, profile: profile).call
    create = program.procedure(:create_request)

    refute create.instructions.any? { |instruction| instruction.result == "%amount" }
    refute create.instructions.any? { |instruction| instruction.result == "%provider_amount" }
    assert_equal({ "transaction" => "TODO(transaction)" },
      create.instructions.find { |instruction| instruction.result == "%payload" }.arguments.fetch(:fields))

    optimized = PayCompiler::IR::PassManager.new(level: :O1, profile: profile).call(program)
    assert_predicate optimized, :success?, optimized.diagnostics.map(&:message).join("\n")
  end

  private

  def hir_with_provider_currency(currency, fields: { "amount" => "operation.amount" })
    operation = PayCompiler::Domain::HIR::Operation.new(
      id: "createPayment",
      method: "POST",
      path: "/payments",
      direction: :outbound,
      role: :create,
      summary: "Create payment",
      parameters: [],
      request_schema: {},
      responses: { "200" => { "content" => { "application/json" => { "schema" => { "type" => "object", "properties" => { "status" => { "type" => "string" } } } } } } },
      auth: [],
      source: PayCompiler::Domain::Source.new(path: "spec.yml", pointer: "#/paths/~1payments/post")
    )
    PayCompiler::Domain::HIR::ApiModel.new(
      provider_name: "testpay",
      title: "Test Pay",
      version: "1",
      servers: [{ "url" => "https://api.testpay.example" }],
      transport: {
        "provider_origins" => ["https://api.testpay.example"],
        "provider_server_urls" => ["https://api.testpay.example"],
        "oauth_origins" => {}
      },
      operations: [operation],
      schemas: {},
      security_schemes: {},
      mappings: {
        money: {
          currency: currency,
          allowed_currencies: [currency],
          platform_scale: :major,
          platform_representation: :decimal,
          provider_scale: :minor,
          provider_representation: :integer,
          factor: 100
        },
        statuses: { "ok" => "approved" },
        errors: {},
        webhook: {},
        fields: fields
      },
      diagnostics: [],
      provenance: []
    )
  end
end
