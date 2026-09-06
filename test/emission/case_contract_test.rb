# frozen_string_literal: true

require_relative "test_helper"

# The case brief names six error codes, five statuses, three callback outcomes
# and a fixture key set, and the rest of the suite proves them only through
# artifacts the same compilation produced - service, generated spec and mock all
# move together, so a table that changed in the compiler stays self-consistent
# and green. These tests pin the brief's own literals against
# docs/provider_api.yaml instead, and drive the negative edges the brief implies
# but the reference implementation never spells out.
class CaseContractTest < Minitest::Test
  VALID_PHONE = "79001234567"

  # From the brief: 400 reject, 401 alert ops + block provider, 402 retry later,
  # 422 reject (validation), 429 retry with backoff, 500 retry + alert ops.
  CASE_ERROR_MAP = {
    "400" => "reject",
    "401" => "unauthorized",
    "402" => "retry_later",
    "422" => "reject",
    "429" => "backoff",
    "500" => "reconcile"
  }.freeze

  CASE_STATUS_MAP = {
    "pending" => "in_progress",
    "processing" => "in_progress",
    "completed" => "approved",
    "failed" => "rejected",
    "cancelled" => "rejected"
  }.freeze

  def test_the_compiled_error_table_is_the_case_error_map
    compilation = EmissionFixture.production_compilation
    errors = compilation.mappings.fetch(:errors)
    create = compilation.mappings.fetch(:operation_errors).fetch("createPayout")

    CASE_ERROR_MAP.each do |http_status, action|
      assert_equal action, errors[http_status], "global ERROR_MAP #{http_status}"
      assert_equal action, create[http_status], "createPayout action table #{http_status}"
    end

    source = PayCompiler::Emission::RubyServiceRenderer.new(context).render.content
    emitted = source[/^  ERROR_MAP = \{\n(.*?)^  \}\.freeze$/m]

    refute_nil emitted, "the generated service carries no ERROR_MAP"
    CASE_ERROR_MAP.each do |http_status, action|
      assert_includes emitted, "#{http_status.inspect} => #{action.inspect}", "emitted ERROR_MAP #{http_status}"
    end

    guide = PayCompiler::Emission::DocumentationRenderer.new(context).render
    documented = guide[/^- `createPayout`: (.*)$/, 1]

    refute_nil documented, "INTEGRATION.md documents no createPayout action table"
    CASE_ERROR_MAP.each do |http_status, action|
      assert_includes documented, "`#{http_status}` → `#{action}`", "INTEGRATION.md #{http_status}"
    end
  end

  def test_the_compiled_status_table_is_the_case_status_map
    assert_equal CASE_STATUS_MAP, EmissionFixture.production_compilation.mappings.fetch(:statuses)

    with_service do |service|
      assert_equal CASE_STATUS_MAP, service.class.const_get(:STATUS_MAP)
      # A status the provider does not declare is not silently approved or
      # rejected; it falls to the compiled fail-safe.
      refute service.send(:known_status?, "refunded")
      assert_equal service.class.const_get(:UNKNOWN_STATUS), service.send(:map_status, "refunded")
      refute_includes CASE_STATUS_MAP.values_at("completed", "failed"),
        service.send(:map_status, "refunded")
    end
  end

  # The brief's third callback branch: anything that is not payout.completed or
  # payout.failed is refused, and refused without touching the operation.
  def test_an_unknown_callback_event_is_refused_and_moves_nothing
    with_service do |service|
      body = JSON.generate(event: "payout.refunded", payout_id: "np_unknown_event", status: "completed")
      result = signed_callback(service, body)

      refute result.ok?, result.to_s
      assert_equal "unprocessable_entity", result.status
      assert_equal "provider.unknown_callback_event", result.message
      assert_empty service.journal
    end
  end

  # A body that parses as JSON but is not an object reaches every path that
  # reads a field out of it. None of them may settle an operation.
  def test_a_non_object_json_document_settles_nothing
    with_service do |service|
      canned = stub_response(service)
      %w([] 42 "done").each do |body|
        canned.replace([RESPONSE.new("201", body, {})])
        created = service.create_request(valid_operation, "sbp")

        refute created.ok?, "create #{body}"
        assert_equal "provider.unknown_outcome", created.message, "create #{body}"
        assert_equal "never", created[:retry_policy], "create #{body}"

        canned.replace([RESPONSE.new("200", body, {})])
        polled = service.fetch_status(valid_operation.merge(provider_operation_id: "np-1"))

        refute polled.ok?, "fetch_status #{body}"
        assert_equal "provider.response_invalid", polled.message, "fetch_status #{body}"

        callback = signed_callback(service, body)

        refute callback.ok?, "callback #{body}"
        assert_equal "unprocessable_entity", callback.status, "callback #{body}"
        assert_equal "provider.callback_invalid", callback.message, "callback #{body}"
      end
      assert_empty service.journal
    end
  end

  # The brief only names a floor of 1000. Zero and a negative amount are below
  # it, but they are refused one guard earlier, as amounts that are not money at
  # all - and neither may be scaled by 100 and sent.
  def test_zero_and_negative_amounts_are_refused_before_transport
    with_service do |service|
      calls = record_requests(service)

      [BigDecimal("0"), BigDecimal("-1500.0"), BigDecimal("-0.01")].each do |amount|
        result = service.create_request(valid_operation.merge(amount: amount), "sbp")

        refute result.ok?, amount.to_s("F")
        assert_equal "amount_invalid", result.message, amount.to_s("F")
        assert_equal "amount must be positive", result[:detail], amount.to_s("F")
        assert_empty calls, amount.to_s("F")
      end
    end
  end

  def test_an_empty_requisite_or_an_undeclared_currency_never_reaches_transport
    with_service do |service|
      calls = record_requests(service)

      [{}, nil, { sbp: {} }].each do |requisite|
        result = service.create_request(valid_operation.merge(payout_requisite: requisite))

        refute result.ok?, requisite.inspect
        assert_equal "recipient_phone_invalid", result.message, requisite.inspect
        assert_empty calls, requisite.inspect
      end

      result = service.create_request(valid_operation.merge(currency: "USD"))

      refute result.ok?
      assert_equal "currency_not_supported", result.message
      assert_includes result[:detail].to_s, "RUB"
      assert_empty calls
    end
  end

  # Artifact 3 of the brief, by name.
  def test_fixtures_json_carries_the_keys_the_case_requires
    fixtures = JSON.parse(PayCompiler::Emission::FixtureRenderer.new(context).render)

    assert_empty %w[request response_201 response_422] - fixtures.fetch("create_request").keys
    assert_empty %w[callback callback_failed create_request fetch_status] - fixtures.keys
    assert_equal "pending", fixtures.dig("create_request", "response_201", "status")
    assert_equal "validation_error", fixtures.dig("create_request", "response_422", "error", "code")
    assert_equal "GET", fixtures.dig("fetch_status", "method")
    refute_nil fixtures.dig("fetch_status", "response_200", "status")
    assert_equal "payout.completed", fixtures.dig("callback", "payload", "event")
    assert_equal "payout.failed", fixtures.dig("callback_failed", "payload", "event")
  end

  private

  RESPONSE = Struct.new(:code, :body, :headers)

  def context
    @context ||= PayCompiler::Emission::Context.new(EmissionFixture.production_compilation, strict_mir: true)
  end

  def valid_operation
    {
      id: "op_case",
      amount: BigDecimal("1500.0"),
      currency: "RUB",
      payout_requisite: { sbp: { phone: VALID_PHONE, bank_code: "044525225" } }
    }
  end

  def signed_callback(service, raw_body)
    signature = OpenSSL::HMAC.hexdigest("SHA256", ENV.fetch("NOVA_PAY_CALLBACK_SECRET"), raw_body)
    service.process_callback(raw_body: raw_body, headers: { "X-NovaPay-Signature" => signature })
  end

  # One singleton definition, mutated in place: redefining perform_request per
  # scenario only fills the run with method-redefined warnings.
  def stub_response(service)
    canned = []
    service.define_singleton_method(:perform_request) { |*_args, **_kwargs| canned.first }
    canned
  end

  def record_requests(service)
    calls = []
    service.define_singleton_method(:perform_request) do |_method, _path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      calls << payload
      sent = payload.is_a?(Hash) ? payload : {}
      RESPONSE.new("201", JSON.generate(
        id: "np-1", external_id: sent["external_id"], status: "pending",
        amount: sent["amount"], currency: sent["currency"]
      ), {})
    end
    calls
  end

  def with_service
    Dir.mktmpdir("paycompiler-case-contract") do |directory|
      service_path = File.join(directory, context.service_filename)
      harness_path = File.join(directory, "platform_contract.rb")
      File.write(service_path, PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      File.write(harness_path, PayCompiler::Conformance::HarnessRenderer.new(context).render)
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      load harness_path
      load service_path
      ENV["#{context.env_prefix}_CALLBACK_SECRET"] = "case-contract-secret"
      yield Provider.const_get("#{context.provider_class}Service").new
    ensure
      ENV.delete("#{context.env_prefix}_CALLBACK_SECRET")
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    end
  end
end
