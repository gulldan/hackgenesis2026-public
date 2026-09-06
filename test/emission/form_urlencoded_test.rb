# frozen_string_literal: true

require_relative "test_helper"
require_relative "../conformance/test_helper"

# A provider that declares its request body as application/x-www-form-urlencoded
# gets a service that writes that body itself: bracket-nested members, scalars
# as text, no exponent on decimals. The status request of the same provider
# stays JSON, because the media type is a fact of the operation, not of the
# provider.
class FormUrlencodedTest < Minitest::Test
  FORM = "application/x-www-form-urlencoded"

  def test_the_operation_records_the_media_type_it_was_read_from
    context = ConformanceFixture.context("formpay")

    assert_equal FORM, context.create_operation.request_media_type
    assert_equal "application/json", context.status_operation.request_media_type
  end

  def test_the_service_names_the_encoding_per_operation
    source = ConformanceFixture.service("formpay")

    assert_includes source, "CREATE_MEDIA_TYPE = \"#{FORM}\""
    assert_includes source, 'STATUS_MEDIA_TYPE = "application/json"'
    assert_includes source, "media_type: CREATE_MEDIA_TYPE"
  end

  def test_nested_members_are_bracket_encoded_and_decimals_carry_no_exponent
    with_formpay_service do |service|
      body = service.send(
        :generate_form,
        "amount" => 12_500, "currency" => "USD", "fee" => BigDecimal("1.5E2"),
        "recipient" => { "type" => "card", "card_number" => "4242424242424242" },
        "tags" => %w[marketplace conformance], "confirm" => true, "note" => nil
      )

      assert_equal(
        "amount=12500&currency=USD&fee=150.0&recipient%5Btype%5D=card&" \
        "recipient%5Bcard_number%5D=4242424242424242&tags%5B0%5D=marketplace&" \
        "tags%5B1%5D=conformance&confirm=true",
        body
      )
    end
  end

  def test_create_request_sends_the_form_media_type_and_fetch_status_does_not
    with_formpay_service do |service|
      calls = []
      created = { id: "po_1", status: "pending", amount: 12_500, currency: "USD", reference: "op_form" }
      response = Struct.new(:code, :body, :headers).new("201", JSON.generate(created), {})
      service.define_singleton_method(:perform_request) do |*args, **options|
        calls << [args, options]
        response
      end
      operation = {
        amount: BigDecimal("125"), currency: "USD", id: "op_form",
        payout_requisite: { type: "card", card_number: "4242424242424242" }
      }

      result = service.create_request(operation)

      assert result.ok?, result.to_s
      assert_equal FORM, calls.fetch(0).fetch(1).fetch(:media_type)
      assert_equal "op_form", calls.fetch(0).fetch(1).fetch(:payload).fetch("reference")

      response.code = "200"
      service.fetch_status(operation.merge(provider_operation_id: "po_1", status: "in_progress"))

      assert_equal "application/json", calls.fetch(1).fetch(1).fetch(:media_type)
    end
  end

  def test_the_mock_reads_the_form_back_and_coerces_scalars_by_schema
    mock = ConformanceFixture.mock_server("formpay")

    assert_includes mock, "\"request_media_type\" => \"#{FORM}\""
    assert_includes mock, "module FormBody"

    Object.send(:remove_const, :FormpayMock) if Object.const_defined?(:FormpayMock, false)
    Dir.mktmpdir("paycompiler-form-mock") do |directory|
      path = File.join(directory, "mock_provider.rb")
      File.write(path, mock)
      load path
      schema = FormpayMock::ROUTES.find { |route| route["role"] == "create" }.fetch("request_schema")

      parsed = FormpayMock::FormBody.parse(
        "amount=12500&currency=USD&reference=op_1&recipient%5Btype%5D=card&" \
        "recipient%5Bcard_number%5D=4242424242424242&tags%5B%5D=a&tags%5B%5D=b",
        schema
      )

      assert_equal 12_500, parsed.fetch("amount")
      assert_equal({ "type" => "card", "card_number" => "4242424242424242" }, parsed.fetch("recipient"))
      assert_equal %w[a b], parsed.fetch("tags")
      assert_empty FormpayMock::Validator.call(schema, parsed)
      assert_equal "12x", FormpayMock::FormBody.parse("amount=12x", schema).fetch("amount")
      refute_empty FormpayMock::Validator.call(schema, FormpayMock::FormBody.parse("amount=12x&currency=USD", schema))
    end
  ensure
    Object.send(:remove_const, :FormpayMock) if Object.const_defined?(:FormpayMock, false)
  end

  private

  def with_formpay_service
    Dir.mktmpdir("paycompiler-form") do |directory|
      context = ConformanceFixture.context("formpay")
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
