# frozen_string_literal: true

require_relative "test_helper"

require "bigdecimal"
require "pay_compiler"
require_relative "../support/target_profile_fixture"

# The backend's money encoding is not a guess made from raw schemas: it is the
# money conversion instruction the middle end lowered, read back out of MIR.
# These tests hold the emitted constants, the emitted codec and the emitted
# field mappings to that instruction, for every reference specification and for
# a compilation that carries no lowered program at all.
class EmissionMoneyEncodingTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  REFERENCE_SPECS = {
    "novapay" => "docs/provider_api.yaml",
    "fintrail" => "docs/specs/fintrail.yaml",
    "steppepay" => "docs/specs/steppepay.yaml",
    "cascade" => "docs/specs/cascade.yaml"
  }.freeze

  # Vendor documents whose money is an object without an exponent member: the
  # two shapes the three-field rule used to miss entirely.
  VENDOR_SPECS = {
    "yookassa" => "docs/specs/real/yookassa.yaml",
    "adyen" => "docs/specs/real/adyen_payout_v68.yaml"
  }.freeze
  PROFILE_CURRENCIES = {
    "novapay" => "RUB", "fintrail" => "EUR", "steppepay" => "KZT",
    "cascade" => "USD", "yookassa" => "RUB", "adyen" => "USD"
  }.freeze

  class << self
    def reference_cache
      @reference_cache ||= {}
    end
  end

  # --- the encoding comes from the lowered instruction ----------------------

  def test_each_reference_encoding_matches_its_lowered_money_instruction
    REFERENCE_SPECS.each_key do |provider|
      context = reference(provider)
      instruction = money_instruction(provider)

      assert instruction, "#{provider}: no money conversion was lowered"
      assert_equal instruction.opcode.to_s, context.money_encoding["opcode"], provider

      assert(instruction.arguments[:exact], provider)
    end
  end

  def test_scale_factor_is_the_lowered_factor_not_a_schema_guess
    context = reference("novapay")

    assert_equal "scale", context.money_encoding["opcode"]
    assert_equal "100.0", context.money_scale
    assert_equal "integer", context.money_representation
    assert_equal 15_000, context.encode_money(BigDecimal("150"), { "currency" => "RUB" })
  end

  def test_round_integer_lowers_to_a_whole_unit_integer
    context = reference("steppepay")

    assert_equal "round_integer", context.money_encoding["opcode"]
    assert_equal "1.0", context.money_scale
    assert_equal "integer", context.money_representation
    assert_raises(PayCompiler::Money::InexactAmount) do
      context.encode_money(BigDecimal("150.4"), { "currency" => currency_for(context) })
    end
  end

  # --- decimal strings carry the width the provider's pattern demands -------

  def test_decimal_string_width_comes_from_the_amount_pattern
    context = reference("fintrail")

    assert_equal "format_decimal", context.money_encoding["opcode"]
    assert_equal "decimal_string", context.money_representation
    assert_equal 2, context.money_decimal_places
    attributes = { "currency" => currency_for(context) }
    assert_equal "150.00", context.encode_money(BigDecimal("150"), attributes)
    assert_equal "0.05", context.encode_money(BigDecimal("0.05"), attributes)
  end

  # The bug this replaces: BigDecimal#to_s("F") prints "150.0" and the provider
  # answers with a real HTTP 422 against its own pattern.
  def test_encoded_amount_satisfies_the_providers_own_pattern
    context = reference("fintrail")
    pattern = Regexp.new(context.amount_pattern)

    ["1", "150", "0.05", "19.99", "1234.5"].each do |amount|
      encoded = context.encode_money(BigDecimal(amount), { "currency" => currency_for(context) })

      assert_match pattern, encoded, "#{encoded} does not satisfy #{context.amount_pattern}"
    end
  end

  # --- money objects with a runtime exponent --------------------------------

  def test_money_object_encoding_is_taken_from_the_lowered_instruction
    context = reference("cascade")

    assert_equal "money_object", context.money_encoding["opcode"]
    assert_equal "object", context.money_representation
    assert_equal "currency", context.money_exponent_path
    assert_nil context.money_default_exponent
    assert_equal({ "value" => "value", "currency" => "currency", "exponent" => "exponent" }, context.money_object_fields)
  end

  def test_money_object_reads_the_exponent_and_currency_off_the_operation
    context = reference("cascade")
    encoded = context.encode_money(BigDecimal("150"), { "currency" => "USD", "currency_exponent" => 2 })

    assert_equal({ "value" => 15_000, "currency" => "USD", "exponent" => 2 }, encoded)
    assert_equal "150.0", context.decode_money(encoded)
  end

  def test_money_object_requires_runtime_currency_instead_of_using_an_example
    context = reference("cascade")

    assert_raises(PayCompiler::Money::UnknownCurrency) { context.encode_money(BigDecimal("150")) }
  end

  # --- money objects that declare no exponent -------------------------------

  # YooKassa's Amount is {value: "1000.00", currency: "RUB"}: a money object
  # whose value is already a major-unit decimal string and which has no third
  # member. Writing an `exponent` key would invent a field the provider never
  # declared, and writing "100.0" would fail its own stated format.
  def test_a_money_object_without_an_exponent_encodes_a_fixed_width_string
    context = vendor("yookassa")

    assert_equal "money_object", context.money_encoding["opcode"]
    assert_equal "decimal_string", context.money_amount_representation
    assert_equal({ "value" => "value", "currency" => "currency" }, context.money_object_fields)
    assert_equal({ "value" => "100.00", "currency" => "RUB" }, context.encode_money(BigDecimal("100"), { "currency" => "RUB" }))
    eur_context = context_for("yookassa", "EUR")
    assert_equal({ "value" => "19.99", "currency" => "EUR" }, eur_context.encode_money(BigDecimal("19.99"), { "currency" => "EUR" }))
  end

  def test_a_decimal_string_money_object_round_trips_without_an_exponent
    context = vendor("yookassa")

    %w[1 100 19.99].each do |amount|
      encoded = context.encode_money(BigDecimal(amount), { "currency" => "RUB" })

      assert_equal BigDecimal(amount), BigDecimal(context.decode_money(encoded)), amount
    end
  end

  # Adyen's Amount is {value: <minor units>, currency: "EUR"} - an integer
  # scaled by the currency's exponent, with no field to carry that exponent.
  def test_a_money_object_in_minor_units_scales_without_writing_an_exponent
    context = context_for("adyen", "EUR")

    assert_equal "integer_minor", context.money_amount_representation
    assert_nil context.money_default_exponent
    encoded = context.encode_money(BigDecimal("100"), { "currency" => "EUR" })

    assert_equal 10_000, encoded.fetch("value")
    refute_includes encoded.keys, "exponent"
    assert_equal BigDecimal("100"), BigDecimal(context.decode_money(encoded))
  end

  def test_the_generated_service_encodes_money_objects_like_the_context
    VENDOR_SPECS.each_key do |provider|
      context = vendor(provider)
      service = load_service(provider)
      currency = provider == "adyen" ? "USD" : currency_for(context)
      operation = { "currency" => currency }

      %w[1 100 19.99].each do |amount|
        expected = context.encode_money(BigDecimal(amount), operation)

        assert_equal expected, service.send(:encode_money, BigDecimal(amount), operation), "#{provider}: #{amount}"
        assert_equal context.decode_money(expected, operation), service.send(:decode_money, expected, operation), "#{provider}: #{amount}"
      end
    end
  end

  # --- the codec is two-way, decimal, and explicitly rounded ----------------

  def test_every_representation_round_trips_through_its_inverse
    REFERENCE_SPECS.each_key do |provider|
      context = reference(provider)
      attributes = { "currency" => currency_for(context) }
      %w[1 150 1000 19.99].each do |amount|
        next if context.money_representation == "integer" && BigDecimal(amount).frac.nonzero? && context.money_scale == "1.0"
        round_trip = context.decode_money(context.encode_money(BigDecimal(amount), attributes), attributes)

        assert_equal BigDecimal(amount), BigDecimal(round_trip), "#{provider}: #{amount} did not survive the round trip"
      end
    end
  end

  def test_generated_codec_never_reaches_for_float
    REFERENCE_SPECS.each_key do |provider|
      source = generated_service(provider)
      codec = source[/  def encode_money.*?\n  def read_first/m]

      refute_nil codec, provider
      refute_match(/\.to_f\b|Float\(/, codec, provider)
      refute_match(/\.round\b/, codec, provider)
    end
  end

  def test_generated_service_encodes_exactly_like_the_context
    REFERENCE_SPECS.each_key do |provider|
      context = reference(provider)
      service = load_service(provider)
      operation = { "currency" => currency_for(context) }

      %w[1 150 19.99].each do |amount|
        next if context.money_representation == "integer" && context.money_scale == "1.0" && BigDecimal(amount).frac.nonzero?
        expected = context.encode_money(BigDecimal(amount), operation)

        assert_equal expected, service.send(:encode_money, BigDecimal(amount), operation), "#{provider}: #{amount}"
        assert_equal context.decode_money(expected, operation), service.send(:decode_money, expected, operation), "#{provider}: #{amount}"
      end
    end
  end

  # --- field mappings come from the lowered request object ------------------

  def test_field_mappings_come_from_the_lowered_request_object
    REFERENCE_SPECS.each_key do |provider|
      context = reference(provider)
      fields = payload_fields(provider)
      mapped = context.field_mappings.map(&:target) + context.unresolved_request_fields

      assert_equal fields.keys.map(&:to_s).sort, mapped.sort, provider
    end
  end

  def test_the_amount_mapping_carries_the_money_transform
    REFERENCE_SPECS.each_key do |provider|
      context = reference(provider)
      mapping = context.field_mappings.find { |field| field.source == "amount" }

      assert mapping, "#{provider}: nothing maps the platform amount"
      assert_equal "money", mapping.transform, provider
    end
  end

  # The bug this replaces: an unresolved lowering placeholder became a working
  # rule whose source path was the literal string "unresolved".
  def test_an_unresolved_lowering_placeholder_is_reported_not_mapped
    context = reference("cascade")

    assert_equal ["callback_url"], context.unresolved_request_fields
    assert_empty context.field_mappings.select { |field| field.target == "callback_url" }
    refute_includes context.field_mappings.map(&:source), "unresolved"

    diagnostic = context.diagnostics.find { |item| item["code"] == "FIELD-UNMAPPED-001" }

    assert diagnostic, "no diagnostic was raised for the unmapped field"
    assert_includes diagnostic["message"], "callback_url"
    assert_equal "warning", diagnostic["severity"]
    refute_includes generated_service("cascade"), '"source" => "unresolved"'
  end

  def test_providers_without_unresolved_fields_raise_no_such_diagnostic
    %w[novapay fintrail steppepay].each do |provider|
      context = reference(provider)

      assert_empty context.unresolved_request_fields, provider
      assert_nil context.diagnostics.find { |item| item["code"] == "FIELD-UNMAPPED-001" }, provider
    end
  end

  # --- a compilation without MIR keeps the previous behaviour ---------------

  def test_a_compilation_without_a_lowered_program_falls_back_to_the_mapping
    context = PayCompiler::Emission::Context.new(EmissionFixture.compilation)

    assert_empty context.money_encoding
    assert_equal "100.0", context.money_scale
    assert_equal "integer", context.money_representation
    assert_nil context.money_decimal_places
    assert_equal :half_up, context.money_rounding
    assert_empty context.unresolved_request_fields
    assert_equal 1_999, context.encode_money(BigDecimal("19.99"), { "currency" => "RUB" })
  end

  def test_a_compilation_without_mir_does_not_infer_a_unit_conversion
    source = EmissionFixture.compilation
    mappings = source.mappings.merge(
      money: {
        from_unit: "major",
        to_unit: "minor",
        provider_representation: "integer"
      }
    )
    context = PayCompiler::Emission::Context.new(FakeCompilation.new(**source.to_h.merge(mappings: mappings)))

    error = assert_raises(PayCompiler::Emission::InvalidCompilation) { context.money_scale }

    assert_includes error.message, "lowered MIR instruction"
  end

  # --- determinism ----------------------------------------------------------

  def test_the_same_compilation_emits_the_same_bytes
    REFERENCE_SPECS.each_key do |provider|
      compilation = compile(provider)
      first = render(PayCompiler::Emission::Context.new(compilation))
      second = render(PayCompiler::Emission::Context.new(compilation))

      assert_equal first, second, provider
    end
  end

  private

  def currency_for(context)
    context.platform_currency || context.currencies.first || context.money_default_currency ||
      raise("no declared currency for #{context.provider_name}")
  end

  def reference(provider)
    context_for(provider)
  end

  def vendor(provider)
    context_for(provider)
  end

  def context_for(provider, currency = PROFILE_CURRENCIES.fetch(provider))
    self.class.reference_cache["context/#{provider}/#{currency}"] ||=
      PayCompiler::Emission::Context.new(compile(provider, currency))
  end

  def spec_for(provider)
    REFERENCE_SPECS[provider] || VENDOR_SPECS.fetch(provider)
  end

  def compile(provider, currency = PROFILE_CURRENCIES.fetch(provider))
    self.class.reference_cache["compilation/#{provider}/#{currency}"] ||= begin
      profile = TargetProfileFixture.for_currency(currency)
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: File.join(ROOT, spec_for(provider)),
        provider_name: provider,
        profile: profile
      )
      raise "could not lower #{provider}: #{result.diagnostics.join(', ')}" unless result.compilation

      result.compilation
    end
  end

  def money_instruction(provider)
    opcodes = PayCompiler::Emission::Context::MONEY_OPCODES.keys
    compile(provider).mir.procedure(:create_request).instructions
      .find { |instruction| opcodes.include?(instruction.opcode.to_s) }
  end

  def payload_fields(provider)
    compile(provider).mir.procedure(:create_request).instructions
      .find { |instruction| instruction.opcode == :object }
      .arguments.fetch(:fields)
  end

  def render(context)
    PayCompiler::Emission::RubyServiceRenderer.new(context).render.content
  end

  def generated_service(provider)
    self.class.reference_cache["source/#{provider}"] ||= render(context_for(provider))
  end

  # The emitted service in isolation: only the two contract methods it probes
  # for are stubbed, so the codec runs exactly as generated.
  def load_service(provider)
    self.class.reference_cache["service/#{provider}"] ||= begin
      klass = Class.new do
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
      namespace.const_set(:BaseService, klass)
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      Object.const_set(:Provider, namespace)
      begin
        eval(generated_service(provider), TOPLEVEL_BINDING, "#{provider}_service.rb")
        namespace.const_get("#{PayCompiler::Emission::Support.class_name(provider)}Service").new
      ensure
        Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      end
    end
  end
end
