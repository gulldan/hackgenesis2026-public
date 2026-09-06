# frozen_string_literal: true

require "psych"
require_relative "test_helper"

class ExternalIdContractTest < Minitest::Test
  ROOT = EmissionFixture::ROOT

  def test_create_rejects_an_invalid_platform_operation_id_before_http
    Dir.mktmpdir("paycompiler-external-id") do |directory|
      document = Psych.safe_load(File.binread(File.join(ROOT, "docs/provider_api.yaml")), aliases: false)
      document.dig("components", "schemas", "CreatePayoutRequest", "properties", "external_id").delete("maxLength")
      document.dig("components", "schemas", "WebhookPayload", "properties")["event_id"] = { "type" => "string" }
      document.dig("paths", "/payouts", "post", "parameters").reject! do |parameter|
        parameter["$ref"].to_s.end_with?("/IdempotencyKey")
      end
      spec_path = File.join(directory, "provider.yaml")
      File.binwrite(spec_path, Psych.dump(document))

      generated = PayCompiler::Application::GenerateIntegration.new.call(
        spec_path: spec_path,
        provider_name: "external_id_pay",
        profile: PayCompiler::Domain::TargetProfile.load(
          File.join(ROOT, "profiles/space_payments.v1.yml")
        ),
        output_dir: File.join(directory, "generated")
      )
      assert_predicate generated, :success?, generated.diagnostics.join("\n")

      context = PayCompiler::Emission::Context.new(generated.compilation)
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      load generated.artifacts.fetch("conformance/platform_contract.rb")
      load generated.artifacts.fetch(context.service_filename)
      service = Provider.const_get("#{context.provider_class}Service").new
      calls = 0
      service.define_singleton_method(:perform_request) do |*args, **kwargs|
        calls += 1
        Struct.new(:code, :body, :headers).new("500", "{}", {})
      end

      [nil, true, false, 1.5, {}, []].each do |identifier|
        result = service.create_request(
          amount: BigDecimal("1500"), currency: "RUB", id: identifier,
          payout_requisite: { sbp: { phone: "79001234567" } }
        )

        refute_predicate result, :ok?, identifier.inspect
        assert_equal "external_id_invalid", result.message, identifier.inspect
      end
      assert_equal 0, calls

      [true, false, 1.5, { "id" => "nested" }, ["id"]].each do |identifier|
        result = service.fetch_status(id: "op-status", provider_operation_id: identifier)

        refute_predicate result, :ok?, identifier.inspect
        assert_equal "provider_operation_id_invalid", result.message, identifier.inspect
      end
      assert_equal 0, calls

      secret = "callback-contract-secret"
      ENV["#{context.env_prefix}_CALLBACK_SECRET"] = secret
      [true, false, 1.5, { "id" => "nested" }, ["id"]].each do |identifier|
        raw_body = JSON.generate(event: "payout.completed", payout_id: identifier, status: "completed")
        signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)
        result = service.process_callback(
          raw_body: raw_body,
          headers: { "X-NovaPay-Signature" => signature }
        )

        refute_predicate result, :ok?, identifier.inspect
        assert_equal "provider.callback_correlation_invalid", result.message, identifier.inspect
      end

      [true, false, 1.5, { "id" => "nested" }, ["id"]].each do |identifier|
        raw_body = JSON.generate(
          event: "payout.completed", payout_id: "np-callback", external_id: identifier, status: "completed"
        )
        signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)
        result = service.process_callback(
          raw_body: raw_body,
          headers: { "X-NovaPay-Signature" => signature }
        )

        refute_predicate result, :ok?, identifier.inspect
        assert_equal "provider.callback_platform_correlation_invalid", result.message, identifier.inspect
      end

      [true, false, 1.5, { "id" => "nested" }, ["id"]].each do |identifier|
        raw_body = JSON.generate(
          event: "payout.completed", event_id: identifier, payout_id: "np-callback", status: "completed"
        )
        signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)
        result = service.process_callback(
          raw_body: raw_body,
          headers: { "X-NovaPay-Signature" => signature }
        )

        refute_predicate result, :ok?, identifier.inspect
        assert_equal "provider.callback_delivery_id_invalid", result.message, identifier.inspect
      end
    ensure
      ENV.delete("#{context.env_prefix}_CALLBACK_SECRET") if defined?(context) && context
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    end
  end
end
