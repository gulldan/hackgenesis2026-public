# frozen_string_literal: true

require "yaml"
require "pay_compiler/domain/target_profile"

# Builds an explicit test-only target contract whose nominal Money currency is
# compatible with the provider fixture under test. Production and end-to-end
# tests continue to load profiles/space_payments.v1.yml unchanged.
module TargetProfileFixture
  ROOT = File.expand_path("../..", __dir__)
  PROFILE_PATH = File.join(ROOT, "profiles/space_payments.v1.yml")
  CURRENCY = /\A[A-Z]{3}\z/

  module_function

  def for_currency(currency)
    currency = currency.to_s.upcase
    raise ArgumentError, "test profile currency must be a three-letter ISO code" unless CURRENCY.match?(currency)

    profiles[currency] ||= build(currency)
  end

  def profiles
    @profiles ||= {}
  end
  private_class_method :profiles

  def build(currency)
    data = YAML.safe_load(
      File.binread(PROFILE_PATH),
      permitted_classes: [],
      permitted_symbols: [],
      aliases: false
    )
    amount = data.fetch("operation").fetch("amount")
    amount["type"] = amount.fetch("type").sub(/\AMoney<[^,]+,/, "Money<#{currency},")
    data["profile"] = "#{data.fetch('profile')}_test_#{currency.downcase}"
    PayCompiler::Domain::TargetProfile.new(path: PROFILE_PATH, data: data)
  end
  private_class_method :build
end
