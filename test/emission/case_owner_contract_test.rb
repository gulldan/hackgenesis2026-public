# frozen_string_literal: true

require "psych"
require_relative "test_helper"

# Three facts the Space Payments case owner stated about the platform contract,
# pinned as regressions because none of them is provable from the provider's
# OpenAPI document alone.
#
#   round 2.3  a failure code is an HTTP/platform-domain symbol; the i18n string
#              beside it carries the specific meaning.
#   round 1.4  there is no separate platform config for a provider: the address
#              comes from the OpenAPI document, the variable only overrides it.
#   round 2.5  a provider amount-limit error is a limit on THIS payout and the
#              payout is rejected as a validation failure, not handed to a human.
class CaseOwnerContractTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  # Every symbol the platform accepts as the first argument of `failure` is the
  # name of an HTTP status. `:configuration_error` was the one invented code.
  PLATFORM_FAILURE_CODES = %w[
    bad_request unauthorized forbidden not_found conflict unprocessable_entity
    too_many_requests internal_server_error not_implemented bad_gateway service_unavailable
  ].freeze

  # The document's two servers: sandbox is declared first, production second.
  PRODUCTION_SERVER = "https://api.novapay.example/v1"
  SANDBOX_SERVER = "https://api.sandbox.novapay.example/v1"

  def test_no_generated_failure_invents_a_code_outside_the_platform_domain
    codes = generated_source.scan(/emit_failure\(\s*:(\w+)/).flatten.uniq.sort

    refute_empty codes
    assert_equal [], codes - PLATFORM_FAILURE_CODES,
      "generated service emits failure codes the platform does not define"
  end

  # The six configuration failures are one platform code with three different
  # i18n strings; the string is what tells the operator which one happened.
  def test_the_configuration_failures_use_one_platform_code_and_stay_distinguishable
    sites = generated_source.scan(
      /emit_failure\(\s*:(\w+),\s*"(provider\.(?:configuration_invalid|callback_transition_\w+))"/
    )

    assert_equal 6, sites.length
    assert_equal ["internal_server_error"], sites.map(&:first).uniq
    assert_equal 3, sites.map(&:last).uniq.length
  end

  def test_a_broken_configuration_fails_with_the_platform_code_at_runtime
    with_generated_service do |service, context|
      with_env("#{context.env_prefix}_BASE_URL" => "://invalid") do
        result = service.create_request(payout_operation, "sbp")

        assert_predicate result, :failed?
        assert_equal "internal_server_error", result.status.to_s
        assert_equal "provider.configuration_invalid", result.message
      end
    end
  end

  # The document declares sandbox first and production second, and the case
  # brief's own reference does the same:
  #   ENV.fetch('NOVAPAY_BASE_URL', 'https://api.sandbox.novapay.example/v1')
  # So the compiled default is the first DECLARED server, not the first
  # alphabetically - which used to hand an unconfigured deployment the live host.
  def test_the_base_url_is_compiled_from_the_document_and_the_variable_only_overrides
    with_generated_service do |service, context|
      with_env("#{context.env_prefix}_BASE_URL" => nil) do
        assert_equal "#{SANDBOX_SERVER}/payouts", service.send(:build_uri, "/payouts").to_s
      end

      with_env("#{context.env_prefix}_BASE_URL" => PRODUCTION_SERVER) do
        assert_equal "#{PRODUCTION_SERVER}/payouts", service.send(:build_uri, "/payouts").to_s
      end
    end
  end

  # A relative server proves no origin, so there is nothing to compile a default
  # from. That has to stay a loud refusal instead of silently reaching somewhere.
  def test_a_document_without_a_usable_server_still_refuses_to_send
    with_generated_service(relative_server_specification) do |service, context|
      assert_empty service.class.const_get(:ALLOWED_PROVIDER_ORIGINS)

      with_env("#{context.env_prefix}_BASE_URL" => nil) do
        assert_raises(service.class.const_get(:ConfigurationError)) do
          service.send(:build_uri, "/payouts")
        end
      end
    end
  end

  # The provider's own code names the limit; the HTTP status it rides on is the
  # provider's choice and must not change the verdict.
  def test_a_provider_amount_limit_error_rejects_the_payout_as_validation
    with_generated_service do |service, _context|
      %w[400 402 422].each do |http_status|
        result = with_provider_error(service, http_status, "amount_limit_exceeded") do
          service.create_request(payout_operation, "sbp")
        end

        assert_predicate result, :failed?
        assert_equal "unprocessable_entity", result.status.to_s, http_status
        assert_equal "provider.reject", result.message, http_status
        assert_equal "amount_limit_exceeded", result.data[:provider_code], http_status
      end
    end
  end

  # Same rule on the paths that carry no unknown-outcome policy. A status poll of
  # a payout that may still be in flight must hand the platform a reconcile
  # signal, never a final validation rejection assembled from the provider code.
  def test_a_five_hundred_on_status_is_not_turned_into_a_final_rejection
    with_generated_service do |service, _context|
      result = with_provider_error(service, "500", "amount_limit_exceeded") do
        service.fetch_status(payout_operation.merge(provider_operation_id: "np_7f3a9b2c"))
      end

      assert_predicate result, :failed?
      refute_equal "unprocessable_entity", result.status.to_s,
        "a 5xx proves nothing about the payout, so it cannot become a validation rejection"
      refute_equal "provider.reject", result.message
    end
  end

  # The one deliberate difference from the canon, which INTEGRATION.md has to
  # state: a 5xx does not prove the payout was never created, so a create still
  # reconciles instead of declaring the payout rejected.
  def test_the_five_hundred_difference_is_stated_in_the_integration_guide
    with_generated_service do |service, _context|
      result = with_provider_error(service, "500", "amount_limit_exceeded") do
        service.create_request(payout_operation, "sbp")
      end

      assert_equal "provider.unknown_outcome", result.message
    end

    guide = PayCompiler::Emission::DocumentationRenderer.new(compiled_context).render
    assert_includes guide, "amount_limit_exceeded"
    assert_includes guide, "5xx"
  end

  private

  RESPONSE = Struct.new(:code, :body, :headers)

  def payout_operation
    {
      amount: BigDecimal("1500"), currency: "RUB", id: "op_case_owner",
      payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
    }
  end

  def with_provider_error(service, http_status, code)
    if service.singleton_class.method_defined?(:perform_request, false)
      service.singleton_class.send(:remove_method, :perform_request)
    end
    body = JSON.generate(error: { code: code, message: "limit" })
    service.define_singleton_method(:perform_request) do |*, **|
      RESPONSE.new(http_status, body, {})
    end
    yield
  end

  def compiled_context
    @compiled_context ||= PayCompiler::Emission::Context.new(
      EmissionFixture.production_compilation, strict_mir: true
    )
  end

  def generated_source
    @generated_source ||= PayCompiler::Emission::RubyServiceRenderer.new(compiled_context).render.content
  end

  # A specification whose only server is relative: declared, and unusable.
  def relative_server_specification
    document = Psych.safe_load(File.binread(File.join(ROOT, "docs/provider_api.yaml")), aliases: true)
    document["servers"] = [{ "url" => "/v1" }]
    Psych.dump(document)
  end

  def with_generated_service(specification = nil)
    Dir.mktmpdir("paycompiler-case-owner") do |directory|
      context = specification.nil? ? compiled_context : compiled_context_for(directory, specification)
      service_path = File.join(directory, context.service_filename)
      File.write(service_path, PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      Object.const_set(:Provider, Module.new)
      Provider.const_set(:BaseService, Class.new(EmissionContractBaseService))
      load service_path
      with_env(credential_environment(context)) do
        yield Provider.const_get("#{context.provider_class}Service").new, context
      end
    ensure
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    end
  end

  def compiled_context_for(directory, specification)
    spec_path = File.join(directory, "spec.yaml")
    File.binwrite(spec_path, specification)
    compiled = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: spec_path,
      provider_name: "nova_pay",
      profile: PayCompiler::Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
    )
    raise compiled.diagnostics.map(&:message).join("\n") unless compiled.success?

    PayCompiler::Emission::Context.new(compiled.compilation, strict_mir: true)
  end

  def credential_environment(context)
    values = {}
    context.operation_auth_plans.each_value do |authorization|
      authorization.fetch("credentials").each do |credential|
        values[credential.fetch("env")] = "test-provider-credential"
      end
    end
    values["#{context.env_prefix}_BASE_URL"] = nil
    values
  end

  def with_env(values)
    saved = values.keys.to_h { |name| [name, ENV.fetch(name, nil)] }
    values.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
    yield
  ensure
    saved.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end
end
