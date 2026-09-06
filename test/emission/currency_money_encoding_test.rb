# frozen_string_literal: true

require_relative "test_helper"

require "pay_compiler"
require_relative "../support/target_profile_fixture"

class CurrencyMoneyEncodingTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  PROFILE = File.join(ROOT, "profiles/space_payments.v1.yml")

  def test_real_adyen_minor_units_use_currency_specific_exponents
    { "JPY" => 10, "USD" => 1_000, "BHD" => 10_000, "KWD" => 10_000 }.each do |currency, expected|
      context = context_for("docs/specs/real/adyen_payout_v68.yaml", "adyen", currency)

      assert_equal expected, context.encode_money("10", { "currency" => currency }).fetch("value")
    end
  end

  # ISO 4217 gives ISK no minor unit and Adyen documents it with two, so the
  # compiler binds neither: without the operator's recorded exponent the
  # generated integration refuses ISK, and with it the amount scales by it.
  def test_a_contested_currency_scales_only_by_the_recorded_exponent
    refused = context_for("docs/specs/real/adyen_payout_v68.yaml", "adyen", "ISK")

    assert_raises(PayCompiler::Money::UnknownCurrency) do
      refused.encode_money("10", { "currency" => "ISK" })
    end

    recorded = context_for("docs/specs/real/adyen_payout_v68.yaml", "adyen", "ISK", exponents: { "ISK" => 2 })

    assert_equal 1_000, recorded.encode_money("10", { "currency" => "ISK" }).fetch("value")
  end

  def test_real_adyen_rejects_unknown_and_inexact_amounts
    context = context_for("docs/specs/real/adyen_payout_v68.yaml", "adyen", "USD")

    assert_raises(PayCompiler::Money::UnknownCurrency) do
      context.encode_money("10", { "currency" => "ZZZ" })
    end
    assert_raises(PayCompiler::Money::InexactAmount) do
      context.encode_money("10.001", { "currency" => "USD" })
    end
    assert_raises(PayCompiler::Money::UnknownCurrency) do
      context.encode_money("10", { "currency" => "usd" })
    end
  end

  def test_real_yookassa_decimal_strings_use_the_runtime_currency_width
    rub = context_for("docs/specs/real/yookassa.yaml", "yookassa", "RUB")
    usd = context_for("docs/specs/real/yookassa.yaml", "yookassa", "USD")

    assert_equal({ "value" => "100.00", "currency" => "RUB" }, rub.encode_money("100", { "currency" => "RUB" }))
    assert_equal({ "value" => "19.99", "currency" => "USD" }, usd.encode_money("19.99", { "currency" => "USD" }))
    assert_raises(PayCompiler::Money::UnknownCurrency) { rub.encode_money("100") }
  end

  def test_generated_service_rejects_invalid_money_before_http
    context = context_for("docs/specs/real/adyen_payout_v68.yaml", "adyen", "USD")
    service = load_service(context)
    service.define_singleton_method(:perform_request) { |*| raise "HTTP must not be reached" }

    invalid = [nil, "", "0", "-1", "NaN", "Infinity", 10.0, "10.001"]
    invalid.each do |amount|
      result = service.create_request({ "id" => "op-1", "amount" => amount, "currency" => "USD" })

      refute(result[:ok], amount.inspect)
    end
    result = service.create_request({ "id" => "op-1", "amount" => "10", "currency" => "ZZZ" })
    refute(result[:ok])
    result = service.create_request({ "id" => "op-1", "amount" => "10", "currency" => "usd" })
    refute(result[:ok])
  end

  def test_generated_json_preserves_schema_number_and_string_types
    numeric = load_service(decimal_number_context)
    number = numeric.send(:encode_money, "19.99", { "currency" => "RUB" })
    numeric_json = numeric.send(:generate_json, { "amount" => number })

    string_context = context_for("docs/specs/real/yookassa.yaml", "yookassa", "RUB")
    string_service = load_service(string_context)
    string = string_service.send(:encode_money, "19.99", { "currency" => "RUB" })
    string_json = string_service.send(:generate_json, { "amount" => string })

    assert_equal({ "amount" => BigDecimal("19.99") }, JSON.parse(numeric_json, decimal_class: BigDecimal))
    assert_equal "19.99", JSON.parse(string_json).dig("amount", "value")
    refute_includes numeric_json, '"19.99"'
  end

  def test_decimal_json_number_still_rejects_sub_minor_unit_amounts
    context = decimal_number_context
    service = load_service(context)

    assert_equal BigDecimal("19.99"), context.encode_money("19.99", { "currency" => "RUB" })
    assert_raises(PayCompiler::Money::InexactAmount) do
      context.encode_money("19.999", { "currency" => "RUB" })
    end
    assert_raises(service.class.const_get(:MoneyPrecisionError)) do
      service.send(:encode_money, "19.999", { "currency" => "RUB" })
    end
  end

  def test_provider_response_may_report_zero_but_request_may_not_send_it
    context = context_for("docs/specs/real/adyen_payout_v68.yaml", "adyen", "JPY")
    service = load_service(context)

    assert_equal "0.0", context.decode_money({ "value" => 0, "currency" => "JPY" })
    assert_equal "0.0", service.send(:decode_money, { "value" => 0, "currency" => "JPY" })
    assert_raises(PayCompiler::Money::InvalidAmount) do
      context.encode_money("0", { "currency" => "JPY" })
    end
  end

  private

  def decimal_number_context
    compilation = EmissionFixture.compilation
    mappings = compilation.mappings.merge(
      money: compilation.mappings.fetch(:money).merge(factor: 1, provider_representation: "decimal")
    )
    PayCompiler::Emission::Context.new(compilation.dup.tap { |copy| copy.mappings = mappings })
  end

  def load_service(context)
    base = Class.new do
      def check_conditions(_operation, _request_method = "create")
        success
      end

      def failure(status, message, details = {})
        EmissionContractResult.failed(status, message, details)
      end

      def success(payload = nil)
        EmissionContractResult.succeeded(payload)
      end
    end
    namespace = Module.new
    namespace.const_set(:Result, EmissionContractResult)
    namespace.const_set(:BaseService, base)
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    Object.const_set(:Provider, namespace)
    source = PayCompiler::Emission::RubyServiceRenderer.new(context).render.content
    eval(source, TOPLEVEL_BINDING, "generated_money_service.rb")
    namespace.const_get("#{PayCompiler::Emission::Support.class_name(context.provider_name)}Service").new
  ensure
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
  end

  # +exponents+ is what a recorded `currency_exponent` decision leaves on the
  # money mapping, which is the only thing that settles a contested currency.
  def context_for(relative_path, provider, currency, exponents: nil)
    @contexts ||= {}
    @contexts[[relative_path, provider, currency, exponents]] ||= begin
      source_path = File.join(ROOT, relative_path)
      ingestion = PayCompiler::Ingestion::Loader.call(source_path)
      hir = PayCompiler::Analysis::Analyzer.new(
        document: ingestion.document,
        source_path: source_path,
        provider_name: provider
      ).call
      if exponents
        money = hir.mappings.fetch(:money).merge(recorded_exponents: exponents)
        hir = hir.with(mappings: hir.mappings.merge(money: money))
      end
      profile = TargetProfileFixture.for_currency(currency)
      mir = PayCompiler::IR::Lowerer.new(hir, profile: profile).call
      compilation = PayCompiler::Compilation.new(
        provider_name: provider,
        source_path: source_path,
        spec_digest: ingestion.source_digest,
        profile: profile,
        hir: hir,
        mir: mir,
        operations: hir.operations,
        mappings: hir.mappings,
        diagnostics: hir.diagnostics,
        provenance: hir.provenance
      )
      PayCompiler::Emission::Context.new(compilation)
    end
  end
end
