# frozen_string_literal: true

require_relative "test_helper"

class ConformanceHarnessRendererTest < Minitest::Test
  DRIVER = <<~'RUBY'
    # frozen_string_literal: true

    require "json"
    require "socket"
    require_relative "platform_contract"
    require File.expand_path("../novapay_service.rb", __dir__)

    report = {}
    report["service_inherits_base_service"] = Provider::NovapayService.ancestors.include?(Provider::BaseService)
    report["errors"] = [Provider::RateLimitError, Provider::UnauthorizedError].map { |klass| klass.ancestors.include?(Provider::Error) }
    report["false_result_value"] = Provider::Result.succeeded(enabled: false)[:enabled]

    operation = Provider::Operation.new
    report["operation"] = {
      "id" => operation.id,
      "amount_class" => operation.amount.class.name,
      "amount" => operation.amount.to_s("F"),
      "currency" => operation.currency,
      "payout_requisite" => operation.payout_requisite,
      "provider_operation_id" => operation.provider_operation_id
    }

    service = Provider::NovapayService.new
    report["check_conditions"] = service.check_conditions(operation).ok?
    report["check_conditions_response_shape"] = service.check_conditions(operation).respond_to?(:failed?)
    recovery = service.send(:failure, :service_unavailable, "provider.unknown_outcome", retry_policy: "never")
    report["failure_metadata"] = recovery[:retry_policy]

    # The generated service maps the platform operation onto the provider body
    # entirely through the harness double.
    report["payload"] = service.send(:build_request_payload, operation)

    Provider.configure(base_url: "http://example.test", api_key: "key-1", callback_secret: "secret-1")
    report["env"] = {
      "NOVAPAY_BASE_URL" => ENV["NOVAPAY_BASE_URL"],
      "NOVAPAY_API_KEY" => ENV["NOVAPAY_API_KEY"],
      "NOVAPAY_CALLBACK_SECRET" => ENV["NOVAPAY_CALLBACK_SECRET"]
    }
    report["with_api_key"] = Provider.with_api_key("temporary") { ENV["NOVAPAY_API_KEY"] }
    report["api_key_restored"] = ENV["NOVAPAY_API_KEY"]

    listener = TCPServer.new("127.0.0.1", 0)
    Thread.new do
      socket = listener.accept
      socket.gets while socket.gets.to_s.chomp != ""
      body = '{"pong":true}'
      socket.write("HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
      socket.close
    end
    response = service.send(:client).post("http://127.0.0.1:#{listener.addr[1]}/ping", json: { "ping" => true }, headers: { "X-Test" => "1" })
    report["client"] = { "status" => response.status, "body" => response.body }
    listener.close

    puts JSON.generate(report)
  RUBY

  def test_generated_harness_is_valid_ruby_for_every_specification
    ConformanceFixture::SPECS.each_key do |provider|
      source = ConformanceFixture.harness(provider)
      assert Ripper.sexp(source), "generated harness for #{provider} failed Ripper validation"
      assert_match(/\A# frozen_string_literal: true\n/, source)
    end
  end

  def test_rendering_is_deterministic
    ConformanceFixture::SPECS.each_key do |provider|
      first = PayCompiler::Conformance::HarnessRenderer.new(ConformanceFixture.context(provider)).render
      second = PayCompiler::Conformance::HarnessRenderer.new(ConformanceFixture.context(provider)).render
      assert_equal first, second, "harness for #{provider} is not deterministic"
    end
  end

  def test_contract_surface_matches_the_target_profile
    source = ConformanceFixture.harness("novapay")
    %w[
      class\ BaseService
      def\ check_conditions(operation,\ request_method\ =\ "create")
      def\ create_request(operation,\ request_method\ =\ "create")
      def\ fetch_status(operation)
      def\ process_callback(payload)
      def\ success(payload\ =\ nil)
      def\ failure(status,\ message,\ details\ =\ {})
      def\ approve_operation(provider_operation_id)
      def\ reject_operation(provider_operation_id,\ reason\ =\ nil)
      def\ client
    ].each { |signature| assert_includes source, signature.tr("\\", "") }

    assert_includes source, "class RateLimitError < Error"
    assert_includes source, "class UnauthorizedError < Error"
    assert_includes source, "def post(url, json: nil, headers: {})"
    assert_includes source, "def get(url, headers: {})"
  end

  def test_sample_values_are_inverted_from_the_provider_example
    novapay = ConformanceFixture.harness("novapay")
    assert_includes novapay, 'SAMPLE_OPERATION_ID = "op_abc123"'
    assert_includes novapay, 'SAMPLE_AMOUNT = BigDecimal("15000.0")'
    assert_includes novapay, 'SAMPLE_CURRENCY = "RUB"'
    assert_includes novapay, '"sbp" => {'
    assert_includes novapay, 'MINIMUM_AMOUNT = BigDecimal("1000.0")'
    assert_includes novapay, 'ENV_AUTH_VALUE = "NOVAPAY_API_KEY"'

    fintrail = ConformanceFixture.harness("fintrail")
    assert_includes fintrail, 'ENV_AUTH_VALUE = "FINTRAIL_ACCESS_TOKEN"'
    assert_includes fintrail, 'SAMPLE_OPERATION_ID = "op_abc123"'
    assert_includes fintrail, 'SAMPLE_CURRENCY = "EUR"'
    # Fintrail has no declared minimum, so no synthetic threshold is invented.
    assert_includes fintrail, "MINIMUM_AMOUNT = nil"
    assert_includes fintrail, "BELOW_MINIMUM_AMOUNT = nil"

    cascade = ConformanceFixture.harness("cascade")
    assert_includes cascade, 'ENV_BASE_URL = "CASCADE_BASE_URL"'
    assert_includes cascade, 'ENV_ALLOW_INSECURE_LOOPBACK = "CASCADE_ALLOW_INSECURE_LOOPBACK"'
    assert_includes cascade, 'ENV_AUTH_VALUES = ["CASCADE_ACCESS_TOKEN"].freeze'
    assert_includes cascade, 'ENV[ENV_ALLOW_INSECURE_LOOPBACK] = "1"'
    assert_includes cascade, "ENV.delete(ENV_ALLOW_INSECURE_LOOPBACK)"
    refute_includes cascade, "NOVAPAY"
  end

  def test_generated_service_loads_and_runs_against_the_harness_unchanged
    report = ConformanceFixture.drive("novapay", DRIVER)

    assert report["service_inherits_base_service"]
    assert_equal [true, true], report["errors"]
    refute report["false_result_value"]
    assert report["check_conditions"]
    assert report["check_conditions_response_shape"]
    assert_equal "never", report["failure_metadata"]

    assert_equal "op_abc123", report.dig("operation", "id")
    assert_equal "BigDecimal", report.dig("operation", "amount_class")
    assert_equal "15000.0", report.dig("operation", "amount")
    assert_equal "RUB", report.dig("operation", "currency")
    assert_equal "70000000000", report.dig("operation", "payout_requisite", "sbp", "phone")
    assert_nil report.dig("operation", "provider_operation_id")

    # Money is scaled to minor units and the requisite is flattened with its tag.
    assert_equal 1_500_000, report.dig("payload", "amount")
    assert_equal "op_abc123", report.dig("payload", "external_id")
    assert_equal "sbp", report.dig("payload", "recipient", "type")

    assert_equal "http://example.test", report.dig("env", "NOVAPAY_BASE_URL")
    assert_equal "key-1", report.dig("env", "NOVAPAY_API_KEY")
    assert_equal "secret-1", report.dig("env", "NOVAPAY_CALLBACK_SECRET")
    assert_equal "temporary", report["with_api_key"]
    assert_equal "key-1", report["api_key_restored"]

    assert_equal 201, report.dig("client", "status")
    assert_equal({ "pong" => true }, report.dig("client", "body"))
  end

  # The case owner says the platform changes an operation's status through its
  # own approve/reject helpers. Our seam onto them is one hook whose name is a
  # platform fact, so the profile owns it and both the generated service and
  # the harness it must load against have to follow a rename.
  def test_the_transition_hook_name_follows_the_target_profile
    data = YAML.safe_load(
      File.binread(TargetProfileFixture::PROFILE_PATH),
      permitted_classes: [], permitted_symbols: [], aliases: false
    )
    data.fetch("contract").fetch("callback_transition")["method"] = "commit_provider_outcome"
    data.fetch("contract").fetch("callback_transition")["helpers"] = { "approve" => "settle_operation", "reject" => "decline_operation" }
    profile = PayCompiler::Domain::TargetProfile.new(path: TargetProfileFixture::PROFILE_PATH, data: data)
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: File.join(ConformanceFixture::ROOT, "docs/provider_api.yaml"),
      provider_name: "novapay", profile: profile, optimize: false
    )
    raise result.diagnostics.join("\n") unless result.compilation

    context = PayCompiler::Emission::Context.new(result.compilation)
    harness = PayCompiler::Conformance::HarnessRenderer.new(context).render
    service = PayCompiler::Emission::RubyServiceRenderer.new(context).render.content

    # The harness is the platform as the case owner describes it: the status
    # helpers, and no atomic hook, so the canonical path is what gets exercised.
    assert_includes harness, "def settle_operation("
    assert_includes harness, "def decline_operation("
    refute_includes harness, "approve_operation"
    refute_includes harness, "commit_provider_outcome"
    refute_includes harness, "apply_provider_transition"
    assert_includes service, "result = commit_provider_outcome(**arguments)"
    assert_includes service, 'when "approved" then settle_operation(provider_id)'
    assert_includes service, 'when "rejected" then decline_operation(provider_id, reason)'
    guide = PayCompiler::Emission::DocumentationRenderer.new(context).render
    assert_includes guide, "commit_provider_outcome"
    assert_includes guide, "settle_operation"
  end

  # Stripe declares `currency` as a bare string with no example, so the schema
  # example is the word "example". That is not a currency, and building the
  # sample operation from it failed every scenario before the provider was
  # even reached. The money contract's currency is taken instead; a real code
  # from the document is still preferred, upcased for the platform side.
  def test_sample_currency_ignores_a_synthesized_placeholder
    assert_equal "USD", sample_currency_for("example")
    assert_equal "USD", sample_currency_for(nil)
    assert_equal "EUR", sample_currency_for("eur")
  end

  private

  def sample_currency_for(example)
    property = { "type" => "string" }
    property["example"] = example unless example.nil?
    operation = Struct.new(:request_schema).new(
      { "type" => "object", "properties" => { "amount" => { "type" => "integer", "example" => 100 }, "currency" => property } }
    )
    mapping = Struct.new(:source, :target)
    context = Struct.new(:create_operation, :field_mappings, :fixture_currency, :minimum_amount, :money_scale).new(
      operation, [mapping.new("currency", "currency"), mapping.new("amount", "amount")], "USD", nil, "100"
    )

    PayCompiler::Conformance::Harness::SampleData.new(context: context, registry: {}).sample_currency
  end
end
