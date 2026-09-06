# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "openssl"
require "open3"
require "rbconfig"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "pay_compiler"

FakeOperation = Struct.new(
  :id,
  :method,
  :path,
  :direction,
  :role,
  :request_schema,
  :responses,
  :parameters,
  :auth,
  :source,
  keyword_init: true
)

FakeDiagnostic = Struct.new(:code, :severity, :message, :source, :hint, keyword_init: true)

FakeCompilation = Struct.new(
  :provider_name,
  :source_path,
  :spec_digest,
  :operations,
  :mappings,
  :diagnostics,
  :provenance,
  :metadata,
  keyword_init: true
)

# Minimal implementation of the target profile's Result ABI for isolated
# generated-service tests that do not load the full conformance harness.
EmissionContractResult = Data.define(:failed, :status, :message, :data) do
  class << self
    def succeeded(payload = nil)
      attributes = payload.is_a?(Hash) ? payload : {}
      new(failed: false, status: attributes[:status] || attributes["status"], message: nil, data: attributes)
    end

    def failed(status, message, details = {})
      new(failed: true, status: status.to_s, message: message.to_s, data: details)
    end
  end

  def ok?
    !failed
  end

  def failed?
    failed
  end

  def [](key)
    return ok? if key.to_s == "ok"
    return status if key.to_s == "status"
    return message if key.to_s == "message"

    data[key] || data[key.to_s] || data[key.to_sym]
  end
end

# Exact host-side helper contract used by generated services. Isolated tests
# inherit this adapter instead of an empty class so they cannot accidentally
# pass while bypassing the versioned Result ABI.
EmissionContractBaseService = Class.new do
  def check_conditions(_operation, _request_method)
    success(nil)
  end

  def create_request(_operation, _request_method)
    failure(:not_implemented, "create_request is not implemented", {})
  end

  def process_callback(_payload)
    failure(:not_implemented, "process_callback is not implemented", {})
  end

  def fetch_status(_operation)
    failure(:not_implemented, "fetch_status is not implemented", {})
  end

  private

  def success(payload)
    EmissionContractResult.succeeded(payload)
  end

  def failure(status, message, details)
    EmissionContractResult.failed(status, message, details)
  end
end

module EmissionFixture
  module_function

  ROOT = File.expand_path("../..", __dir__)

  def production_compilation
    @production_compilation ||= begin
      profile = PayCompiler::Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: File.join(ROOT, "docs/provider_api.yaml"),
        provider_name: "nova_pay",
        profile: profile
      )
      raise result.diagnostics.map(&:message).join("\n") unless result.success?

      result.compilation
    end
  end

  def compilation
    request_schema = {
      type: "object",
      properties: {
        amount: { type: "integer", minimum: 100_000, example: 1_999 },
        currency: { type: "string", enum: ["RUB"], example: "RUB" },
        external_id: { type: "string", maxLength: 64, example: "op_abc123" },
        recipient: {
          type: "object",
          properties: {
            type: { type: "string", enum: ["sbp"] },
            phone: { type: "string", pattern: "^7\\d{10}$", example: "79001234567" }
          }
        }
      }
    }
    callback_schema = {
      examples: {
        completed: { value: { event: "payout.completed", payout_id: "np_1", status: "completed" } },
        failed: { value: { event: "payout.failed", payout_id: "np_1", status: "failed", error: { code: "recipient_not_found" } } }
      },
      schema: {
        properties: {
          event: { enum: ["payout.completed", "payout.failed"] },
          payout_id: { type: "string" },
          status: { enum: ["completed", "failed"] }
        }
      }
    }

    FakeCompilation.new(
      provider_name: "NovaPay",
      source_path: "provider_api.yaml",
      spec_digest: "sha256:abc123",
      operations: [
        FakeOperation.new(
          id: "createPayout",
          method: "POST",
          path: "/payouts",
          direction: :outbound,
          role: :create,
          request_schema: request_schema,
          responses: {
            "201" => { description: "created", example: { id: "np_1", status: "pending", amount: 1_999 } },
            "409" => { description: "Duplicate idempotency key", example: { id: "np_1", status: "pending" } },
            "422" => { example: { error: { code: "validation_error", message: "invalid" } } }
          },
          parameters: [{ name: "Idempotency-Key", in: "header" }],
          auth: { type: "apiKey", in: "header", name: "ApiKeyAuth", parameter_name: "X-API-Key", api_key: "must-not-leak" },
          source: { pointer: "#/paths/~1payouts/post", line: 20 }
        ),
        FakeOperation.new(
          id: "getPayoutStatus",
          method: "GET",
          path: "/payouts/{payout_id}",
          direction: :outbound,
          role: :status,
          request_schema: {},
          responses: { "200" => { example: { id: "np_1", status: "completed", amount: 1_999 } } },
          parameters: [{ name: "payout_id", in: "path", required: true }],
          auth: { type: "apiKey", in: "header", name: "ApiKeyAuth", parameter_name: "X-API-Key" },
          source: { pointer: "#/paths/~1payouts~1{payout_id}/get", line: 80 }
        ),
        FakeOperation.new(
          id: "payoutWebhook",
          method: "POST",
          path: "/webhooks/payout",
          direction: :inbound,
          role: :callback,
          request_schema: callback_schema,
          responses: { "200" => { example: { received: true } } },
          parameters: [{ name: "X-NovaPay-Signature", in: "header", required: true }],
          auth: {},
          source: { pointer: "#/paths/~1webhooks~1payout/post", line: 120 }
        )
      ],
      mappings: {
        statuses: {
          "pending" => "in_progress",
          "completed" => "approved",
          "failed" => "rejected"
        },
        errors: {
          "401" => "invalid_credentials",
          "validation_error" => "validation_error",
          "recipient_not_found" => "recipient_not_found"
        },
        money: {
          factor: 100,
          provider_representation: "integer",
          platform_minimum: "1000.0"
        },
        fields: {
          "amount" => "operation.amount",
          "external_id" => "operation.id",
          "recipient" => "operation.payout_requisite"
        },
        webhook: {
          supported: true,
          signature_header: "X-NovaPay-Signature",
          signature_algorithm: "hmac-sha256",
          signature_encoding: "hex_lower"
        }
      },
      diagnostics: [
        FakeDiagnostic.new(
          code: "SPEC-EXAMPLE-001",
          severity: :warning,
          message: "Example violates the declared enum",
          source: { pointer: "#/components/schemas/Error" },
          hint: "Keep the runtime fallback"
        )
      ],
      provenance: {
        statuses: { rule: "STATUS-MAP", pointer: "#/components/schemas/PayoutResponse/properties/status" },
        money: { rule: "MONEY-UNIT-001", pointer: "#/components/schemas/CreatePayoutRequest/properties/amount" }
      },
      metadata: { api_key: "also-must-not-leak" }
    )
  end
end
