# frozen_string_literal: true

require_relative "test_helper"

# Optional response fields stay optional. A 201 or 200 that names only the
# required identity and status must not be turned into unknown_outcome just
# because amount or external_id is absent from properties.
class OptionalResponseFieldsTest < Minitest::Test
  def test_create_accepts_a_short_success_body_without_optional_money
    with_generated_service do |service|
      calls = record_requests(service, "201", { id: "np-1", status: "pending" })

      result = service.create_request(valid_operation)

      assert result.ok?, result.to_s
      assert_equal "in_progress", result[:status]
      assert_equal "np-1", result[:provider_operation_id]
      assert_equal 1, calls.length
    end
  end

  def test_create_accepts_id_and_status_without_optional_external_id
    with_generated_service do |service|
      record_requests(service, "201", { id: "np-1", status: "pending" })

      result = service.create_request(valid_operation)

      assert result.ok?, result.to_s
    end
  end

  def test_status_accepts_id_and_status_without_optional_amount
    with_generated_service do |service|
      record_requests(service, "200", { id: "np-1", status: "completed" })
      operation = valid_operation.merge(provider_operation_id: "np-1")

      result = service.fetch_status(operation)

      assert result.ok?, result.to_s
      assert_equal "approved", result[:status]
    end
  end

  def test_a_present_amount_that_does_not_match_is_still_rejected
    with_generated_service do |service|
      record_requests(service, "201", { id: "np-1", status: "pending", amount: 1 })

      result = service.create_request(valid_operation)

      refute result.ok?
    end
  end

  # A present-but-blank identifier carries no more information than an absent
  # one, and response_identifier_missing? is where the generated service says
  # so. The status and cancel paths must resolve the payout either way.
  def test_status_treats_a_blank_echoed_platform_id_as_absent
    with_generated_service do |service|
      record_requests(
        service, "200",
        { id: "np-1", external_id: "", status: "completed", amount: 150_000, currency: "RUB" }
      )

      result = service.fetch_status(valid_operation.merge(provider_operation_id: "np-1"))

      assert result.ok?, result.to_s
      assert_equal "approved", result[:status]
    end
  end

  def test_cancel_treats_a_blank_echoed_provider_id_as_absent
    with_generated_service do |service|
      record_requests(service, "200", { id: "  ", external_id: "op_optional", status: "cancelled" })

      result = service.create_request(valid_operation.merge(provider_operation_id: "np-1"), "cancel")

      assert result.ok?, result.to_s
      assert_equal "rejected", result[:status]
      assert_equal "np-1", result[:provider_operation_id]
    end
  end

  # The control: an identifier that really is malformed stays fatal, and the
  # detail an operator reads names what was actually wrong with it.
  def test_a_control_character_identifier_is_still_rejected_and_says_so
    with_generated_service do |service|
      record_requests(service, "200", { id: "np-1", external_id: "op\u0001", status: "completed" })

      result = service.fetch_status(valid_operation.merge(provider_operation_id: "np-1"))

      refute result.ok?
      assert_equal "provider.response_invalid", result.message
      assert_includes result[:detail], "contains control characters"
    end
  end

  # Absence is decided before the encoding is known, so an identifier whose
  # bytes are not valid UTF-8 must still come back as a typed failure rather
  # than an Encoding::CompatibilityError escaping the public method.
  def test_an_invalidly_encoded_identifier_fails_cleanly_instead_of_raising
    with_generated_service do |service|
      record_raw_response(service, "200", "{\"id\":\"np-1\",\"external_id\":\"op\xC3(\",\"status\":\"completed\"}")

      result = service.fetch_status(valid_operation.merge(provider_operation_id: "np-1"))

      refute result.ok?
      assert_equal "provider.response_invalid", result.message
    end
  end

  # A specification is entitled to factor a shared base out of a response and
  # put its own required list in an allOf branch. That is a conjunction: the
  # composed schema requires the union. Reading only the outer node's own
  # `required` made the same declaration mean two different things depending on
  # how the document was written.
  def test_requiredness_declared_inside_an_all_of_branch_is_still_required
    navigator = PayCompiler::Emission::ContextParts::SchemaNavigator.new({})
    plain = { "type" => "object", "required" => %w[id amount] }
    composed = { "allOf" => [{ "type" => "object" }, { "required" => %w[id amount] }] }
    nested = { "allOf" => [{ "allOf" => [{ "required" => %w[amount] }] }, { "required" => %w[id] }] }

    [plain, composed, nested].each do |schema|
      assert_includes navigator.required_names(schema), "amount", schema.inspect
      assert navigator.property_required?(schema, "amount"), schema.inspect
    end

    # A member required by only one alternative of a union is not required by
    # the union, and must stay optional.
    alternative = { "oneOf" => [{ "required" => %w[amount] }, { "type" => "object" }] }

    refute_includes navigator.required_names(alternative), "amount"
  end

  private

  def production_context
    @production_context ||= PayCompiler::Emission::Context.new(
      EmissionFixture.production_compilation,
      strict_mir: true
    )
  end

  def valid_operation
    {
      amount: BigDecimal("1500"),
      currency: "RUB",
      id: "op_optional",
      payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
    }
  end

  def record_requests(service, code, body)
    record_raw_response(service, code, JSON.generate(body))
  end

  # JSON.generate refuses to build a malformed body, so a test that needs one
  # hands the exact bytes over instead.
  def record_raw_response(service, code, raw_body)
    calls = []
    response = Struct.new(:code, :body, :headers).new(code, raw_body, {})
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
      response
    end
    calls
  end

  def with_generated_service
    Dir.mktmpdir("paycompiler-optional-response") do |directory|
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
