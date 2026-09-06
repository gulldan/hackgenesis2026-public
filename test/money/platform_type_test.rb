# frozen_string_literal: true

require_relative "test_helper"

class MoneyPlatformTypeTest < Minitest::Test
  def test_parses_the_target_profile_nominal_money_type
    type = PayCompiler::Money::PlatformType.parse("Money<RUB,major,decimal>")

    assert_equal "RUB", type.currency
    assert_equal :major, type.scale
    assert_equal :decimal, type.representation
  end

  def test_rejects_an_unrecognised_declaration
    assert_nil PayCompiler::Money::PlatformType.parse("Decimal")
  end
end
