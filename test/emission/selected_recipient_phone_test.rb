# frozen_string_literal: true

require_relative "test_helper"

# The compiled phone guard must inspect the recipient the selected action will
# send. Reading the first nested phone on the platform operation lets an unused
# method hide a bad selected one and reject a good selected one.
class SelectedRecipientPhoneTest < Minitest::Test
  VALID_PHONE = "79001234567"
  INVALID_PHONE = "not-a-phone"

  def test_generated_phone_guard_does_not_scan_every_nested_requisite
    source = generated_source
    method = source[/  def check_recipient_phone\(operation, action\).*?\n  def /m]

    refute_nil method, "check_recipient_phone must take the selected action"
    refute_includes method, "read_first(operation, *RECIPIENT_PHONE_PATHS)"
    assert_includes method, "phone_for_selected_recipient(operation, action[\"payment_method\"])"
  end

  def test_a_valid_selected_method_is_not_rejected_because_an_unselected_phone_is_invalid
    with_generated_service do |service|
      calls = record_requests(service)
      operation = operation_with(
        selected: { phone: VALID_PHONE, bank_code: "044525225" },
        unselected: { phone: INVALID_PHONE, card_number: "4111111111111111" }
      )

      conditions = service.check_conditions(operation, "sbp")
      result = service.create_request(operation, "sbp")

      assert conditions.ok?, conditions.to_s
      assert result.ok?, result.to_s
      assert_equal 1, calls.length
      assert_equal "sbp", calls.first.dig(:payload, "recipient", "type")
      assert_equal VALID_PHONE, calls.first.dig(:payload, "recipient", "phone")
    end
  end

  def test_an_invalid_selected_phone_is_not_accepted_because_an_unselected_phone_is_valid
    with_generated_service do |service|
      calls = record_requests(service)
      operation = operation_with(
        selected: { phone: INVALID_PHONE, bank_code: "044525225" },
        unselected: { phone: VALID_PHONE, card_number: "4111111111111111" }
      )

      conditions = service.check_conditions(operation, "sbp")
      result = service.create_request(operation, "sbp")

      refute conditions.ok?
      assert_equal "recipient_phone_invalid", conditions.message
      refute result.ok?
      assert_equal "recipient_phone_invalid", result.message
      assert_empty calls
    end
  end

  def test_create_without_a_method_still_rejects_the_phone_that_would_be_sent
    with_generated_service do |service|
      calls = record_requests(service)
      operation = valid_sbp_operation.merge(
        payout_requisite: { sbp: { phone: INVALID_PHONE, bank_code: "044525225" } }
      )

      conditions = service.check_conditions(operation, "create")

      refute conditions.ok?
      assert_equal "recipient_phone_invalid", conditions.message
      assert_empty calls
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

  def operation_with(selected:, unselected:)
    valid_sbp_operation.merge(
      payout_requisite: {
        sbp: selected,
        card: unselected
      }
    )
  end

  def valid_sbp_operation
    {
      amount: BigDecimal("1500"),
      currency: "RUB",
      id: "op_selected_phone",
      payout_requisite: { sbp: { phone: VALID_PHONE, bank_code: "044525225" } }
    }
  end

  def created_body
    { id: "np-1", external_id: "op_selected_phone", status: "pending", amount: 150_000, currency: "RUB" }
  end

  def record_requests(service)
    calls = []
    response = Struct.new(:code, :body, :headers).new("201", JSON.generate(created_body), {})
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
      response
    end
    calls
  end

  def with_generated_service
    Dir.mktmpdir("paycompiler-selected-phone") do |directory|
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
