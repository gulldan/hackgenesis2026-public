# frozen_string_literal: true

require_relative "test_helper"

class MoneyCurrencyRegistryTest < Minitest::Test
  def setup
    @registry = PayCompiler::Money::CurrencyRegistry.new
  end

  def test_iso_minor_unit_exponents_are_currency_specific
    assert_equal 0, @registry.fetch_exponent("JPY")
    assert_equal 0, @registry.fetch_exponent("UYI")
    assert_equal 2, @registry.fetch_exponent("USD")
    assert_equal 2, @registry.fetch_exponent("XCG")
    assert_equal 2, @registry.fetch_exponent("VES")
    assert_equal 2, @registry.fetch_exponent("KPW")
    assert_equal 3, @registry.fetch_exponent("BHD")
    assert_equal 3, @registry.fetch_exponent("KWD")
  end

  def test_historical_codes_remain_decodable_for_existing_provider_records
    assert_equal 2, @registry.fetch_exponent("ANG")
    assert_equal 2, @registry.fetch_exponent("BGN")
  end

  # ISO 4217 does not settle these five, and neither does anything else the
  # compiler can read. They are absent from the table until an operator records
  # an exponent, and no string anybody typed can stand in for that answer.
  def test_a_contested_exponent_is_absent_until_it_is_recorded
    %w[CLP CNH CVE IDR ISK].each do |currency|
      assert_nil @registry.exponent(currency), currency
      assert @registry.contested?(currency), currency
      assert @registry.known?(currency), currency
      refute @registry.table.key?(currency), currency
      assert_raises(PayCompiler::Money::UnknownCurrency) { @registry.fetch_exponent(currency) }
    end

    recorded = { "ISK" => 2, "CLP" => 2 }

    assert_equal 2, @registry.fetch_exponent("ISK", overrides: recorded)
    assert_equal 2, @registry.table(overrides: recorded).fetch("CLP")
    assert_equal 2, @registry.exponent("USD", overrides: recorded), "an override settles one currency, not the table"
  end

  # Every candidate carries the reason to pick it, because that is what the
  # operator is asked to choose between.
  def test_contested_currencies_offer_documented_candidates
    assert_equal [0, 2], @registry.candidates("ISK").keys.sort
    assert_match(/ISO 4217/, @registry.candidates("ISK").fetch(0))
    assert_match(/two decimals/i, @registry.candidates("ISK").fetch(2))
    assert_nil @registry.candidates("USD")
    refute @registry.contested?("USD")
  end

  # A recorded answer that is not an exponent settles nothing: the currency
  # stays unresolved and the money path keeps refusing it.
  def test_an_unusable_override_does_not_bind_an_exponent
    assert_nil @registry.exponent("ISK", overrides: { "ISK" => "two" })
    assert_nil @registry.exponent("ISK", overrides: { "ISK" => 42 })
  end

  def test_unknown_or_malformed_currency_fails_closed
    assert_raises(PayCompiler::Money::UnknownCurrency) { @registry.fetch_exponent("ZZZ") }
    assert_raises(PayCompiler::Money::UnknownCurrency) { @registry.fetch_exponent("usd") }
    assert_raises(PayCompiler::Money::UnknownCurrency) { @registry.fetch_exponent(nil) }
  end

  def test_registry_is_extensible_without_changing_conversion_code
    registry = PayCompiler::Money::CurrencyRegistry.new(
      exponents: { "XTS" => 5 },
      contested: { "XXX" => { 1 => "one decimal, per the sandbox contract" } }
    )

    assert_equal 5, registry.fetch_exponent("XTS")
    assert_nil registry.exponent("XXX")
    assert_equal 1, registry.fetch_exponent("XXX", overrides: { "XXX" => 1 })
  end
end
