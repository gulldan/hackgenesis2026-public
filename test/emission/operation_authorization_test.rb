# frozen_string_literal: true

require_relative "test_helper"
require_relative "../support/target_profile_fixture"

require "pay_compiler"

class OperationAuthorizationEmissionTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  PROVIDER_CURRENCIES = {
    "cascade" => "USD",
    "certgate" => "EUR",
    "fintrail" => "EUR",
    "yookassa" => "RUB"
  }.freeze

  def teardown
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    ENV.keys.grep(/\A(?:CASCADE|YOOKASSA)_/).each { |name| ENV.delete(name) }
  end

  def test_create_and_status_use_their_own_oauth_scope_sets
    context, service = service_for("cascade", "docs/specs/cascade.yaml")

    assert_equal ["payouts.write"], context.oauth_for(:create).fetch("scopes")
    assert_equal ["payouts.read"], context.oauth_for(:status).fetch("scopes")

    with_env("CASCADE_CLIENT_ID" => "client", "CASCADE_CLIENT_SECRET" => "secret") do
      refute_equal service.send(:oauth_cache_key, :create), service.send(:oauth_cache_key, :status)
    end
  end

  def test_oauth_cache_and_token_request_are_isolated_by_operation_scope
    _context, service = service_for("cascade", "docs/specs/cascade.yaml")
    requests = []
    transport_roles = []
    http = Object.new
    http.define_singleton_method(:request) do |request, &stream|
      requests << request
      response = Struct.new(:code, :body) do
        def [](name)
          nil
        end

        def each_header
          {}.each
        end

        def read_body
          yield body
        end
      end.new("200", JSON.generate("access_token" => "token-#{requests.length}", "expires_in" => 600))
      stream ? stream.call(response) : response
    end
    service.define_singleton_method(:start_http) do |_uri, auth_role: nil, &block|
      transport_roles << auth_role
      block.call(http)
    end

    with_env("CASCADE_CLIENT_ID" => "client", "CASCADE_CLIENT_SECRET" => "secret") do
      assert_equal "token-1", service.send(:access_token, :create)
      assert_equal "token-1", service.send(:access_token, :create)
      assert_equal "token-2", service.send(:access_token, :status)
    end

    assert_equal [nil, nil], transport_roles
    assert_equal %w[payouts.write payouts.read], requests.map { |request| URI.decode_www_form(request.body).to_h.fetch("scope") }
  end

  def test_resource_headers_are_exactly_the_credential_headers_lowered_to_mir
    context, service, compilation = service_for("cascade", "docs/specs/cascade.yaml", compilation: true)
    ENV["CASCADE_ACCESS_TOKEN"] = "token"

    %i[create status].each do |role|
      procedure = role == :create ? :create_request : :fetch_status
      request = compilation.mir.procedure(procedure).instructions.find { |item| item.opcode == :http_request }
      expected = request.arguments.fetch(:headers).select { |_name, value| value.to_s.start_with?("$credential.") }.keys

      assert_equal expected.sort, service.send(:auth_headers, role).keys.sort
      assert_equal context.auth_credentials_for(role).filter_map { |item| item["header"] }.sort, expected.sort
    end
  end

  def test_oauth_client_secret_basic_never_places_the_secret_in_the_body
    _context, service = service_for("cascade", "docs/specs/cascade.yaml")
    request = Net::HTTP::Post.new(URI("https://auth.example/token"))
    form = {}

    with_env("CASCADE_CLIENT_ID" => "client", "CASCADE_CLIENT_SECRET" => "secret") do
      service.send(:bind_oauth_client!, request, form, service.send(:oauth_config, :create))
    end

    assert_equal "Basic #{["client:secret"].pack('m0')}", request["Authorization"]
    refute form.key?("client_id")
    refute form.key?("client_secret")
  end

  def test_oauth_client_secret_post_is_used_when_the_token_operation_requires_it
    _context, service = service_for("fintrail", "docs/specs/fintrail.yaml")
    request = Net::HTTP::Post.new(URI("https://auth.example/token"))
    form = {}

    with_env("FINTRAIL_CLIENT_ID" => "client", "FINTRAIL_CLIENT_SECRET" => "secret") do
      service.send(:bind_oauth_client!, request, form, service.send(:oauth_config, :create))
    end

    assert_nil request["Authorization"]
    assert_equal({ "client_id" => "client", "client_secret" => "secret" }, form)
  end

  def test_returned_token_type_is_used_and_validated
    _context, service = service_for("cascade", "docs/specs/cascade.yaml")
    response = Struct.new(:code, :body).new(
      "200",
      JSON.generate("access_token" => "token", "token_type" => "DPoP", "expires_in" => 120)
    )

    record = service.send(:decode_oauth_token_for, response, :create)

    assert_equal "DPoP", record.fetch("type")
  end

  def test_basic_auth_rejects_a_partial_pair
    _context, service = service_for("yookassa", "docs/specs/real/yookassa.yaml")

    with_env("YOOKASSA_USERNAME" => "merchant") do
      error = assert_raises(service.class.const_get(:ConfigurationError)) { service.send(:auth_headers, :create) }

      assert_includes error.message, "both username and password"
    end
  end

  def test_empty_and_overriding_credentials_are_rejected
    _context, service = service_for("cascade", "docs/specs/cascade.yaml")

    with_env("CASCADE_ACCESS_TOKEN" => "") do
      assert_raises(service.class.const_get(:ConfigurationError)) { service.send(:auth_headers, :create) }
    end

    with_env("CASCADE_BASE_URL" => "https://api.cascade.example", "CASCADE_ACCESS_TOKEN" => "token") do
      error = assert_raises(service.class.const_get(:ConfigurationError)) do
        service.send(:perform_request, "GET", "/payouts", headers: { "authorization" => "other" })
      end
      assert_includes error.message, "override compiled credentials"
    end
  end

  def test_emitted_operation_authorization_plan_is_deeply_frozen
    context, service = service_for("cascade", "docs/specs/cascade.yaml")
    plans = service.class.const_get(:AUTH_PLANS)
    credentials = plans.fetch(context.operation_auth_roles.fetch("create")).fetch("credentials")

    assert plans.frozen?
    assert credentials.frozen?
    assert credentials.fetch(0).frozen?
    assert_raises(FrozenError) { credentials.fetch(0)["env"] = "OVERRIDE" }
  end

  def test_unscoped_https_helpers_do_not_present_a_resource_client_certificate
    _context, service = service_for("certgate", "docs/specs/certgate.yaml")

    options = service.send(:transport_credentials, URI("https://auth.example/token"), nil)

    assert_equal({ verify_mode: OpenSSL::SSL::VERIFY_PEER }, options)
  end

  def test_provider_identifier_is_derived_from_the_status_path_parameter
    context, = service_for("certgate", "docs/specs/certgate.yaml")

    assert_equal "settlement_id", context.response_provider_id_path(context.create_operation)
  end

  def test_plaintext_requires_an_explicit_loopback_test_switch
    _context, service = service_for("cascade", "docs/specs/cascade.yaml")
    ENV["CASCADE_BASE_URL"] = "http://127.0.0.1:9292"

    assert_raises(service.class.const_get(:ConfigurationError)) do
      service.send(:build_uri, "/payouts", auth_role: :create)
    end
    ENV["CASCADE_ALLOW_INSECURE_LOOPBACK"] = "1"
    assert_equal "http", service.send(:build_uri, "/payouts", auth_role: :create).scheme

    ENV["CASCADE_BASE_URL"] = "http://provider.example"
    assert_raises(service.class.const_get(:ConfigurationError)) do
      service.send(:build_uri, "/payouts", auth_role: :create)
    end
  end

  def test_oauth_override_is_pinned_to_the_compiled_absolute_token_origin
    context, service = service_for("cascade", "docs/specs/cascade.yaml")
    config = context.oauth_for(:create)

    assert_equal "https://auth.cascade.example", config.fetch("token_origin")
    with_env("CASCADE_OAUTH_TOKEN_URL" => "https://attacker.example/oauth2/token") do
      error = assert_raises(service.class.const_get(:ConfigurationError)) do
        service.send(:oauth_token_uri_for, :create)
      end
      assert_includes error.message, "compiled origin"
    end
    with_env("CASCADE_OAUTH_TOKEN_URL" => "https://AUTH.CASCADE.EXAMPLE:443/rotated/token") do
      assert_equal "/rotated/token", service.send(:oauth_token_uri_for, :create).path
    end
  end

  def test_plaintext_oauth_is_limited_to_explicit_loopback_test_mode
    _context, service = service_for("cascade", "docs/specs/cascade.yaml")

    with_env("CASCADE_OAUTH_TOKEN_URL" => "http://127.0.0.1:9292/token") do
      assert_raises(service.class.const_get(:ConfigurationError)) do
        service.send(:oauth_token_uri_for, :create)
      end
    end
    with_env(
      "CASCADE_OAUTH_TOKEN_URL" => "http://127.0.0.1:9292/token",
      "CASCADE_ALLOW_INSECURE_LOOPBACK" => "1"
    ) do
      assert_equal "http://127.0.0.1:9292/token", service.send(:oauth_token_uri_for, :create).to_s
    end
    with_env(
      "CASCADE_OAUTH_TOKEN_URL" => "http://auth.cascade.example/token",
      "CASCADE_ALLOW_INSECURE_LOOPBACK" => "1"
    ) do
      assert_raises(service.class.const_get(:ConfigurationError)) do
        service.send(:oauth_token_uri_for, :create)
      end
    end
  end

  def test_callback_jwks_path_uses_the_same_provider_origin_gate
    context, service = service_for("fintrail", "docs/specs/fintrail.yaml")
    refute_nil context.callback_jwks_path

    with_env("FINTRAIL_BASE_URL" => "http://127.0.0.1:9292") do
      assert_raises(service.class.const_get(:ConfigurationError)) do
        service.send(:build_uri, context.callback_jwks_path)
      end
    end
    with_env(
      "FINTRAIL_BASE_URL" => "http://127.0.0.1:9292",
      "FINTRAIL_ALLOW_INSECURE_LOOPBACK" => "1"
    ) do
      assert_equal "http", service.send(:build_uri, context.callback_jwks_path).scheme
    end
    with_env(
      "FINTRAIL_BASE_URL" => "http://keys.fintrail.example",
      "FINTRAIL_ALLOW_INSECURE_LOOPBACK" => "1"
    ) do
      assert_raises(service.class.const_get(:ConfigurationError)) do
        service.send(:build_uri, context.callback_jwks_path)
      end
    end
  end

  def test_named_path_bindings_are_encoded_independently
    _context, service = service_for("cascade", "docs/specs/cascade.yaml")

    path = service.send(
      :interpolate_path,
      "/accounts/{account}/payouts/{payout_id}",
      { "account" => "merchant/eu", "payout_id" => "po 1" }
    )

    assert_equal "/accounts/merchant%2Feu/payouts/po%201", path
  end

  def test_guide_documents_each_operations_exact_authorization_plan
    context, = service_for("cascade", "docs/specs/cascade.yaml")
    guide = PayCompiler::Emission::DocumentationRenderer.new(context).render

    assert_includes guide, "`submitPayout` (create)"
    assert_includes guide, "Required scopes: `payouts.write`"
    assert_includes guide, "`getPayout` (status)"
    assert_includes guide, "Required scopes: `payouts.read`"
    assert_includes guide, "via `client_secret_basic`"
    assert_includes guide, "`CASCADE_ALLOW_INSECURE_LOOPBACK`"
  end

  private

  def service_for(provider, relative_path, compilation: false)
    profile = provider_compatible_profile(provider)
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: File.join(ROOT, relative_path), provider_name: provider, profile: profile
    )
    raise "lowering failed" unless result.compilation

    context = PayCompiler::Emission::Context.new(result.compilation)
    source = PayCompiler::Emission::RubyServiceRenderer.new(context).render.content
    namespace = Module.new
    namespace.const_set(:BaseService, Class.new(EmissionContractBaseService))
    Object.const_set(:Provider, namespace)
    eval(source, TOPLEVEL_BINDING, "generated-#{provider}.rb")
    service = Provider.const_get("#{PayCompiler::Emission::Support.class_name(provider)}Service").new
    compilation ? [context, service, result.compilation] : [context, service]
  end

  def provider_compatible_profile(provider)
    TargetProfileFixture.for_currency(PROVIDER_CURRENCIES.fetch(provider))
  end

  def with_env(values)
    previous = values.to_h { |name, _value| [name, ENV[name]] }
    values.each { |name, value| ENV[name] = value }
    yield
  ensure
    previous.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end
end
