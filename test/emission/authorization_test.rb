# frozen_string_literal: true

require_relative "test_helper"

require "pay_compiler"
require_relative "../support/target_profile_fixture"

# The credential path of the generated service, exercised rather than read.
#
# Every example loads the emitted Ruby against a stub `Provider::BaseService`
# and calls the methods that put a credential on the wire, because the only
# claim worth making about authorization is that the bytes are right.
class EmissionAuthorizationTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  PROFILE_CURRENCIES = {
    "novapay" => "RUB", "yookassa" => "RUB", "fintrail" => "EUR",
    "certgate" => "EUR", "steppepay" => "KZT", "conjoin" => "USD"
  }.freeze

  class << self
    def cache
      @cache ||= {}
    end
  end

  def teardown
    reset_provider_namespace
    ENV.keys.grep(/\A(?:CERTGATE|YOOKASSA|FINTRAIL|CASCADE|STEPPEPAY|CONJOIN)_/).each { |name| ENV.delete(name) }
  end

  # --- api key ------------------------------------------------------------

  def test_an_api_key_travels_in_the_header_the_provider_named
    service = load_service("novapay", "docs/provider_api.yaml")
    with_env("NOVAPAY_API_KEY" => "key-1") do
      assert_equal({ "X-API-Key" => "key-1" }, service.send(:auth_headers))
    end
  end

  # --- http basic ---------------------------------------------------------

  # RFC 7617, not "put the environment variable after the word Basic".
  def test_http_basic_encodes_user_and_password_per_rfc_7617
    service = load_service("yookassa", "docs/specs/real/yookassa.yaml")
    with_env("YOOKASSA_USERNAME" => "54401", "YOOKASSA_PASSWORD" => "test_secret") do
      expected = "Basic #{["54401:test_secret"].pack('m0')}"

      assert_equal({ "Authorization" => expected }, service.send(:auth_headers))
    end
  end

  def test_http_basic_rejects_a_user_id_containing_a_colon
    service = load_service("yookassa", "docs/specs/real/yookassa.yaml")
    with_env("YOOKASSA_USERNAME" => "shop:1", "YOOKASSA_PASSWORD" => "secret") do
      error = assert_raises(service.class.const_get(:ConfigurationError)) { service.send(:auth_headers) }

      assert_includes error.message, "colon"
    end
  end

  def test_http_basic_falls_back_to_a_pre_encoded_credential
    service = load_service("yookassa", "docs/specs/real/yookassa.yaml")
    with_env("YOOKASSA_API_KEY" => "already-encoded") do
      assert_equal({ "Authorization" => "Basic already-encoded" }, service.send(:auth_headers))
    end
  end

  # --- oauth2 client credentials -----------------------------------------

  def test_oauth_configuration_names_the_client_id_and_secret
    source = File.read(artifacts("fintrail", "docs/specs/fintrail.yaml").fetch("fintrail_service.rb"))

    assert_includes source, 'OAUTH_CLIENT_ID_ENV = "FINTRAIL_CLIENT_ID"'
    assert_includes source, 'OAUTH_CLIENT_SECRET_ENV = "FINTRAIL_CLIENT_SECRET"'
    assert_includes source, 'OAUTH_TOKEN_PATH = "/oauth/token"'
    refute_includes source, "client_secret\" => \""
  end

  def test_a_pre_issued_token_skips_the_grant_entirely
    service = load_service("fintrail", "docs/specs/fintrail.yaml")
    service.define_singleton_method(:request_oauth_token) { raise "must not mint a token" }
    with_env("FINTRAIL_ACCESS_TOKEN" => "static-token") do
      assert_equal({ "Authorization" => "Bearer static-token" }, service.send(:auth_headers))
    end
  end

  def test_the_token_is_minted_once_and_cached_until_it_expires
    service = load_service("fintrail", "docs/specs/fintrail.yaml")
    minted = stub_token(service, lifetime: 3600)

    with_env(oauth_client_env) do
      assert_equal "Bearer token-1", service.send(:auth_headers).fetch("Authorization")
      assert_equal "Bearer token-1", service.send(:auth_headers).fetch("Authorization")
      assert_equal 1, minted.length
    end
  end

  def test_an_expired_token_is_minted_again
    service = load_service("fintrail", "docs/specs/fintrail.yaml")
    minted = stub_token(service, lifetime: -1)

    with_env(oauth_client_env) do
      service.send(:auth_headers)
      service.send(:auth_headers)

      assert_equal 2, minted.length
    end
  end

  # The safety margin is what stops a token from expiring between the cache
  # check and the provider reading the header.
  def test_the_cached_lifetime_is_shorter_than_the_declared_one
    service = load_service("fintrail", "docs/specs/fintrail.yaml")
    response = Struct.new(:code, :body).new("200", JSON.generate("access_token" => "t", "expires_in" => 3600))

    token = service.send(:decode_oauth_token, response)

    assert_operator token.fetch("expires_at"), :<, Time.now.to_i + 3600
    assert_operator token.fetch("expires_at"), :>, Time.now.to_i + 3000
  end

  def test_a_token_response_without_a_lifetime_still_expires
    service = load_service("fintrail", "docs/specs/fintrail.yaml")
    response = Struct.new(:code, :body).new("200", JSON.generate("access_token" => "t"))

    token = service.send(:decode_oauth_token, response)

    assert_operator token.fetch("expires_at"), :>, Time.now.to_i
    assert_operator token.fetch("expires_at"), :<, Time.now.to_i + 3600
  end

  def test_a_401_mints_a_new_token_and_replays_once
    service = load_service("fintrail", "docs/specs/fintrail.yaml")
    stub_token(service, lifetime: 3600)
    codes = ["401", "200"]
    attempts = 0

    with_env(oauth_client_env) do
      response = service.send(:with_reauthentication) do
        attempts += 1
        Struct.new(:code).new(codes.shift)
      end

      assert_equal 2, attempts
      assert_equal "200", response.code
    end
  end

  def test_a_second_401_is_reported_rather_than_retried_forever
    service = load_service("fintrail", "docs/specs/fintrail.yaml")
    stub_token(service, lifetime: 3600)
    attempts = 0

    with_env(oauth_client_env) do
      response = service.send(:with_reauthentication) do
        attempts += 1
        Struct.new(:code).new("401")
      end

      assert_equal 2, attempts
      assert_equal "401", response.code
    end
  end

  def test_the_token_response_must_actually_carry_a_token
    service = load_service("fintrail", "docs/specs/fintrail.yaml")
    response = Struct.new(:code, :body).new("200", JSON.generate("token_type" => "Bearer"))

    error = assert_raises(service.class.const_get(:ProviderResponseError)) { service.send(:decode_oauth_token, response) }
    assert_includes error.message, "access token"
  end

  def test_a_refused_token_endpoint_is_an_error_not_an_empty_credential
    service = load_service("fintrail", "docs/specs/fintrail.yaml")
    response = Struct.new(:code, :body).new("401", "{}")

    error = assert_raises(service.class.const_get(:ProviderResponseError)) { service.send(:decode_oauth_token, response) }
    assert_includes error.message, "401"
  end

  # --- mutual TLS ---------------------------------------------------------

  def test_mutual_tls_reads_the_certificate_and_key_from_files
    service = load_service("certgate", "docs/specs/certgate.yaml")
    Dir.mktmpdir("paycompiler-mtls") do |directory|
      key = OpenSSL::PKey::RSA.new(2048)
      certificate = self_signed(key)
      File.write(File.join(directory, "client.crt"), certificate.to_pem)
      File.write(File.join(directory, "client.key"), key.to_pem)

      with_env(
        "CERTGATE_CLIENT_CERT" => File.join(directory, "client.crt"),
        "CERTGATE_CLIENT_KEY" => File.join(directory, "client.key")
      ) do
        options = service.send(:transport_credentials, URI.parse("https://gateway.certgate.example/v1"))

        assert_equal certificate.subject.to_s, options.fetch(:cert).subject.to_s
        assert_equal key.to_pem, options.fetch(:key).to_pem
        assert_equal OpenSSL::SSL::VERIFY_PEER, options.fetch(:verify_mode)
        refute options.key?(:ca_file), "no CA bundle was configured"
      end
    end
  end

  def test_a_ca_bundle_is_passed_through_when_configured
    service = load_service("certgate", "docs/specs/certgate.yaml")
    Dir.mktmpdir("paycompiler-mtls") do |directory|
      key = OpenSSL::PKey::RSA.new(2048)
      File.write(File.join(directory, "client.crt"), self_signed(key).to_pem)
      File.write(File.join(directory, "client.key"), key.to_pem)

      with_env(
        "CERTGATE_CLIENT_CERT" => File.join(directory, "client.crt"),
        "CERTGATE_CLIENT_KEY" => File.join(directory, "client.key"),
        "CERTGATE_CA_BUNDLE" => "/etc/ssl/certs/certgate.pem"
      ) do
        options = service.send(:transport_credentials, URI.parse("https://gateway.certgate.example/v1"))

        assert_equal "/etc/ssl/certs/certgate.pem", options.fetch(:ca_file)
      end
    end
  end

  def test_a_plaintext_connection_never_carries_a_client_certificate
    service = load_service("certgate", "docs/specs/certgate.yaml")

    assert_empty service.send(:transport_credentials, URI.parse("http://localhost:9292"))
  end

  def test_the_generated_files_configure_paths_and_never_key_material
    artifacts = artifacts("certgate", "docs/specs/certgate.yaml")
    source = File.read(artifacts.fetch("certgate_service.rb"))
    guide = File.read(artifacts.fetch("INTEGRATION.md"))

    assert_includes source, 'CLIENT_CERTIFICATE_ENV = "CERTGATE_CLIENT_CERT"'
    assert_includes source, 'CLIENT_KEY_ENV = "CERTGATE_CLIENT_KEY"'
    assert_includes source, 'CLIENT_KEY_PASSWORD_ENV = "CERTGATE_CLIENT_KEY_PASSWORD"'
    assert_includes source, 'CA_BUNDLE_ENV = "CERTGATE_CA_BUNDLE"'
    assert_includes guide, "`CERTGATE_CLIENT_CERT` | yes | Path to the client certificate"
    assert_includes guide, "`CERTGATE_CLIENT_KEY` | yes | Path to the client private key"
    assert_includes guide, "`CERTGATE_CA_BUNDLE`"
    artifacts.each_value { |path| refute_includes File.read(path), "BEGIN PRIVATE KEY" }
  end

  # --- conjunction --------------------------------------------------------

  def test_every_credential_of_one_requirement_is_sent_together
    service = load_source("conjoin", conjunction_specification)
    with_env("CONJOIN_API_KEY" => "merchant-1", "CONJOIN_TERMINAL_API_KEY" => "terminal-9") do
      assert_equal(
        { "X-Merchant-Id" => "merchant-1", "X-Terminal-Id" => "terminal-9" },
        service.send(:auth_headers)
      )
    end
  end

  def test_currency_less_conjunction_gets_a_valid_runtime_money_fixture
    renderer = PayCompiler::Emission::RSpecRenderer.new(context_for("conjoin", conjunction_specification))

    assert_equal "USD", renderer.operation_attributes.fetch(:currency)
    assert_includes renderer.render, 'currency: "USD"'
  end

  # --- request signing ----------------------------------------------------

  def test_a_body_signature_is_computed_over_the_bytes_that_are_sent
    service = load_service("steppepay", "docs/specs/steppepay.yaml")
    request = {}
    body = JSON.generate("amount" => 1000)

    with_env("STEPPEPAY_REQUEST_SIGNING_SECRET" => "merchant-secret") do
      service.send(:sign_request, request, body)

      assert_equal OpenSSL::HMAC.hexdigest("SHA256", "merchant-secret", body), request.fetch("X-Signature")
    end
  end

  def test_the_signature_secret_falls_back_to_the_callback_secret
    service = load_service("steppepay", "docs/specs/steppepay.yaml")
    request = {}

    with_env("STEPPEPAY_CALLBACK_SECRET" => "shared-secret") do
      service.send(:sign_request, request, "{}")

      assert_equal OpenSSL::HMAC.hexdigest("SHA256", "shared-secret", "{}"), request.fetch("X-Signature")
    end
  end

  def test_an_unconfigured_signature_secret_fails_closed
    service = load_service("steppepay", "docs/specs/steppepay.yaml")

    assert_raises(service.class.const_get(:ConfigurationError)) { service.send(:sign_request, {}, "{}") }
  end

  # --- documentation ------------------------------------------------------

  def test_the_guide_lists_every_variable_the_credential_path_reads
    guide = File.read(artifacts("fintrail", "docs/specs/fintrail.yaml").fetch("INTEGRATION.md"))

    assert_includes guide, "`FINTRAIL_CLIENT_ID`"
    assert_includes guide, "`FINTRAIL_CLIENT_SECRET`"
    assert_includes guide, "`FINTRAIL_OAUTH_TOKEN_URL`"
    assert_includes guide, "client_credentials"
  end

  def test_a_scheme_that_cannot_be_lowered_is_explained_once
    context = context_for("oidconly", oidc_only_specification)
    notes = context.auth_notes

    assert_equal 1, notes.length
    assert_includes notes.first, "OIDCONLY_ACCESS_TOKEN"
  end

  def test_the_guide_names_the_alternatives_that_were_not_taken
    guide = File.read(artifacts("certgate", "docs/specs/certgate.yaml").fetch("INTEGRATION.md"))

    assert_includes guide, "2 alternative security requirements"
    assert_includes guide, "ConsoleOidc"
    assert_includes guide, "OpenID Connect"
  end

  private

  def context_for(provider, contents)
    directory = Dir.mktmpdir("paycompiler-auth-context")
    path = File.join(directory, "spec.yaml")
    File.binwrite(path, contents)
    profile = profile_for(provider)
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: path, provider_name: provider, profile: profile
    )
    raise "could not analyze: #{result.diagnostics.join(', ')}" unless result.compilation

    PayCompiler::Emission::Context.new(result.compilation)
  end

  def oidc_only_specification
    <<~YAML
      openapi: 3.0.3
      info: { title: OidcOnly, version: "1" }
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
  end

  def conjunction_specification
    <<~YAML
      openapi: 3.0.3
      info: { title: Conjoin, version: "1" }
      security:
        - Merchant: []
          Terminal: []
      paths:
        /payouts:
          post:
            operationId: createPayout
            requestBody:
              required: true
              content:
                application/json:
                  schema:
                    type: object
                    required: [amount]
                    properties:
                      amount: { type: integer, description: Amount in minor units }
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
                        status: { type: string, enum: [pending, completed, failed] }
      components:
        securitySchemes:
          Merchant: { type: apiKey, in: header, name: X-Merchant-Id }
          Terminal: { type: apiKey, in: header, name: X-Terminal-Id }
    YAML
  end

  def self_signed(key)
    certificate = OpenSSL::X509::Certificate.new
    certificate.version = 2
    certificate.serial = 1
    certificate.subject = OpenSSL::X509::Name.parse("/CN=paycompiler-test")
    certificate.issuer = certificate.subject
    certificate.public_key = key.public_key
    certificate.not_before = Time.now - 60
    certificate.not_after = Time.now + 3600
    certificate.sign(key, OpenSSL::Digest.new("SHA256"))
    certificate
  end

  def oauth_client_env
    {
      "FINTRAIL_BASE_URL" => "https://api.fintrail.example/v2",
      "FINTRAIL_CLIENT_ID" => "client-1",
      "FINTRAIL_CLIENT_SECRET" => "secret-1"
    }
  end

  # Replaces the HTTP round trip, not the caching around it: what is under test
  # is when a token is minted, not how it is fetched.
  def stub_token(service, lifetime:)
    minted = []
    service.define_singleton_method(:request_oauth_token) do
      minted << true
      { "value" => "token-#{minted.length}", "expires_at" => Time.now.to_i + lifetime }
    end
    service.class.reset_oauth_token!
    minted
  end

  def with_env(values)
    previous = values.keys.to_h { |name| [name, ENV[name]] }
    values.each { |name, value| ENV[name] = value }
    yield
  ensure
    previous.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  def load_service(provider, relative_path)
    load_artifacts(artifacts(provider, relative_path), provider)
  end

  def load_source(provider, contents)
    written = self.class.cache["source:#{provider}"] ||= begin
      directory = Dir.mktmpdir("paycompiler-auth-source")
      path = File.join(directory, "spec.yaml")
      File.binwrite(path, contents)
      compile(provider, path)
    end
    load_artifacts(written, provider)
  end

  def artifacts(provider, relative_path)
    self.class.cache[provider] ||= compile(provider, File.join(ROOT, relative_path))
  end

  def compile(provider, spec_path)
    profile = profile_for(provider)
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: spec_path, provider_name: provider, profile: profile
    )
    raise "could not analyze #{spec_path}: #{result.diagnostics.join(', ')}" unless result.compilation

    directory = Dir.mktmpdir("paycompiler-auth")
    context = PayCompiler::Emission::Context.new(result.compilation)
    artifacts = {
      context.service_filename => PayCompiler::Emission::RubyServiceRenderer.new(context).render.content,
      "INTEGRATION.md" => PayCompiler::Emission::DocumentationRenderer.new(context).render
    }
    artifacts.to_h do |name, content|
      path = File.join(directory, name)
      File.binwrite(path, content)
      [name, path]
    end
  end

  def profile_for(provider)
    TargetProfileFixture.for_currency(PROFILE_CURRENCIES.fetch(provider, "RUB"))
  end

  def load_artifacts(written, provider)
    reset_provider_namespace
    namespace = Class.new
    namespace.const_set(:BaseService, Class.new(EmissionContractBaseService))
    Object.const_set(:Provider, namespace)
    load written.fetch("#{provider}_service.rb")
    Provider.const_get("#{PayCompiler::Emission::Support.class_name(provider)}Service").new
  end

  def reset_provider_namespace
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
  end
end
