# frozen_string_literal: true

require "psych"
require_relative "test_helper"

# Schema bounds on the request amount become executable create preconditions,
# in platform units. OpenAPI has two spellings for an exclusive bound - 3.0 and
# Swagger 2.0 say `exclusiveMaximum: true` next to `maximum`, 3.1 says
# `exclusiveMaximum: 2000000` and carries the bound itself - and both have to
# compile to the same refusal, on both ends of the range. `multipleOf` is the
# third half of the same contract.
class AmountBoundsTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)

  # docs/provider_api.yaml declares the amount in kopecks with minimum 100000,
  # so the compiled money scale is 100 and one provider minor unit is 0.01 RUB.
  MINOR = BigDecimal("0.01")

  def test_an_amount_above_the_declared_maximum_does_not_reach_transport
    with_bounded_service("maximum" => 2_000_000) do |service|
      assert_refused service, BigDecimal("25000"), "amount_too_high"
    end
  end

  def test_an_amount_on_the_declared_inclusive_maximum_is_accepted
    with_bounded_service("maximum" => 2_000_000) do |service|
      assert_accepted service, BigDecimal("20000")
    end
  end

  def test_an_oas_30_boolean_exclusive_maximum_refuses_the_boundary_amount
    with_bounded_service("maximum" => 2_000_000, "exclusiveMaximum" => true) do |service|
      assert_refused service, BigDecimal("20000"), "amount_too_high"
      assert_refused service, BigDecimal("20000") + MINOR, "amount_too_high"
      assert_accepted service, BigDecimal("20000") - MINOR
    end
  end

  # A specification is free to declare both spellings. Whichever is tighter has
  # to win: taking the exclusive one on sight published a floor below the one
  # the provider declared and let an under-minimum payout reach transport.
  def test_the_tighter_of_two_declared_floors_wins
    with_bounded_service("minimum" => 500_000, "exclusiveMinimum" => 100_000) do |service|
      assert_refused service, BigDecimal("2000"), "amount_too_low"
      assert_refused service, BigDecimal("4999.99"), "amount_too_low"
      assert_accepted service, BigDecimal("5000")
    end
  end

  def test_the_tighter_of_two_declared_ceilings_wins
    with_bounded_service("maximum" => 1_500_000, "exclusiveMaximum" => 2_000_000) do |service|
      assert_refused service, BigDecimal("18000"), "amount_too_high"
      assert_accepted service, BigDecimal("15000")
    end
  end

  def test_an_exclusive_floor_still_wins_when_it_is_the_tighter_one
    with_bounded_service("minimum" => 100_000, "exclusiveMinimum" => 500_000) do |service|
      assert_refused service, BigDecimal("5000"), "amount_too_low"
      assert_accepted service, BigDecimal("5000") + MINOR
    end
  end

  def test_an_oas_31_numeric_exclusive_maximum_refuses_the_boundary_amount
    with_bounded_service("maximum" => nil, "exclusiveMaximum" => 2_000_000) do |service|
      assert_refused service, BigDecimal("20000"), "amount_too_high"
      assert_refused service, BigDecimal("20000") + MINOR, "amount_too_high"
      assert_accepted service, BigDecimal("20000") - MINOR
    end
  end

  def test_an_amount_on_the_declared_inclusive_minimum_is_accepted
    with_bounded_service({}) do |service|
      assert_accepted service, BigDecimal("1000")
      assert_refused service, BigDecimal("1000") - MINOR, "amount_too_low"
    end
  end

  def test_an_oas_31_numeric_exclusive_minimum_refuses_the_boundary_amount
    with_bounded_service("minimum" => nil, "exclusiveMinimum" => 100_000) do |service|
      assert_refused service, BigDecimal("1000"), "amount_too_low"
      assert_refused service, BigDecimal("1000") - MINOR, "amount_too_low"
      assert_accepted service, BigDecimal("1000") + MINOR
    end
  end

  def test_an_oas_30_boolean_exclusive_minimum_refuses_the_boundary_amount
    with_bounded_service("minimum" => 100_000, "exclusiveMinimum" => true) do |service|
      assert_refused service, BigDecimal("1000"), "amount_too_low"
      assert_refused service, BigDecimal("1000") - MINOR, "amount_too_low"
      assert_accepted service, BigDecimal("1000") + MINOR
    end
  end

  # A boolean exclusive marker with no bound beside it states nothing, and must
  # not turn into a bound of its own.
  def test_a_boolean_exclusive_marker_without_a_bound_declares_nothing
    with_bounded_service("minimum" => nil, "exclusiveMinimum" => true, "exclusiveMaximum" => true) do |service|
      assert_accepted service, BigDecimal("1")
    end
  end

  # multipleOf 100 kopecks is a step of one whole rouble in platform units.
  def test_an_amount_off_the_declared_multiple_does_not_reach_transport
    with_bounded_service("multipleOf" => 100) do |service|
      assert_accepted service, BigDecimal("1500")
      assert_refused service, BigDecimal("1500") + MINOR, "amount_not_multiple"
      assert_refused service, BigDecimal("1500") - MINOR, "amount_not_multiple"
    end
  end

  # multipleOf 10 kopecks is a step of 0.1 RUB, and 1500.3 sits exactly on it.
  # In binary floating point it does not: `1500.3 % 0.1` is 0.0999..., so a
  # float comparison would refuse a legal amount.
  def test_a_multiple_is_compared_in_decimal_not_binary_floating_point
    with_bounded_service("multipleOf" => 10) do |service|
      assert_accepted service, BigDecimal("1500.3")
      assert_refused service, BigDecimal("1500.35"), "amount_not_multiple"
    end
  end

  private

  def assert_accepted(service, amount)
    @calls.clear
    result = service.create_request(operation_with(amount), "sbp")

    assert result.ok?, "#{amount.to_s('F')}: #{result}"
    assert_equal 1, @calls.length, amount.to_s("F")
  end

  def assert_refused(service, amount, message)
    @calls.clear
    result = service.create_request(operation_with(amount), "sbp")

    refute result.ok?, "#{amount.to_s('F')} was accepted"
    assert_equal message, result.message
    assert_empty @calls, amount.to_s("F")
  end

  def operation_with(amount)
    {
      amount: amount,
      currency: "RUB",
      id: "op_bound",
      payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
    }
  end

  # `constraints` is merged into the create request's amount schema; a nil value
  # removes the keyword the flagship specification already declares.
  def with_bounded_service(constraints)
    Dir.mktmpdir("paycompiler-amount-bounds") do |directory|
      spec_path = File.join(directory, "spec.yaml")
      document = Psych.safe_load(File.binread(File.join(ROOT, "docs/provider_api.yaml")), aliases: true)
      amount = document["components"]["schemas"]["CreatePayoutRequest"]["properties"]["amount"]
      constraints.each { |key, value| value.nil? ? amount.delete(key) : amount[key] = value }
      File.binwrite(spec_path, Psych.dump(document))
      profile = PayCompiler::Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
      compiled = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: spec_path,
        provider_name: "nova_pay",
        profile: profile
      )
      raise compiled.diagnostics.map(&:message).join("\n") unless compiled.success?

      context = PayCompiler::Emission::Context.new(compiled.compilation, strict_mir: true)
      service_path = File.join(directory, context.service_filename)
      harness_path = File.join(directory, "platform_contract.rb")
      File.write(service_path, PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      File.write(harness_path, PayCompiler::Conformance::HarnessRenderer.new(context).render)
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      load harness_path
      load service_path
      service = Provider.const_get("#{context.provider_class}Service").new
      @calls = record_requests(service)
      yield service
    ensure
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    end
  end

  RESPONSE = Struct.new(:code, :body, :headers)

  # The provider echoes the amount and reference it was sent, so an accepted
  # amount is judged by the compiled preconditions rather than by a canned body
  # that only matches one of them.
  def record_requests(service)
    calls = []
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
      sent = payload.is_a?(Hash) ? payload : {}
      body = {
        id: "np-1",
        external_id: sent["external_id"],
        status: "pending",
        amount: sent["amount"],
        currency: sent["currency"]
      }
      RESPONSE.new("201", JSON.generate(body), {})
    end
    calls
  end
end
