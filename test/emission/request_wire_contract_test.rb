# frozen_string_literal: true

require_relative "test_helper"

# The request the generated service sends has to satisfy the compiled schema of
# that request: required names, enums and JSON types. Money already has its own
# codec; this is the rest of the wire contract, applied to the payload that is
# about to leave, not to the platform operation hash.
class RequestWireContractTest < Minitest::Test
  VALID_PHONE = "79001234567"

  def test_generated_service_applies_the_request_payload_contract_before_transport
    source = generated_source

    assert_includes source, "REQUEST_PAYLOAD_CONTRACT ="
    assert_includes source, "apply_request_payload_contract(build_request_payload"
  end

  def test_a_missing_required_recipient_type_does_not_reach_transport
    with_generated_service do |service|
      calls = record_requests(service)
      operation = valid_operation.merge(payout_requisite: { phone: VALID_PHONE, bank_code: "044525225" })

      result = service.create_request(operation)

      refute result.ok?
      assert_equal "unprocessable_entity", result.status
      assert_includes result[:detail].to_s, "type"
      assert_empty calls
    end
  end

  def test_a_recipient_type_outside_the_enum_does_not_reach_transport
    with_generated_service do |service|
      calls = record_requests(service)
      operation = valid_operation.merge(
        payout_requisite: { type: "crypto", phone: VALID_PHONE, bank_code: "044525225" }
      )

      result = service.create_request(operation)

      refute result.ok?
      assert_equal "unprocessable_entity", result.status
      assert_includes result[:detail].to_s, "type"
      assert_empty calls
    end
  end

  def test_integer_external_id_and_phone_are_sent_as_json_strings
    with_generated_service do |service|
      calls = record_requests(service, created_body.merge(external_id: "123"))
      operation = valid_operation.merge(
        id: 123,
        payout_requisite: { sbp: { phone: 7_900_123_456_7, bank_code: "044525225" } }
      )

      result = service.create_request(operation, "sbp")

      assert result.ok?, result.to_s
      payload = calls.fetch(0).fetch(:payload)
      assert_equal "123", payload.fetch("external_id")
      assert_equal "79001234567", payload.dig("recipient", "phone")
      encoded = JSON.generate(payload)
      refute_match(/"external_id":123/, encoded)
      refute_match(/"phone":79001234567/, encoded)
    end
  end

  private

  def production_context
    @production_context ||= PayCompiler::Emission::Context.new(
      EmissionFixture.production_compilation,
      strict_mir: true
    )
  end

  def generated_source
    PayCompiler::Emission::RubyServiceRenderer.new(production_context).render.content
  end

  def valid_operation
    {
      amount: BigDecimal("1500"),
      currency: "RUB",
      id: "op_wire",
      payout_requisite: { sbp: { phone: VALID_PHONE, bank_code: "044525225" } }
    }
  end

  def created_body
    { id: "np-1", external_id: "op_wire", status: "pending", amount: 150_000, currency: "RUB" }
  end

  def record_requests(service, body = created_body)
    calls = []
    response = Struct.new(:code, :body, :headers).new("201", JSON.generate(body), {})
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
      response
    end
    calls
  end

  def with_generated_service
    Dir.mktmpdir("paycompiler-request-wire") do |directory|
      context = production_context
      service_path = File.join(directory, context.service_filename)
      harness_path = File.join(directory, "platform_contract.rb")
      File.write(service_path, PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      File.write(harness_path, PayCompiler::Conformance::HarnessRenderer.new(context).render)
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      load harness_path
      load service_path
      yield Provider.const_get("#{context.provider_class}Service").new
    ensure
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    end
  end
end
