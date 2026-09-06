# frozen_string_literal: true

require_relative "test_helper"
require_relative "../support/target_profile_fixture"

require "pay_compiler"

# The platform hands the generated service its own Ruby hashes, and a nested
# requisite is legitimately symbol-keyed: read_path falls back to
# +segment.to_sym+ and normalize_recipient runs stringify_keys precisely
# because both shapes occur. The compiled request contract reads String names,
# so the payload has to reach it in one key shape. These providers map their
# nested object with +transform => nil+, which is the path no transform
# normalizes.
class SymbolKeyedPayloadTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  def teardown
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
  end

  def test_a_symbol_keyed_requisite_is_accepted_and_reaches_transport
    service = service_for("certgate", "docs/specs/certgate.yaml", "EUR")
    calls = record_requests(service, "201", certgate_settlement)

    result = service.create_request(certgate_operation(iban: "DE89370400440532013000", name: "Anna Muster"))

    assert result.ok?, result.inspect
    assert_equal 1, calls.length
    assert_equal(
      { "amount" => 150_000, "currency" => "EUR", "reference" => "op_abc",
        "beneficiary" => { "iban" => "DE89370400440532013000", "name" => "Anna Muster" } },
      calls.fetch(0).fetch(:payload)
    )
  end

  def test_a_symbol_keyed_requisite_that_is_incomplete_is_still_refused_before_transport
    service = service_for("certgate", "docs/specs/certgate.yaml", "EUR")
    calls = record_requests(service, "201", certgate_settlement)

    result = service.create_request(certgate_operation(name: "Anna Muster"))

    refute result.ok?
    assert_equal "unprocessable_entity", result.status
    assert_includes result[:detail].to_s, "beneficiary.iban is required"
    assert_empty calls
  end

  def test_a_symbol_keyed_integer_declared_string_is_coerced_like_a_string_keyed_one
    bodies = {}
    [%i[account name doc_number], %w[account name doc_number]].each do |(account, name, doc_number)|
      service = service_for("steppepay", "docs/specs/steppepay.yaml", "KZT")
      calls = record_requests(service, "200", steppe_draft, steppe_confirmed)
      requisite = { account => "KZ12", name => "A", doc_number => 123_456 }

      result = service.create_request(
        { amount: BigDecimal("1500"), currency: "KZT", id: "op_abc", payout_requisite: requisite }
      )

      assert result.ok?, result.inspect
      bodies[account.class] = JSON.generate(calls.fetch(0).fetch(:payload))
    end

    assert_equal bodies.fetch(String), bodies.fetch(Symbol)
    assert_match(/"doc_number":"123456"/, bodies.fetch(Symbol))
  end

  private

  def certgate_operation(**requisite)
    { amount: BigDecimal("1500"), currency: "EUR", id: "op_abc", payout_requisite: requisite }
  end

  def certgate_settlement
    { settlement_id: "st_1", state: "queued", amount: 150_000, currency: "EUR", reference: "op_abc" }
  end

  def steppe_draft
    { transfer_id: "TR-1", state: 0, amount: 1500, currency: "KZT" }
  end

  def steppe_confirmed
    { transfer_id: "TR-1", state: 1 }
  end

  def record_requests(service, code, *bodies)
    calls = []
    responses = bodies.map { |body| Struct.new(:code, :body, :headers).new(code, JSON.generate(body), {}) }
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
      responses.fetch([calls.length - 1, responses.length - 1].min)
    end
    calls
  end

  def service_for(provider, relative_path, currency)
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: File.join(ROOT, relative_path), provider_name: provider,
      profile: TargetProfileFixture.for_currency(currency)
    )
    raise "lowering #{provider} failed" unless result.compilation

    source = PayCompiler::Emission::RubyServiceRenderer.new(
      PayCompiler::Emission::Context.new(result.compilation)
    ).render.content
    namespace = Module.new
    namespace.const_set(:BaseService, Class.new(EmissionContractBaseService))
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    Object.const_set(:Provider, namespace)
    eval(source, TOPLEVEL_BINDING, "generated-#{provider}.rb")
    Provider.const_get("#{PayCompiler::Emission::Support.class_name(provider)}Service").new
  end
end
