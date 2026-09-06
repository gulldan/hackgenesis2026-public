# frozen_string_literal: true

require "psych"
require_relative "test_helper"

# PG-BODY: the compiled request contract used to wrap the create payload only.
# Every other outgoing body - the one an addressed action sends, and the one
# fetch_status sends when the provider asks for its identifier in JSON rather
# than in the path - left for the network without being checked against the
# schema the operation itself declares.
#
# The reference specification puts the status in the path, so the gap needs a
# provider that posts its status request. Everything else about the spec is
# unchanged, which keeps the difference between the two trees to the one thing
# under test.
class OutgoingBodyContractTest < Minitest::Test
  ROOT = EmissionFixture::ROOT
  SPEC_PATH = File.join(ROOT, "docs/provider_api.yaml")
  PROFILE_PATH = File.join(ROOT, "profiles/space_payments.v1.yml")
  PROVIDER_ID = "np_7f3a9b2c"

  def setup
    @profile = PayCompiler::Domain::TargetProfile.load(PROFILE_PATH)
  end

  # The specification declares merchant_id required; nothing in the platform
  # contract supplies it, so the compiled body omits it. Sending it anyway is
  # what PG-BODY describes.
  def test_a_status_body_missing_a_required_field_does_not_reach_transport
    with_post_status_service(required: %w[payout_id merchant_id]) do |service|
      calls = record_requests(service)

      result = service.fetch_status(operation)

      refute_predicate result, :ok?
      assert_equal "unprocessable_entity", result.status
      assert_equal "provider.request_invalid", result.message
      assert_includes result[:detail].to_s, "merchant_id"
      assert_empty calls
    end
  end

  # The same body, reached through the logical action table instead of through
  # fetch_status. Both call sites build it with build_status_request_payload.
  def test_an_addressed_action_body_missing_a_required_field_does_not_reach_transport
    with_post_status_service(required: %w[payout_id merchant_id]) do |service|
      calls = record_requests(service)

      result = service.create_request(operation, "status")

      refute_predicate result, :ok?
      assert_equal "unprocessable_entity", result.status
      assert_equal "provider.request_invalid", result.message
      assert_includes result[:detail].to_s, "merchant_id"
      assert_empty calls
    end
  end

  # A provider that numbers its operations gets an integer, or gets nothing.
  def test_a_status_body_of_the_wrong_json_type_does_not_reach_transport
    with_post_status_service(required: %w[payout_id], payout_id_type: "integer") do |service|
      calls = record_requests(service)

      result = service.fetch_status(operation)

      refute_predicate result, :ok?
      assert_equal "unprocessable_entity", result.status
      assert_equal "provider.request_invalid", result.message
      assert_includes result[:detail].to_s, "payout_id"
      assert_empty calls
    end
  end

  # The contract refuses what the specification refuses and nothing else: a
  # body that satisfies the declared schema still goes out, over both paths,
  # and the cancel that never had a body still reaches its endpoint.
  def test_a_valid_status_body_and_a_bodyless_cancel_still_reach_transport
    with_post_status_service(required: %w[payout_id]) do |service|
      calls = record_requests(service)

      assert_predicate service.fetch_status(operation), :ok?
      assert_predicate service.create_request(operation, "status"), :ok?
      assert_predicate service.create_request(operation, "cancel"), :ok?

      assert_equal 3, calls.length
      assert_equal({ "payout_id" => PROVIDER_ID }, calls.fetch(0).fetch(:payload))
      assert_equal({ "payout_id" => PROVIDER_ID }, calls.fetch(1).fetch(:payload))
      assert_nil calls.fetch(2).fetch(:payload)
      assert_equal "/payouts/#{PROVIDER_ID}/cancel", calls.fetch(2).fetch(:path)
    end
  end

  # The reference specification puts the status identifier in the path and
  # declares no request body for it. Compiling no contract must not turn into
  # refusing every status poll.
  def test_a_status_operation_without_a_declared_body_sends_none_and_is_not_refused
    Dir.mktmpdir("paycompiler-path-status") do |directory|
      with_generated_service(generate(SPEC_PATH, provider: "novapay_path_status", output: directory)) do |service|
        calls = record_requests(service)

        assert_predicate service.fetch_status(operation), :ok?
        assert_predicate service.create_request(operation, "cancel"), :ok?

        assert_equal [nil, nil], calls.map { |call| call.fetch(:payload) }
      end
    end
  end

  private

  def operation
    {
      amount: BigDecimal("1500"),
      currency: "RUB",
      id: "op_1",
      provider_operation_id: PROVIDER_ID,
      payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
    }
  end

  def record_requests(service)
    calls = []
    body = JSON.generate(
      id: PROVIDER_ID, external_id: "op_1", status: "completed", amount: 150_000, currency: "RUB"
    )
    response = Struct.new(:code, :body, :headers).new("200", body, {})
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
      response
    end
    calls
  end

  # The reference specification with its GET status replaced by a POST that
  # carries the provider's identifier in the body.
  def post_status_document(required:, payout_id_type:)
    document = Psych.safe_load(File.binread(SPEC_PATH), aliases: false)
    paths = document.fetch("paths")
    responses = paths.fetch("/payouts/{payout_id}").fetch("get").fetch("responses")
    properties = { "payout_id" => { "type" => payout_id_type } }
    properties["merchant_id"] = { "type" => "string" } if required.include?("merchant_id")
    paths.delete("/payouts/{payout_id}")
    paths["/payouts/status"] = {
      "post" => {
        "tags" => ["Payouts"],
        "summary" => "Получить статус выплаты",
        "operationId" => "getPayoutStatus",
        "security" => [{ "ApiKeyAuth" => [] }],
        "requestBody" => {
          "required" => true,
          "content" => {
            "application/json" => {
              "schema" => { "type" => "object", "required" => required, "properties" => properties }
            }
          }
        },
        "responses" => responses
      }
    }
    document
  end

  def with_post_status_service(required:, payout_id_type: "string", &block)
    Dir.mktmpdir("paycompiler-outgoing-body") do |directory|
      spec_path = File.join(directory, "post-status.yaml")
      File.binwrite(spec_path, Psych.dump(post_status_document(required: required, payout_id_type: payout_id_type)))
      with_generated_service(generate(spec_path, provider: "postpay", output: directory), &block)
    end
  end

  def generate(spec_path, provider:, output:)
    result = PayCompiler::Application::GenerateIntegration.new.call(
      spec_path: spec_path,
      provider_name: provider,
      profile: @profile,
      output_dir: File.join(output, "generated")
    )
    assert_predicate result, :success?, result.diagnostics.map(&:message).join("\n")
    result
  end

  def with_generated_service(generated)
    context = PayCompiler::Emission::Context.new(generated.compilation)
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    load generated.artifacts.fetch("conformance/platform_contract.rb")
    load generated.artifacts.fetch(context.service_filename)
    yield Provider.const_get("#{context.provider_class}Service").new
  ensure
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
  end
end
