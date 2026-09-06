# frozen_string_literal: true

require_relative "test_helper"

class MoneyAmountTest < Minitest::Test
  def test_scales_only_exactly_representable_minor_units
    amount = PayCompiler::Money::Amount.new("19.99")

    assert_equal 1_999, amount.scaled_integer(100)
    assert_raises(PayCompiler::Money::InexactAmount) { PayCompiler::Money::Amount.new("19.999").scaled_integer(100) }
  end

  def test_formats_fixed_width_without_rounding
    assert_equal "19.990", PayCompiler::Money::Amount.new("19.99").fixed_decimal(3)
    assert_raises(PayCompiler::Money::InexactAmount) { PayCompiler::Money::Amount.new("19.999").fixed_decimal(2) }
  end

  def test_rejects_missing_non_positive_non_finite_and_binary_float_amounts
    [nil, "", "0", "-1", "NaN", "Infinity", 19.99].each do |value|
      assert_raises(PayCompiler::Money::InvalidAmount, value.inspect) do
        PayCompiler::Money::Amount.new(value)
      end
    end
  end

  def test_provider_amount_accepts_zero_without_weakening_request_amounts
    assert_equal BigDecimal("0"), PayCompiler::Money::ProviderAmount.new("0").decimal
    assert_raises(PayCompiler::Money::InvalidAmount) { PayCompiler::Money::Amount.new("0") }
    assert_raises(PayCompiler::Money::InvalidAmount) { PayCompiler::Money::ProviderAmount.new("-0.01") }
  end

  def test_amount_text_and_exponent_are_bounded
    assert_raises(PayCompiler::Money::InvalidAmount) do
      PayCompiler::Money::Amount.new("1" * 257)
    end
    assert_raises(PayCompiler::Money::InvalidAmount) do
      PayCompiler::Money::Amount.new("1e257")
    end
    assert_raises(PayCompiler::Money::InvalidAmount) do
      PayCompiler::Money::Amount.new(" 19.99")
    end
    assert_raises(PayCompiler::Money::InvalidAmount) do
      PayCompiler::Money::Amount.new("1").fixed_decimal(257)
    end
  end
end
