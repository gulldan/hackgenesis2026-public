# frozen_string_literal: true

require_relative "test_helper"

# What the compiler understood about getting past the provider's front door.
#
# `security` is a list of ALTERNATIVES and each alternative is a set of schemes
# required TOGETHER, so the two things worth pinning are that the conjunction
# survives and that the choice between alternatives is a stated order rather
# than "whichever the document listed first".
class AuthorizationAnalysisTest < Minitest::Test
  include RoleAssertions

  def plan(key)
    AnalysisFixtures.model(key).mappings.fetch(:auth_plan)
  end

  def schemes(key)
    plan(key).fetch("schemes")
  end

  # --- one scheme, one credential ---------------------------------------

  def test_api_key_in_a_header_is_recognised_with_its_own_header_name
    scheme = schemes("novapay").fetch(0)

    assert_equal "api_key", scheme.fetch("kind")
    assert_equal "X-API-Key", scheme.fetch("parameter_name")
    assert_equal "header", scheme.fetch("location")
  end

  def test_http_basic_is_recognised_as_basic_and_not_as_a_bearer_token
    scheme = schemes("yookassa").fetch(0)

    assert_equal "basic", scheme.fetch("kind")
    assert_equal "basic", scheme.fetch("http_scheme")
  end

  # --- oauth2 client credentials ----------------------------------------

  def test_client_credentials_flow_binds_the_token_url_and_its_scopes
    scheme = schemes("cascade").fetch(0)

    assert_equal "oauth2_client_credentials", scheme.fetch("kind")
    assert_equal "https://auth.cascade.example/oauth2/token", scheme.fetch("token_url")
    assert_equal "client_credentials", scheme.fetch("grant_type")
    assert_equal ["payouts.write"], scheme.fetch("scopes")
    assert_equal "client_secret_basic", scheme.fetch("token_client_auth_method")
  end

  def test_client_credentials_flow_without_secret_transport_evidence_is_blocking
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Unspecified token auth, version: "1" }
      paths:
        /payouts:
          post:
            operationId: createPayout
            security: [{ OAuth: [payouts.write] }]
            responses: { "200": { description: ok } }
      components:
        securitySchemes:
          OAuth:
            type: oauth2
            flows:
              clientCredentials:
                tokenUrl: https://auth.example/token
                scopes: { payouts.write: Write payouts }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      scheme = model.mappings.fetch(:auth_plan).fetch("schemes").fetch(0)
      diagnostic = diagnostics_for(model, "AUTH-OAUTH-CLIENT-001").first

      assert_nil scheme.fetch("token_client_auth_method")
      refute_nil diagnostic
      assert_equal :error, diagnostic.severity
      assert_includes diagnostic.message, "not determined"
    end
  end

  def test_each_operation_keeps_its_exact_oauth_scopes
    operations = plan("cascade").fetch("operations")

    assert_equal ["payouts.write"], operations.fetch("submitPayout").dig("schemes", 0, "scopes")
    assert_equal ["payouts.read"], operations.fetch("getPayout").dig("schemes", 0, "scopes")
  end

  # Fintrail declares `http bearer`, which says nothing about where the token
  # comes from - but the document also declares the operation that issues it.
  def test_a_bearer_scheme_is_bound_to_the_token_operation_the_document_declares
    scheme = schemes("fintrail").fetch(0)

    assert_equal "oauth2_client_credentials", scheme.fetch("kind")
    assert_equal "/oauth/token", scheme.fetch("token_path")
    assert_equal "POST", scheme.fetch("token_method")
    assert_equal "application/x-www-form-urlencoded", scheme.fetch("token_media_type")
    assert_equal "access_token", scheme.fetch("access_token_field")
    assert_equal "expires_in", scheme.fetch("expires_in_field")
    assert_equal "client_secret_post", scheme.fetch("token_client_auth_method")
  end

  def test_a_bearer_scheme_with_no_issuer_anywhere_stays_a_static_token
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Static, version: "1" }
      paths:
        /payouts:
          post:
            operationId: createPayout
            security: [{ Bearer: [] }]
            responses: { "200": { description: ok } }
      components:
        securitySchemes:
          Bearer: { type: http, scheme: bearer }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      scheme = model.mappings.fetch(:auth_plan).fetch("schemes").fetch(0)

      assert_equal "bearer", scheme.fetch("kind")
      refute scheme.key?("token_path")
    end
  end

  def test_a_grant_type_default_does_not_turn_an_endpoint_into_an_oauth_issuer
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Annotated token-like endpoint, version: "1" }
      servers: [{ url: https://api.example.test }]
      paths:
        /payouts:
          post:
            operationId: createPayout
            security: [{ Bearer: [] }]
            responses: { "200": { description: ok } }
        /maybe-token:
          post:
            operationId: annotatedEndpoint
            requestBody:
              content:
                application/x-www-form-urlencoded:
                  schema:
                    type: object
                    properties:
                      grant_type: { type: string, default: client_credentials }
            responses:
              "200":
                description: ok
                content:
                  application/json:
                    schema:
                      type: object
                      properties:
                        access_token: { type: string }
      components:
        securitySchemes:
          Bearer: { type: http, scheme: bearer }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      scheme = model.mappings.fetch(:auth_plan).fetch("schemes").fetch(0)

      assert_equal "bearer", scheme.fetch("kind")
      refute scheme.key?("token_path")
    end
  end

  def test_empty_required_scope_does_not_expand_to_every_advertised_scope
    document = <<~YAML
      openapi: 3.0.3
      info: { title: LeastPrivilege, version: "1" }
      paths:
        /payouts:
          post:
            operationId: createPayout
            security: [{ OAuth: [] }]
            responses: { "200": { description: ok } }
      components:
        securitySchemes:
          OAuth:
            type: oauth2
            flows:
              clientCredentials:
                tokenUrl: https://auth.example/token
                scopes: { read: Read, write: Write, admin: Admin }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      assert_empty model.mappings.fetch(:auth_plan).fetch("schemes").fetch(0).fetch("scopes")
    end
  end

  # --- alternatives ------------------------------------------------------

  def test_alternatives_are_all_recorded_and_one_is_chosen_with_a_diagnostic
    model = AnalysisFixtures.model("yookassa")

    assert_equal [["BasicAuth"], ["OAuth2"]], model.mappings.fetch(:auth_plan).fetch("alternatives")
    diagnostic = diagnostics_for(model, "AUTH-ALTERNATIVE-001").first
    refute_nil diagnostic, "the choice between alternatives must be reported"
    assert_equal ["BasicAuth"], diagnostic.details.fetch(:selected)
  end

  # Adyen offers the same credential three ways: in the query string, as basic
  # credentials and in a header. A query string credential is logged by every
  # proxy on the way, so the header alternative wins - and the order that
  # decided it is written into the diagnostic.
  def test_a_header_credential_outranks_the_same_credential_in_a_query_string
    model = AnalysisFixtures.model("adyen_transfer")
    plan = model.mappings.fetch(:auth_plan)

    assert_equal [["clientKey"], ["BasicAuth"], ["ApiKeyAuth"]], plan.fetch("alternatives")
    assert_equal "ApiKeyAuth", plan.fetch("schemes").fetch(0).fetch("name")
    assert_equal "X-API-Key", plan.fetch("schemes").fetch(0).fetch("parameter_name")
    assert_includes diagnostics_for(model, "AUTH-ALTERNATIVE-001").first.details.fetch(:order), "query string"
  end

  def test_the_choice_between_equally_ranked_alternatives_is_declaration_order
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Twins, version: "1" }
      security:
        - Second: []
        - First: []
      paths:
        /payouts:
          post:
            operationId: createPayout
            responses: { "200": { description: ok } }
      components:
        securitySchemes:
          First: { type: apiKey, in: header, name: X-First }
          Second: { type: apiKey, in: header, name: X-Second }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      assert_equal "Second", model.mappings.fetch(:auth_plan).fetch("schemes").fetch(0).fetch("name")
    end
  end

  def test_an_explicit_anonymous_alternative_is_preserved_and_selected
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Optional, version: "1" }
      security: [{}, { Key: [] }]
      paths:
        /payouts:
          post:
            operationId: createPayout
            responses: { "200": { description: ok } }
      components:
        securitySchemes:
          Key: { type: apiKey, in: header, name: X-Key }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      auth = model.mappings.fetch(:auth_plan)

      assert auth.fetch("anonymous")
      assert_empty auth.fetch("schemes")
      assert_equal [["anonymous"], ["Key"]], auth.fetch("alternatives")
    end
  end

  # --- conjunction -------------------------------------------------------

  def test_schemes_required_together_are_all_kept
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Both, version: "1" }
      security:
        - Merchant: []
          Terminal: []
      paths:
        /payouts:
          post:
            operationId: createPayout
            responses: { "200": { description: ok } }
      components:
        securitySchemes:
          Merchant: { type: apiKey, in: header, name: X-Merchant-Id }
          Terminal: { type: apiKey, in: header, name: X-Terminal-Id }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      names = model.mappings.fetch(:auth_plan).fetch("schemes").map { |scheme| scheme.fetch("parameter_name") }

      assert_equal ["X-Merchant-Id", "X-Terminal-Id"], names.sort
    end
  end

  def test_mixed_conjunction_is_independent_of_scheme_declaration_order
    plans = %w[Key OAuth OAuth Key].each_slice(2).map do |first, second|
      source = <<~YAML
        openapi: 3.0.3
        info: { title: Mixed, version: "1" }
        paths:
          /payouts:
            post:
              operationId: createPayout
              security:
                - #{first}: #{first == "OAuth" ? "[payouts.write]" : "[]"}
                  #{second}: #{second == "OAuth" ? "[payouts.write]" : "[]"}
              responses: { "200": { description: ok } }
        components:
          securitySchemes:
            Key: { type: apiKey, in: header, name: X-Api-Key }
            OAuth:
              type: oauth2
              flows:
                clientCredentials:
                  tokenUrl: https://auth.example/token
                  scopes: { payouts.write: Write payouts }
      YAML
      captured = nil
      AnalysisFixtures.analyze_source(source) do |model|
        captured = model.mappings.fetch(:auth_plan).fetch("schemes").sort_by { |scheme| scheme.fetch("name") }
      end
      captured
    end

    assert_equal plans.first, plans.last
    assert_equal %w[Key OAuth], plans.first.map { |scheme| scheme.fetch("name") }
  end

  def test_operation_security_overrides_are_selected_independently
    document = <<~YAML
      openapi: 3.0.3
      info: { title: SplitAuth, version: "1" }
      security: [{ RootKey: [] }]
      paths:
        /payouts:
          post:
            operationId: createPayout
            security: [{ CreateKey: [] }]
            requestBody:
              content:
                application/json:
                  schema:
                    type: object
                    required: [amount]
                    properties: { amount: { type: number, example: 10.25 } }
            responses:
              "201":
                description: created
                content:
                  application/json:
                    schema:
                      type: object
                      required: [id, status]
                      properties:
                        id: { type: string }
                        status: { type: string, enum: [pending] }
        /payouts/{payout_id}:
          get:
            operationId: getPayout
            security: [{ StatusKey: [] }]
            responses:
              "200":
                description: ok
                content:
                  application/json:
                    schema:
                      type: object
                      required: [id, status]
                      properties:
                        id: { type: string }
                        status: { type: string, enum: [pending] }
      components:
        securitySchemes:
          RootKey: { type: apiKey, in: header, name: X-Root }
          CreateKey: { type: apiKey, in: header, name: X-Create }
          StatusKey: { type: apiKey, in: header, name: X-Status }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      operations = model.mappings.fetch(:auth_plan).fetch("operations")

      assert_equal "X-Create", operations.fetch("createPayout").dig("schemes", 0, "parameter_name")
      assert_equal "X-Status", operations.fetch("getPayout").dig("schemes", 0, "parameter_name")
    end
  end

  def test_a_single_credential_requirement_is_preferred_over_a_conjunction
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Choice, version: "1" }
      security:
        - Merchant: []
          Terminal: []
        - Single: []
      paths:
        /payouts:
          post:
            operationId: createPayout
            responses: { "200": { description: ok } }
      components:
        securitySchemes:
          Merchant: { type: apiKey, in: header, name: X-Merchant-Id }
          Terminal: { type: apiKey, in: header, name: X-Terminal-Id }
          Single: { type: apiKey, in: header, name: X-Api-Key }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      assert_equal ["Single"], model.mappings.fetch(:auth_plan).fetch("schemes").map { |scheme| scheme.fetch("name") }
    end
  end

  # --- mutual TLS --------------------------------------------------------

  def test_mutual_tls_is_recognised_and_carries_no_header
    plan = plan_for_certgate

    kinds = plan.fetch("schemes").to_h { |scheme| [scheme.fetch("name"), scheme.fetch("kind")] }

    assert_equal({ "MutualTLS" => "mutual_tls", "MerchantHeader" => "api_key" }, kinds)
    assert_nil plan.fetch("schemes").find { |scheme| scheme.fetch("kind") == "mutual_tls" }["parameter_name"]
  end

  # --- openIdConnect -----------------------------------------------------

  # Not silently ignored: the token endpoint is in a discovery document this
  # compiler does not fetch, and that is a manual step somebody has to take.
  def test_openid_connect_is_reported_rather_than_ignored
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Oidc, version: "1" }
      security:
        - Oidc: []
      paths:
        /payouts:
          post:
            operationId: createPayout
            responses: { "200": { description: ok } }
      components:
        securitySchemes:
          Oidc:
            type: openIdConnect
            openIdConnectUrl: https://id.example/.well-known/openid-configuration
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      diagnostic = diagnostics_for(model, "AUTH-OIDC-001").first

      refute_nil diagnostic
      assert_equal :error, diagnostic.severity
      assert_includes diagnostic.message, "sends no credential"
      assert_equal "open_id_connect", model.mappings.fetch(:auth_plan).fetch("schemes").fetch(0).fetch("kind")
    end
  end

  def test_an_openid_connect_alternative_that_lost_is_still_reported
    model = certgate_model
    diagnostic = diagnostics_for(model, "AUTH-OIDC-001").first

    refute_nil diagnostic
    assert_equal :info, diagnostic.severity
    refute diagnostic.details.fetch(:selected)
  end

  # --- schemes with no lowering ------------------------------------------

  def test_an_http_scheme_with_no_lowering_is_reported_and_sends_nothing
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Digest, version: "1" }
      security:
        - Digest: []
      paths:
        /payouts:
          post:
            operationId: createPayout
            responses: { "200": { description: ok } }
      components:
        securitySchemes:
          Digest: { type: http, scheme: digest }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      diagnostic = diagnostics_for(model, "AUTH-UNSUPPORTED-001").first

      refute_nil diagnostic
      assert_equal :error, diagnostic.severity
      assert_equal "unsupported", model.mappings.fetch(:auth_plan).fetch("schemes").fetch(0).fetch("kind")
    end
  end

  # --- a signature is a second credential --------------------------------

  # SteppePay declares one security scheme, the merchant id, and then requires
  # a body signature through a plain header parameter. The signature is a
  # credential too, and it is bound only when the algorithm is stated.
  def test_a_required_signature_header_is_bound_as_a_second_credential
    signing = plan("steppepay").fetch("signed_request")

    assert_equal "X-Signature", signing.fetch("header")
    assert_equal "hmac-sha256", signing.fetch("algorithm")
    assert_equal "hex", signing.fetch("encoding")
    assert_includes signing.fetch("roles"), "create"
    assert_includes signing.fetch("roles"), "follow_up"
    assert_includes signing.fetch("roles"), "post_transfers_transfer_id_confirm"
  end

  def test_no_signature_is_bound_when_the_algorithm_is_not_stated
    document = <<~YAML
      openapi: 3.0.3
      info: { title: Vague, version: "1" }
      paths:
        /payouts:
          post:
            operationId: createPayout
            parameters:
              - name: X-Signature
                in: header
                required: true
                description: Signature of the request
                schema: { type: string }
            responses: { "200": { description: ok } }
    YAML
    AnalysisFixtures.analyze_source(document) do |model|
      refute model.mappings.fetch(:auth_plan).key?("signed_request")
    end
  end

  private

  def certgate_model
    @certgate_model ||= AnalysisFixtures.analyze(File.join(AnalysisFixtures::ROOT, "docs/specs/certgate.yaml"), "certgate")
  end

  def plan_for_certgate
    certgate_model.mappings.fetch(:auth_plan)
  end
end
