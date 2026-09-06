# frozen_string_literal: true

require "psych"
require_relative "test_helper"

class StatuslessCreateTest < Minitest::Test
  ROOT = EmissionFixture::ROOT

  def test_successful_create_without_a_status_field_returns_conservative_in_progress
    Dir.mktmpdir("paycompiler-statusless-create") do |directory|
      spec_path = write_statusless_create_spec(directory)
      compilation = compile(spec_path)
      context = PayCompiler::Emission::Context.new(compilation)

      assert_nil context.response_status_path(context.create_operation)
      assert_equal "in_progress", context.response_status_default(context.create_operation)

      with_generated_service(compilation, directory) do |service|
        response = Struct.new(:code, :body, :headers).new(
          "201",
          JSON.generate(
            id: "np-statusless", external_id: "op-statusless", amount: 150_000, currency: "RUB"
          ),
          {}
        )
        service.define_singleton_method(:perform_request) { |*args, **kwargs| response }

        result = service.create_request(
          amount: BigDecimal("1500"),
          currency: "RUB",
          id: "op-statusless",
          payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
        )

        assert result.ok?, result.inspect
        assert_equal "in_progress", result[:status]
        assert_equal "np-statusless", result[:provider_operation_id]
      end
    end
  end

  private

  def compile(spec_path)
    profile = PayCompiler::Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: spec_path,
      provider_name: "nova_pay_statusless",
      profile: profile,
      optimize: false
    )
    assert_predicate result, :success?, result.diagnostics.join("\n")
    result.compilation
  end

  def write_statusless_create_spec(directory)
    document = Psych.safe_load(File.binread(File.join(ROOT, "docs/provider_api.yaml")), aliases: false)
    schema = Marshal.load(Marshal.dump(document.dig("components", "schemas", "PayoutResponse")))
    schema.fetch("properties").delete("status")
    Array(schema["required"]).delete("status")
    document.fetch("components").fetch("schemas")["CreatePayoutResponse"] = schema

    responses = document.dig("paths", "/payouts", "post", "responses")
    %w[201 409].each do |status|
      responses.fetch(status).fetch("content").fetch("application/json")["schema"] = {
        "$ref" => "#/components/schemas/CreatePayoutResponse"
      }
    end

    path = File.join(directory, "provider.yaml")
    File.binwrite(path, Psych.dump(document))
    path
  end

  def with_generated_service(compilation, directory)
    context = PayCompiler::Emission::Context.new(compilation)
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
