# frozen_string_literal: true

require_relative "test_helper"

# The platform stores a payout requisite one way per payment method, and the
# target profile is the only place that knows which way: Space Payments nests an
# SBP requisite under its own name and keeps a card requisite flat on the hash
# itself, `payout_requisite["card_number"]`. Compiling a nested `card` branch
# reads a path the platform never writes.
class RequisiteShapeTest < Minitest::Test
  VALID_PHONE = "79001234567"
  CARD_NUMBER = "4111111111111111"

  def test_the_service_compiles_no_nested_path_for_a_requisite_the_platform_stores_flat
    source = generated_source

    refute_includes source, "payout_requisite.card",
      "the platform stores a card requisite flat; no compiled path may nest it"
    assert_includes source, "RECIPIENT_SOURCE_PATH = \"payout_requisite\"",
      "the requisite itself is still read from the platform path the profile names"
    assert_includes source, "NESTED_RECIPIENT_TYPES = [\"sbp\"].freeze",
      "the platform does nest an SBP requisite, and that half of the contract stands"
  end

  def test_a_flat_card_requisite_reaches_transport_with_the_flat_card_number
    with_generated_service do |service|
      calls = record_requests(service)
      operation = operation_with(flat_card_requisite)

      conditions = service.check_conditions(operation, "card")
      result = service.create_request(operation, "card")

      assert conditions.ok?, conditions.to_s
      assert result.ok?, result.to_s
      assert_equal 1, calls.length
      assert_equal(
        { "type" => "card", "card_number" => CARD_NUMBER, "phone" => VALID_PHONE, "bank_name" => "Sber" },
        calls.first.dig(:payload, "recipient")
      )
    end
  end

  def test_a_nested_sbp_requisite_still_reaches_transport_from_its_nested_branch
    with_generated_service do |service|
      calls = record_requests(service)
      operation = operation_with(nested_sbp_requisite)

      conditions = service.check_conditions(operation, "sbp")
      result = service.create_request(operation, "sbp")

      assert conditions.ok?, conditions.to_s
      assert result.ok?, result.to_s
      assert_equal 1, calls.length
      assert_equal(
        { "type" => "sbp", "phone" => VALID_PHONE, "bank_code" => "044525225", "bank_name" => "Sber" },
        calls.first.dig(:payload, "recipient")
      )
    end
  end

  def test_a_flat_requisite_is_not_accepted_for_a_method_the_platform_nests
    with_generated_service do |service|
      calls = record_requests(service)

      conditions = service.check_conditions(operation_with(flat_card_requisite), "sbp")

      refute conditions.ok?
      assert_equal "recipient_payment_method_mismatch", conditions.message
      assert_empty calls
    end
  end

  # A requisite that names its own type keeps it. Relabelling it to the action's
  # method made check_payment_method compare the action against a tag the same
  # code path had just written, so the guard could never fail.
  def test_a_requisite_that_names_its_own_type_is_not_relabelled_to_the_action
    with_generated_service do |service|
      calls = record_requests(service)
      requisite = flat_card_requisite.merge("type" => "sbp")

      conditions = service.check_conditions(operation_with(requisite), "card")

      refute conditions.ok?, "a requisite tagged sbp must not pass as a card payout"
      assert_equal "recipient_payment_method_mismatch", conditions.message
      assert_empty calls
    end
  end

  # The conformance harness seeds its own sample requisite. If it and the
  # emitted service disagreed about nesting, the generated loop would prove
  # something about a shape the platform never sends.
  def test_the_conformance_sample_requisite_is_the_shape_the_emitted_service_reads
    with_generated_service do |service|
      calls = record_requests(service)
      sample = Object.const_get(:Provider).const_get(:SAMPLE_PAYOUT_REQUISITE)
      operation = operation_with(sample).merge(id: "op_sample")

      conditions = service.check_conditions(operation, "sbp")
      result = service.create_request(operation, "sbp")

      assert conditions.ok?, conditions.to_s
      assert result.ok?, result.to_s
      assert_equal "sbp", calls.first.dig(:payload, "recipient", "type")
      assert_equal sample.dig("sbp", "phone"), calls.first.dig(:payload, "recipient", "phone")
    end
  end

  private

  def flat_card_requisite
    { "card_number" => CARD_NUMBER, "phone" => VALID_PHONE, "bank_name" => "Sber" }
  end

  def nested_sbp_requisite
    { "sbp" => { "phone" => VALID_PHONE, "bank_code" => "044525225", "bank_name" => "Sber" } }
  end

  def operation_with(requisite)
    {
      amount: BigDecimal("2500"),
      currency: "RUB",
      id: "op_requisite_shape",
      payout_requisite: requisite
    }
  end

  def production_context
    @production_context ||= PayCompiler::Emission::Context.new(
      EmissionFixture.production_compilation,
      strict_mir: true
    )
  end

  def generated_source
    PayCompiler::Emission::RubyServiceRenderer.new(production_context).render.content
  end

  def record_requests(service)
    calls = []
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
      body = {
        id: "np-1",
        external_id: payload["external_id"],
        status: "pending",
        amount: payload["amount"],
        currency: payload["currency"]
      }
      Struct.new(:code, :body, :headers).new("201", JSON.generate(body), {})
    end
    calls
  end

  def with_generated_service
    Dir.mktmpdir("paycompiler-requisite-shape") do |directory|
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
