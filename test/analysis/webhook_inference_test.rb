# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Analysis
    class WebhookInferenceTest < Minitest::Test
      def test_nested_resource_id_is_not_confused_with_the_delivery_id
        webhook = AnalysisFixtures.model("fintrail").mappings.fetch(:webhook)

        assert_equal "jws-rs256", webhook.fetch(:signature_algorithm)
        assert_equal "jws_compact", webhook.fetch(:signature_encoding)
        assert_equal "/jwks", webhook.fetch(:jwks_path)
        assert_equal "id", webhook.fetch(:delivery_key)
        assert_equal "data.id", webhook.fetch(:provider_correlation_key)
        assert_equal "data.attributes.merchant_reference", webhook.fetch(:platform_correlation_key)
        assert_equal "data.attributes.state", webhook.fetch(:status_key)
        assert_equal "type", webhook.fetch(:event_key)
        assert_equal "data.attributes.amount", webhook.fetch(:amount_key)
        assert_equal "data.attributes.currency", webhook.fetch(:currency_key)
        assert_equal "occurred_at", webhook.fetch(:timestamp_key)
      end

      def test_undocumented_callback_money_is_not_invented
        webhook = AnalysisFixtures.model("novapay").mappings.fetch(:webhook)

        assert_nil webhook.fetch(:amount_key)
        assert_nil webhook.fetch(:currency_key)
        assert_equal "completed_at", webhook.fetch(:timestamp_key)
      end

      def test_money_object_callback_uses_the_value_leaf_as_its_amount
        webhook = AnalysisFixtures.model("paypal").mappings.fetch(:webhook)

        assert_equal "resource.amount.value", webhook.fetch(:amount_key)
        assert_equal "resource.amount.currency_code", webhook.fetch(:currency_key)
      end

      def test_timestamped_hmac_scheme_carries_its_freshness_contract
        webhook = AnalysisFixtures.model("cascade").mappings.fetch(:webhook)

        assert_equal "timestamp.raw_body", webhook.fetch(:signature_material)
        assert_equal "unresolved", webhook.fetch(:signature_algorithm)
        assert_equal "hex_lower", webhook.fetch(:signature_encoding)
        assert_equal 300, webhook.fetch(:signature_tolerance_seconds)
        assert_equal "payout_id", webhook.fetch(:provider_correlation_key)
        assert_equal "reference", webhook.fetch(:platform_correlation_key)
        assert_equal "state", webhook.fetch(:status_key)
        assert_nil webhook.fetch(:delivery_key)
      end

      def test_generic_jws_wording_does_not_invent_rs256
        analyze_webhook(signature_description: "Compact JWS signature of the raw body") do |model, webhook|
          assert_equal "unresolved", webhook.fetch(:signature_algorithm)
          assert_equal "unresolved", webhook.fetch(:signature_encoding)
          refute_includes model.diagnostics.map(&:code), "SEC-WEBHOOK-FRESHNESS-UNSUPPORTED-001"
        end
      end

      def test_rs256_freshness_claim_is_blocking_and_not_lowered_as_enforced
        analyze_webhook(
          signature_description: "Compact JWS signature using RS256; reject notifications older than 5 minutes"
        ) do |model, webhook|
          diagnostic = model.diagnostics.find do |entry|
            entry.code == "SEC-WEBHOOK-FRESHNESS-UNSUPPORTED-001"
          end

          refute_nil diagnostic
          assert_equal :error, diagnostic.severity
          assert_equal "raw_body", webhook.fetch(:signature_material)
          assert_nil webhook.fetch(:signature_tolerance_seconds)
        end
      end

      def test_basic_and_signature_requirement_lowers_both_credentials
        analyze_webhook(
          signature_description: "HMAC-SHA256 lowercase hex signature of the raw body",
          security: "[{ BasicAuth: [], SignatureAuth: [] }]"
        ) do |model, webhook|
          refute_includes model.diagnostics.map(&:code), "AUTH-INBOUND-UNSUPPORTED-001"
          assert_equal(
            [{ "scheme" => "basic", "header" => "Authorization", "security_scheme" => "BasicAuth" }],
            webhook.fetch(:inbound_auth)
          )
          assert_equal "X-Callback-Signature", webhook.fetch(:signature_header)
        end
      end

      def test_bearer_and_api_key_headers_are_lowered_as_transport_credentials
        analyze_webhook(
          signature_description: "Opaque delivery identifier",
          security: "[{ BearerAuth: [], TenantKey: [] }]"
        ) do |model, webhook|
          refute_includes model.diagnostics.map(&:code), "AUTH-INBOUND-UNSUPPORTED-001"
          assert_equal(
            [
              { "scheme" => "api_key", "header" => "X-Tenant-Key", "security_scheme" => "TenantKey" },
              { "scheme" => "bearer", "header" => "Authorization", "security_scheme" => "BearerAuth" }
            ],
            webhook.fetch(:inbound_auth)
          )
        end
      end

      def test_oauth2_on_the_inbound_operation_is_still_refused
        analyze_webhook(
          signature_description: "HMAC-SHA256 lowercase hex signature of the raw body",
          security: "[{ InboundOauth: [] }]"
        ) do |model, webhook|
          diagnostic = model.diagnostics.find { |entry| entry.code == "AUTH-INBOUND-UNSUPPORTED-001" }

          refute_nil diagnostic
          assert_equal :error, diagnostic.severity
          schemes = diagnostic.details.fetch(:unsupported_requirements).first.fetch(:schemes)
          assert_equal %w[InboundOauth], schemes.map { |scheme| scheme.fetch(:name) }
          assert_empty webhook.fetch(:inbound_auth)
        end
      end

      # Two requirements are an OR the sender chooses from. Enforcing both would
      # reject a delivery the specification allows, so nothing is lowered.
      def test_alternative_requirements_with_different_credentials_are_refused
        analyze_webhook(
          signature_description: "Opaque delivery identifier",
          security: "[{ BasicAuth: [] }, { BearerAuth: [] }]"
        ) do |model, webhook|
          diagnostic = model.diagnostics.find { |entry| entry.code == "AUTH-INBOUND-UNSUPPORTED-001" }

          refute_nil diagnostic
          assert_equal [0, 1], diagnostic.details.fetch(:unsupported_requirements).map { |item| item.fetch(:requirement) }
          assert_empty webhook.fetch(:inbound_auth)
        end
      end

      def test_matching_signature_security_scheme_is_fully_enforceable
        analyze_webhook(
          signature_description: "HMAC-SHA256 lowercase hex signature of the raw body",
          security: "[{ SignatureAuth: [] }]"
        ) do |model, _webhook|
          refute_includes model.diagnostics.map(&:code), "AUTH-INBOUND-UNSUPPORTED-001"
        end
      end

      # A contract the specification states in full is recorded, not warned about.
      def test_a_fully_stated_hmac_contract_is_an_informational_finding
        analyze_webhook(signature_description: "Lowercase hex HMAC-SHA256 of the raw body") do |model, webhook|
          assert_equal "hex_lower", webhook.fetch(:signature_encoding)
          assert_equal "raw_body", webhook.fetch(:signature_material)
          diagnostic = model.diagnostics.find { |entry| entry.code == "SEC-WEBHOOK-001" }
          assert_equal :info, diagnostic.severity
          assert_includes diagnostic.message, "as the specification states"
        end
      end

      def test_hmac_without_explicit_encoding_is_release_blocking
        analyze_webhook(signature_description: "HMAC-SHA256 hex digest of the raw request body") do |model, webhook|
          assert_equal "unresolved", webhook.fetch(:signature_encoding)
          diagnostic = model.diagnostics.find { |entry| entry.code == "SEC-WEBHOOK-001" }
          assert_equal :error, diagnostic.severity
        end
      end

      def test_hmac_without_explicit_signed_bytes_is_release_blocking
        analyze_webhook(signature_description: "Lowercase hex HMAC-SHA256 callback signature") do |model, webhook|
          assert_equal "hex_lower", webhook.fetch(:signature_encoding)
          assert_equal "unresolved", webhook.fetch(:signature_material)
          diagnostic = model.diagnostics.find { |entry| entry.code == "SEC-WEBHOOK-001" }
          assert_equal :error, diagnostic.severity
        end
      end

      def test_hmac_freshness_phrase_does_not_invent_timestamp_dot_body_material
        analyze_webhook(
          signature_description: "Lowercase hex HMAC-SHA256 of the raw body; reject notifications older than 5 minutes"
        ) do |model, webhook|
          assert_equal "raw_body", webhook.fetch(:signature_material)
          assert_equal 300, webhook.fetch(:signature_tolerance_seconds)
          diagnostic = model.diagnostics.find { |entry| entry.code == "SEC-WEBHOOK-001" }
          assert_equal :error, diagnostic.severity
        end
      end

      def test_timestamp_dot_body_without_a_verifiable_window_is_release_blocking
        analyze_webhook(
          signature_description: 'Lowercase hex HMAC-SHA256: t=<unix ts>,v1=<hmac of "<t>.<raw body>">'
        ) do |model, webhook|
          assert_equal "timestamp.raw_body", webhook.fetch(:signature_material)
          assert_nil webhook.fetch(:signature_tolerance_seconds)
          diagnostic = model.diagnostics.find { |entry| entry.code == "SEC-WEBHOOK-001" }
          assert_equal :error, diagnostic.severity
        end
      end

      private

      def analyze_webhook(signature_description:, security: "[]")
        source = <<~YAML
          openapi: 3.1.0
          info: { title: Callback auth, version: "1" }
          paths: {}
          webhooks:
            paymentChanged:
              post:
                operationId: paymentCallback
                summary: Payment state notification
                security: #{security}
                parameters:
                  - name: X-Callback-Signature
                    in: header
                    required: true
                    description: #{signature_description.inspect}
                    schema: { type: string }
                requestBody:
                  required: true
                  content:
                    application/json:
                      schema:
                        type: object
                        required: [payment_id, status]
                        properties:
                          payment_id: { type: string }
                          status: { type: string, enum: [completed] }
                responses:
                  "204": { description: accepted }
          components:
            securitySchemes:
              BasicAuth: { type: http, scheme: basic }
              BearerAuth: { type: http, scheme: bearer }
              TenantKey: { type: apiKey, in: header, name: X-Tenant-Key }
              SignatureAuth: { type: apiKey, in: header, name: X-Callback-Signature }
              InboundOauth:
                type: oauth2
                flows:
                  clientCredentials:
                    tokenUrl: https://provider.example/token
                    scopes: {}
        YAML
        AnalysisFixtures.analyze_source(source) do |model|
          yield model, model.mappings.fetch(:webhook)
        end
      end
    end
  end
end
