# frozen_string_literal: true

require "psych"

require_relative "test_helper"

class ConformanceMockServerRendererTest < Minitest::Test
  DRIVER = <<~'RUBY'
    # frozen_string_literal: true

    require "json"
    require_relative "platform_contract"
    require_relative "mock_provider"

    payload = JSON.parse(ARGV.fetch(0))
    server = NovapayMock::Server.new(host: "127.0.0.1", port: 0, api_key: "conformance-key", callback_secret: "conformance-secret").start
    client = Provider::HttpClient.new
    headers = { "X-API-Key" => "conformance-key", "Idempotency-Key" => "idem-1" }
    report = {}

    def record(report, name, response)
      report[name] = { "status" => response.status, "body" => response.body }
    end

    begin
      record(report, "unauthorized", client.post("#{server.base_url}/payouts", json: payload, headers: { "X-API-Key" => "wrong" }))
      record(report, "created", client.post("#{server.base_url}/payouts", json: payload, headers: headers))
      record(report, "replay", client.post("#{server.base_url}/payouts", json: payload, headers: headers))

      broken = payload.merge("amount" => 1, "recipient" => payload.fetch("recipient").merge("phone" => "not-a-phone"))
      record(report, "invalid", client.post("#{server.base_url}/payouts", json: broken, headers: headers.merge("Idempotency-Key" => "idem-2")))
      record(report, "empty", client.post("#{server.base_url}/payouts", json: {}, headers: headers.merge("Idempotency-Key" => "idem-3")))
      record(report, "malformed", client.post("#{server.base_url}/payouts", json: "{mock-parser-leak-canary", headers: headers))

      identifier = report.dig("created", "body", "id")
      record(report, "advanced", client.post("#{server.base_url}/__advance", json: { "id" => identifier, "status" => "processing" }))
      record(report, "fetched", client.get("#{server.base_url}/payouts/#{identifier}", headers: headers))
      record(report, "unknown", client.get("#{server.base_url}/payouts/no-such-id", headers: headers))
      record(report, "cancelled", client.post("#{server.base_url}/payouts/#{identifier}/cancel", headers: headers))
    ensure
      server.stop
    end

    puts JSON.generate(report)
  RUBY

  # The seed endpoint is what lets a specification with no create operation be
  # exercised at all: it puts a resource into the store directly, rendered
  # through the same response schema the status route serves.
  SEED_DRIVER = <<~'RUBY'
    # frozen_string_literal: true

    require "json"
    require_relative "platform_contract"
    require_relative "mock_provider"

    server = NovapayMock::Server.new(host: "127.0.0.1", port: 0, api_key: "conformance-key", callback_secret: "conformance-secret").start
    client = Provider::HttpClient.new
    headers = { "X-API-Key" => "conformance-key" }
    report = {}

    def record(report, name, response)
      report[name] = { "status" => response.status, "body" => response.body }
    end

    begin
      record(report, "seeded", client.post("#{server.base_url}/__seed", json: { "id" => "np_seed0001", "state" => "processing" }))
      record(report, "fetched", client.get("#{server.base_url}/payouts/np_seed0001", headers: headers))
      record(report, "records", client.get("#{server.base_url}/__records"))
      record(report, "advanced", client.post("#{server.base_url}/__advance", json: { "id" => "np_seed0001", "status" => "completed" }))
      record(report, "reconciled", client.get("#{server.base_url}/payouts/np_seed0001", headers: headers))
      record(report, "unknown_state", client.post("#{server.base_url}/__seed", json: { "id" => "np_seed0002", "state" => "no-such-state" }))
      record(report, "generated_id", client.post("#{server.base_url}/__seed", json: {}))
    ensure
      server.stop
    end

    puts JSON.generate(report)
  RUBY

  def test_generated_mock_is_valid_ruby_for_every_specification
    ConformanceFixture::SPECS.each_key do |provider|
      source = ConformanceFixture.mock_server(provider)
      assert Ripper.sexp(source), "generated mock for #{provider} failed Ripper validation"
      assert_match(/\A# frozen_string_literal: true\n/, source)
    end
  end

  def test_rendering_is_deterministic
    ConformanceFixture::SPECS.each_key do |provider|
      first = PayCompiler::Conformance::MockServerRenderer.new(ConformanceFixture.context(provider)).render
      second = PayCompiler::Conformance::MockServerRenderer.new(ConformanceFixture.context(provider)).render
      assert_equal first, second, "mock for #{provider} is not deterministic"
    end
  end

  def test_every_constant_comes_from_the_specification
    novapay = ConformanceFixture.mock_server("novapay")
    assert_includes novapay, 'AUTH_HEADER = "X-API-Key"'
    assert_includes novapay, 'SIGNATURE_HEADER = "X-NovaPay-Signature"'
    assert_includes novapay, 'IDEMPOTENCY_HEADER = "Idempotency-Key"'
    assert_includes novapay, "REPLAY_CODE = 409"
    assert_includes novapay, "VALIDATION_CODE = 422"
    assert_includes novapay, 'STATE_SEQUENCE = ["pending", "processing", "completed"]'
    assert_includes novapay, 'ERROR_CODE_PATH = "error.code"'
    assert_includes novapay, '"path" => "/payouts/{payout_id}/cancel"'
    assert_includes novapay, '"minimum" => 100000'

    fintrail = ConformanceFixture.mock_server("fintrail")
    assert_includes fintrail, 'AUTH_HEADER = "Authorization"'
    assert_includes fintrail, 'AUTH_SCHEME = "Bearer"'
    assert_includes fintrail, 'AUTH_ENV = "FINTRAIL_ACCESS_TOKEN"'
    assert_includes fintrail, 'SIGNATURE_HEADER = "Fintrail-Signature"'
    assert_includes fintrail, 'ERROR_STATUS_PATH = "status"'
    assert_includes fintrail, '"path" => "/deposits"'
    refute_includes fintrail, "X-API-Key"
    refute_includes fintrail, "/payouts"

    cascade = ConformanceFixture.mock_server("cascade")
    assert_includes cascade, 'AUTH_SCHEME = "Bearer"'
    assert_includes cascade, '"path" => "/v3/payouts"'
    assert_includes cascade, 'ERROR_CODE_PATH = "error_code"'
    refute_includes cascade, "X-API-Key"
    refute_includes cascade, "NovaPay"
  end

  def test_inbound_operations_are_not_served_as_routes
    novapay = ConformanceFixture.mock_server("novapay")
    refute_includes novapay, '"path" => "/webhooks/payout"'
    assert_includes novapay, 'CALLBACK_EVENT_PATH = "event"'

    cascade = ConformanceFixture.mock_server("cascade")
    refute_includes cascade, "callback://"
  end

  def test_unclassified_outbound_operations_are_not_served_as_routes
    operation = Data.define(:id, :direction, :role, :path)
    context = Data.define(:schemas, :operations).new(
      schemas: {},
      operations: [
        operation.new(id: "create", direction: "outbound", role: "create", path: "/payments"),
        operation.new(id: "catalog", direction: "outbound", role: "unknown", path: "/catalog")
      ]
    )
    derivation = PayCompiler::Conformance::MockServer::FixtureDerivation.new(context)

    assert_equal ["create"], derivation.send(:outbound_operations).map(&:id)
  end

  def test_runner_and_mock_prefer_a_terminal_state_reachable_by_callback_event
    context = Data.define(:status_map, :callback_event_status_map).new(
      status_map: {
        "CREATED" => "in_progress",
        "CAPTURED" => "approved",
        "COMPLETED" => "approved",
      },
      callback_event_status_map: {
        "PAYMENT.CAPTURE.COMPLETED" => "COMPLETED",
      },
    )

    runner_machine = PayCompiler::Conformance::Runner::Document.new(context).machine
    mock_machine = PayCompiler::Conformance::MockServer::FixtureDerivation.new(context).machine

    assert_equal "COMPLETED", runner_machine["success"]
    assert_equal runner_machine, mock_machine
  end

  def test_mock_selects_callback_events_from_the_compiled_event_status_map
    mock = ConformanceFixture.mock_server("novapay")

    assert_includes mock, "CALLBACK_EVENT_STATUS_MAP = #{ConformanceFixture.context('novapay').callback_event_status_map.inspect}.freeze"
    assert_includes mock, 'CALLBACK_EVENT_STATUS_MAP.find { |_candidate, status| status == record.state }&.first'
    refute_includes mock, 'candidate.to_s.split(".").last == record.state'
  end

  def test_usage_is_printed_for_help
    ConformanceFixture.with_workspace("novapay") do |_directory, conformance|
      stdout, stderr, status = ConformanceFixture.run_ruby("mock_provider.rb", "--help", chdir: conformance)
      assert status.success?, stderr
      assert_includes stdout, "Usage: ruby mock_provider.rb [options]"
      assert_includes stdout, "--port PORT"
      assert_includes stdout, "--auto-advance SECONDS"
      assert_includes stdout, "Control endpoint: POST /__advance"
      assert_includes stdout, "Seed endpoint: POST /__seed"
    end
  end

  def test_mock_seeds_a_resource_without_a_create_call
    ConformanceFixture::SPECS.each_key do |provider|
      assert_includes ConformanceFixture.mock_server(provider), 'SEED_PATH = "/__seed"'
    end

    report = ConformanceFixture.drive("novapay", SEED_DRIVER)

    assert_equal 200, report.dig("seeded", "status")
    assert_equal "np_seed0001", report.dig("seeded", "body", "id")
    assert_equal "processing", report.dig("seeded", "body", "state")

    # The seeded body is the provider's own response schema, so the resource
    # the integration reads back is shaped exactly like a created one.
    assert_equal "processing", report.dig("seeded", "body", "resource", "status")
    assert_equal "np_seed0001", report.dig("seeded", "body", "resource", "id")

    assert_equal 200, report.dig("fetched", "status")
    assert_equal "processing", report.dig("fetched", "body", "status")
    assert_equal "np_seed0001", report.dig("fetched", "body", "id")
    assert_includes report.dig("records", "body", "records"), { "id" => "np_seed0001", "state" => "processing" }

    assert_equal "completed", report.dig("advanced", "body", "state")
    assert_equal "completed", report.dig("reconciled", "body", "status")

    # A state the provider never declares is refused, not stored.
    assert_equal 422, report.dig("unknown_state", "status")
    assert_includes report.dig("unknown_state", "body", "known"), "pending"

    # Without an identifier the store issues one in the provider's own format.
    assert_match(/\Anp_\d{4}\z/, report.dig("generated_id", "body", "id"))
    assert_equal "pending", report.dig("generated_id", "body", "state")
  end

  def test_mock_enforces_auth_schema_idempotency_and_state_machine
    context = ConformanceFixture.context("novapay")
    example = PayCompiler::Emission::SchemaExamples.all(
      PayCompiler::Conformance::SpecTools.resolve(context.create_operation.request_schema, PayCompiler::Conformance::SpecTools.registry(context))
    ).first
    report = ConformanceFixture.drive("novapay", DRIVER, JSON.generate(example))

    assert_equal 401, report.dig("unauthorized", "status")
    assert_equal "unauthorized", report.dig("unauthorized", "body", "error", "code")

    assert_equal 201, report.dig("created", "status")
    assert_equal "pending", report.dig("created", "body", "status")
    assert_equal example["amount"], report.dig("created", "body", "amount")
    assert_equal example["external_id"], report.dig("created", "body", "external_id")
    assert_match(/\Anp_\d{4}\z/, report.dig("created", "body", "id"))

    assert_equal 409, report.dig("replay", "status")
    assert_equal report.dig("created", "body", "id"), report.dig("replay", "body", "id")
    assert_nil report.dig("replay", "body", "error")

    assert_equal 422, report.dig("invalid", "status")
    assert_equal "validation_error", report.dig("invalid", "body", "error", "code")
    message = report.dig("invalid", "body", "error", "message")
    assert_includes message, "/amount"
    assert_includes message, "/recipient/phone"

    assert_equal 422, report.dig("empty", "status")
    assert_includes report.dig("empty", "body", "error", "message"), "is required"

    assert_equal 422, report.dig("malformed", "status")
    refute_includes report.dig("malformed", "body").inspect, "mock-parser-leak-canary"

    assert_equal 200, report.dig("advanced", "status")
    assert_equal "processing", report.dig("advanced", "body", "state")
    assert_equal "processing", report.dig("fetched", "body", "status")

    assert_equal 404, report.dig("unknown", "status")
    assert_equal "not_found", report.dig("unknown", "body", "error", "code")

    assert_equal 200, report.dig("cancelled", "status")
    assert_equal "cancelled", report.dig("cancelled", "body", "status")
  end

  # A provider that writes `.inf` or `.nan` into its own example used to reach
  # the emitted mock verbatim: `SpecTools.example_for` built the sample through
  # `SchemaExamples.build`, which skips the schema-aware replacement every other
  # sample path gets from `SchemaExamples.all`. The rendered literal
  # `"amount" => Infinity` is a NameError the moment the harness is loaded, and
  # the compile itself stayed clean - so the failure landed past the release
  # gate instead of in front of it.
  def test_non_finite_provider_examples_never_reach_the_generated_mock
    mock = PayCompiler::Conformance::MockServerRenderer.new(non_finite_novapay_context).render

    refute_match(/=> -?(?:Infinity|NaN)/, mock)

    Dir.mktmpdir("paycompiler-non-finite") do |directory|
      File.write(File.join(directory, "mock_provider.rb"), mock)
      stdout, stderr, status = ConformanceFixture.run_ruby("mock_provider.rb", "--help", chdir: directory)

      assert status.success?, "mock_provider.rb failed to load:\n#{stdout}\n#{stderr}"
      assert_includes stdout, "Usage: ruby mock_provider.rb [options]"
    end
  end

  # The same defect at its source. `1e999` is the case YAML cannot express and
  # JSON can: it parses without complaint and overflows to Infinity.
  def test_every_conformance_sample_survives_json
    registry = PayCompiler::Conformance::SpecTools.registry(ConformanceFixture.context("novapay"))
    node = {
      "content" => {
        "application/json" => {
          "schema" => { "type" => "object", "properties" => { "amount" => { "type" => "integer", "minimum" => 5 } } },
          "example" => { "amount" => JSON.parse('{"v":1e999}').fetch("v"), "fee" => Float::NAN }
        }
      }
    }

    example = PayCompiler::Conformance::SpecTools.example_for(node, registry)

    assert_equal({ "amount" => 5, "fee" => 0 }, example)
    assert_equal example, JSON.parse(JSON.generate(example))
  end

  # example_for must mean exactly what SchemaExamples.all means, without paying
  # its price. `all` deep-copies the resolved schema first, and a resolved
  # schema is a graph with heavy sharing, so on Stripe that copy is exponential
  # and turned a 32-second compile into a timeout. The mock now builds the
  # example and sanitises the value against the navigated schema node instead.
  # This pins the two paths to the same answer on the cases that differ:
  # explicit plural examples, a nested response node, and non-finite numbers.
  def test_example_for_matches_the_sanitised_entry_point_without_copying_the_schema
    registry = PayCompiler::Conformance::SpecTools.registry(ConformanceFixture.context("novapay"))
    nodes = [
      { "content" => { "application/json" => {
        "schema" => { "type" => "object", "properties" => { "amount" => { "type" => "integer", "minimum" => 5 } } },
        "examples" => { "second" => { "value" => { "amount" => Float::INFINITY } }, "first" => { "value" => { "amount" => 7 } } }
      } } },
      { "content" => { "application/json" => {
        "schema" => { "type" => "object", "properties" => { "amount" => { "type" => "number", "minimum" => 5 } } },
        "example" => { "amount" => Float::NAN, "note" => "x" }
      } } },
      { "schema" => { "type" => "object", "properties" => { "amount" => { "type" => "integer", "exclusiveMinimum" => 5 } } } },
    ]

    nodes.each do |node|
      resolved = PayCompiler::Conformance::SpecTools.resolve(node, registry)
      expected = PayCompiler::Emission::SchemaExamples.all(resolved).first

      assert_equal expected, PayCompiler::Conformance::SpecTools.example_for(node, registry), node.inspect
    end
  end

  # The same failure through the neighbouring door: a non-finite *constraint*
  # is not an example at all, so no example sanitising can reach it. It is the
  # Ruby serialiser that has to round-trip, because "Infinity" is not a
  # constant the loaded mock can resolve.
  def test_non_finite_constraints_round_trip_through_the_ruby_literal
    tools = PayCompiler::Conformance::SpecTools

    assert_equal "Float::INFINITY", tools.literal(Float::INFINITY)
    assert_equal "-Float::INFINITY", tools.literal(-Float::INFINITY)
    assert_equal "Float::NAN", tools.literal(Float::NAN)

    mock = PayCompiler::Conformance::MockServerRenderer.new(unbounded_novapay_context).render
    Dir.mktmpdir("paycompiler-unbounded") do |directory|
      File.write(File.join(directory, "mock_provider.rb"), mock)
      stdout, stderr, status = ConformanceFixture.run_ruby("mock_provider.rb", "--help", chdir: directory)

      assert status.success?, "mock_provider.rb failed to load:\n#{stdout}\n#{stderr}"
    end
  end

  private

  # NovaPay with `.inf` and `.nan` written into the 201 example - a value Psych
  # accepts from an otherwise valid specification.
  def non_finite_novapay_context
    document = Psych.safe_load(File.binread(File.join(ConformanceFixture::ROOT, "docs/provider_api.yaml")), aliases: false)
    example = document.dig("paths", "/payouts", "post", "responses", "201", "content", "application/json", "example")
    example["amount"] = Float::INFINITY
    example["fee"] = Float::NAN

    Dir.mktmpdir("paycompiler-non-finite-spec") do |directory|
      path = File.join(directory, "provider_api.yaml")
      File.binwrite(path, Psych.dump(document))
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: path, provider_name: "novapay",
        profile: ConformanceFixture.profile_for("novapay"), optimize: false
      )
      raise "analysis failed: #{result.diagnostics.map(&:to_s)}" unless result.compilation

      PayCompiler::Emission::Context.new(result.compilation)
    end
  end

  # NovaPay with an explicitly unbounded amount: `maximum: .inf` is a legal
  # thing for Psych to hand back and it never touches an example.
  def unbounded_novapay_context
    document = Psych.safe_load(File.binread(File.join(ConformanceFixture::ROOT, "docs/provider_api.yaml")), aliases: false)
    document.dig("components", "schemas", "CreatePayoutRequest", "properties", "amount")["maximum"] = Float::INFINITY

    Dir.mktmpdir("paycompiler-unbounded-spec") do |directory|
      path = File.join(directory, "provider_api.yaml")
      File.binwrite(path, Psych.dump(document))
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: path, provider_name: "novapay",
        profile: ConformanceFixture.profile_for("novapay"), optimize: false
      )
      raise "analysis failed: #{result.diagnostics.map(&:to_s)}" unless result.compilation

      PayCompiler::Emission::Context.new(result.compilation)
    end
  end
end
