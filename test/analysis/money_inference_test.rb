# frozen_string_literal: true

require_relative "test_helper"

# A money representation is not complete until it also states how wide the
# provider's own contract says the value is: "150.0" and "150.00" are the same
# number and different strings, and the provider validates the string.
class AnalysisMoneyInferenceTest < Minitest::Test
  def test_nested_money_is_bounded_and_ambiguous_siblings_are_not_selected_by_order
    nested = string_amount(pattern: '^\\d+\\.\\d{2}$')
    5.times { nested = { "type" => "object", "properties" => { "payload" => nested } } }
    mapping, = AnalysisFixture.infer(nested)
    assert_equal :object, mapping[:provider_representation]
    assert_equal :decimal_string, mapping[:amount_representation]
    ambiguous = { "type" => "object", "properties" => { "left" => nested, "right" => nested } }
    mapping, = AnalysisFixture.infer(ambiguous)
    assert_nil mapping[:request_field]
    20.times { nested = { "type" => "object", "properties" => { "payload" => nested } } }
    mapping, = AnalysisFixture.infer(nested)
    assert_nil mapping[:request_field]
  end

  # `amount` and `sum` name money; `value` on its own does not. A metadata or
  # custom-field block carries a `{key, value}` pair, and counting that `value`
  # as a second amount candidate made the whole search ambiguous - so a
  # document that states its amount perfectly clearly compiled to no money
  # contract at all and blocked the integration on a question it had answered.
  def test_a_metadata_value_key_is_not_a_second_amount_candidate
    mapping, _diagnostics = AnalysisFixture.infer({
      "type" => "object",
      "properties" => {
        "payment" => {
          "type" => "object",
          "properties" => {
            "amount" => { "type" => "integer", "description" => "Amount in minor units" },
            "reference" => { "type" => "string" }
          }
        },
        "currency" => { "type" => "string", "enum" => ["EUR"] },
        "metadata" => {
          "type" => "object",
          "properties" => { "key" => { "type" => "string" }, "value" => { "type" => "string" } }
        }
      }
    })

    assert_equal "amount", mapping[:request_field]
    assert_equal "#{AnalysisFixture::POINTER}/requestBody/properties/payment/properties/amount",
      mapping[:source_pointer]
  end

  # The discrimination is about evidence, not about the word: a `value` the
  # document describes as a number is a real candidate, and two real candidates
  # still leave the question open instead of guessing an answer.
  def test_a_second_numeric_value_candidate_still_blocks
    mapping, diagnostics = AnalysisFixture.infer({
      "type" => "object",
      "properties" => {
        "payment" => { "type" => "object", "properties" => { "amount" => { "type" => "integer" } } },
        "scoring" => { "type" => "object", "properties" => { "value" => { "type" => "number" } } }
      }
    })

    assert_nil mapping[:request_field]
    assert_includes diagnostics.map(&:code), "MONEY-UNIT-UNRESOLVED"
  end

  def test_decimal_places_come_from_the_amount_pattern
    mapping, _diagnostics = AnalysisFixture.infer(string_amount(pattern: '^\d+\.\d{2}$'))

    assert_equal :decimal_string, mapping[:provider_representation]
    assert_equal 2, mapping[:decimal_places]
  end

  def test_decimal_places_read_a_repeated_class_as_well_as_a_quantifier
    mapping, _diagnostics = AnalysisFixture.infer(string_amount(pattern: '^[0-9]+\.[0-9][0-9][0-9]$'))

    assert_equal 3, mapping[:decimal_places]
  end

  def test_decimal_places_fall_back_to_multiple_of
    schema = string_amount(pattern: nil, description: "Amount in major units")
    schema["properties"]["amount"]["multipleOf"] = 0.01
    mapping, _diagnostics = AnalysisFixture.infer(schema)

    assert_equal 2, mapping[:decimal_places]
  end

  # A range of widths is a family of formats, not one; the compiler reports it
  # rather than picking an end of the range.
  def test_an_ambiguous_width_is_reported_instead_of_guessed
    mapping, diagnostics = AnalysisFixture.infer(string_amount(pattern: '^\d+\.\d{1,4}$'))

    assert_nil mapping[:decimal_places]
    assert_includes diagnostics.map(&:code), "MONEY-FORMAT-UNRESOLVED"
  end

  def test_an_unconstrained_money_object_can_use_the_currency_width_contract
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "description" => "Amount in major units" },
        "currency" => { "type" => "string", "enum" => ["RUB"] }
      )
    )

    assert_equal :decimal_string, mapping[:amount_representation]
    assert_nil mapping[:decimal_places]
    refute_includes diagnostics.map(&:code), "MONEY-FORMAT-UNRESOLVED"
  end

  def test_an_exponent_default_is_not_a_runtime_contract
    mapping, diagnostics = AnalysisFixture.infer(money_object(exponent: { "type" => "integer", "default" => 2 }))

    assert_equal :object, mapping[:provider_representation]
    assert_equal :dynamic, mapping[:provider_scale]
    assert mapping[:dynamic]
    assert_equal({ "value" => "value", "currency" => "currency", "exponent" => "exponent" }, mapping[:object_fields])
    assert_nil mapping[:default_exponent]
    assert_includes diagnostics.map(&:code), "MONEY-EXPONENT-UNRESOLVED"
  end

  def test_an_example_is_not_a_runtime_exponent_contract
    mapping, diagnostics = AnalysisFixture.infer(money_object(exponent: { "type" => "integer", "example" => 2 }))

    assert_nil mapping[:default_exponent]
    assert_includes diagnostics.map(&:code), "MONEY-EXPONENT-UNRESOLVED"
  end

  def test_a_single_admissible_exponent_counts_as_a_declaration
    mapping, _diagnostics = AnalysisFixture.infer(
      money_object(exponent: { "type" => "integer", "minimum" => 3, "maximum" => 3 })
    )

    assert_equal 3, mapping[:default_exponent]
  end

  def test_a_money_object_without_a_declared_exponent_is_reported
    mapping, diagnostics = AnalysisFixture.infer(
      money_object(exponent: { "type" => "integer", "minimum" => 0, "maximum" => 4 })
    )

    assert_nil mapping[:default_exponent]
    assert_includes diagnostics.map(&:code), "MONEY-EXPONENT-UNRESOLVED"
  end

  def test_integer_minor_units_carry_no_width
    schema = {
      "type" => "object",
      "properties" => {
        "amount" => { "type" => "integer", "description" => "Amount in kopecks" },
        "currency" => { "type" => "string", "enum" => ["RUB"] }
      }
    }
    mapping, _diagnostics = AnalysisFixture.infer(schema)

    assert_equal :integer, mapping[:provider_representation]
    assert_equal 100, mapping[:factor]
    refute mapping.key?(:decimal_places)
  end

  # --- the money object is recognised by role, not by a fixed field list ----

  def test_a_money_object_needs_no_exponent_to_be_recognised
    mapping, _diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => '^\d+\.\d{2}$' },
        "currency" => { "type" => "string", "enum" => ["RUB"], "example" => "RUB" }
      )
    )

    assert_equal :object, mapping[:provider_representation]
    assert_equal :decimal_string, mapping[:amount_representation]
    assert_equal({ "value" => "value", "currency" => "currency" }, mapping[:object_fields])
    assert_equal 2, mapping[:decimal_places]
    assert_equal "RUB", mapping[:default_currency]
    assert_equal :major, mapping[:provider_scale]
  end

  # The width of a decimal string comes from the same three signals wherever
  # the string lives; examples are deliberately not runtime constraints.
  def test_a_decimal_string_object_takes_its_width_from_the_amount_members_pattern
    mapping, _diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => '^\\d+\\.\\d{3}$' },
        "currency" => { "type" => "string", "enum" => %w[BHD KWD] }
      )
    )

    assert_equal 3, mapping[:decimal_places]
    assert_equal "MULTI", mapping[:currency]
  end

  def test_an_integer_money_object_in_minor_units_carries_the_currency_exponent
    mapping, _diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "integer", "description" => "The numeric value of the amount, in minor units." },
        "currency" => { "type" => "string" }
      )
    )

    assert_equal :object, mapping[:provider_representation]
    assert_equal :integer_minor, mapping[:amount_representation]
    assert_equal :dynamic, mapping[:provider_scale]
    assert_nil mapping[:default_exponent]
    refute mapping[:object_fields].key?("exponent")
  end

  # `allOf: [Money, {description: ...}]` is composition, not indirection.
  def test_a_money_object_composed_with_allof_is_still_a_money_object
    mapping, _diagnostics = AnalysisFixture.infer(
      {
        "type" => "object",
        "properties" => {
          "amount" => {
            "allOf" => [
              {
                "type" => "object",
                "properties" => {
                  "value" => { "type" => "string", "pattern" => '^\d+\.\d{2}$' },
                  "currency" => { "type" => "string", "enum" => ["RUB"] }
                }
              },
              { "description" => "Payment amount." }
            ]
          }
        }
      }
    )

    assert_equal :object, mapping[:provider_representation]
    assert_equal :decimal_string, mapping[:amount_representation]
  end

  # The rule that keeps a request body from being mistaken for the money
  # object nested inside it: a money object carries nothing but money roles.
  def test_a_request_body_with_a_sibling_currency_is_not_a_money_object
    schema = {
      "type" => "object",
      "properties" => {
        "amount" => { "type" => "string", "pattern" => '^\\d+\\.\\d{2}$', "description" => "Decimal amount in major units" },
        "currency" => { "type" => "string", "enum" => ["EUR"] },
        "merchant_reference" => { "type" => "string" }
      }
    }
    mapping, _diagnostics = AnalysisFixture.infer(schema)

    assert_equal :decimal_string, mapping[:provider_representation]
    refute mapping.key?(:object_fields)
  end

  def test_an_object_whose_amount_states_no_unit_is_reported_not_guessed
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped("value" => { "type" => "integer" }, "currency" => { "type" => "string" })
    )

    assert_equal :unresolved, mapping[:provenance].decision
    refute mapping.key?(:object_fields)
    assert_includes diagnostics.map(&:code), "MONEY-OBJECT-UNRESOLVED"
  end

  def test_a_decimal_number_money_object_without_unit_evidence_is_reported_not_guessed
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "number" },
        "currency" => { "type" => "string", "enum" => ["RUB"] }
      )
    )

    assert_equal :unresolved, mapping[:provenance].decision
    refute mapping.key?(:object_fields)
    assert_includes diagnostics.map(&:code), "MONEY-OBJECT-UNRESOLVED"
    assert_includes diagnostics.map(&:code), "MONEY-UNIT-UNRESOLVED"
    refute_includes diagnostics.map(&:code), "MONEY-OBJECT-001"
  end

  def test_a_decimal_number_money_object_preserves_explicit_major_unit_evidence
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "number", "description" => "Amount in major units" },
        "currency" => { "type" => "string", "enum" => ["RUB"] }
      )
    )

    assert_equal :explicit, mapping[:provenance].decision
    assert_equal :major, mapping[:provider_scale]
    assert_equal :decimal, mapping[:amount_representation]
    assert_equal 1, mapping[:factor]
    refute_includes diagnostics.map(&:code), "MONEY-UNIT-UNRESOLVED"
  end

  def test_a_decimal_number_money_object_preserves_explicit_minor_unit_evidence
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "number", "description" => "Amount in minor units" },
        "currency" => { "type" => "string", "enum" => ["RUB"] }
      )
    )

    assert_equal :explicit, mapping[:provenance].decision
    assert_equal :dynamic, mapping[:provider_scale]
    assert_equal :integer_minor, mapping[:amount_representation]
    refute_includes diagnostics.map(&:code), "MONEY-UNIT-UNRESOLVED"
  end

  def test_a_decimal_number_money_object_accepts_an_explicit_fractional_step
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "number", "multipleOf" => 0.01 },
        "currency" => { "type" => "string", "enum" => ["RUB"] }
      )
    )

    assert_equal :explicit, mapping[:provenance].decision
    assert_equal :major, mapping[:provider_scale]
    assert_equal :decimal, mapping[:amount_representation]
    refute_includes diagnostics.map(&:code), "MONEY-UNIT-UNRESOLVED"
  end

  # The provider's own field names survive to the mapping; the role keys are
  # the compiler's vocabulary, the values are the provider's.
  def test_the_provider_names_its_own_object_fields
    mapping, _diagnostics = AnalysisFixture.infer(
      wrapped(
        "minor_units" => { "type" => "integer", "description" => "amount in cents" },
        "currency_code" => { "type" => "string", "const" => "GBP" },
        "decimals" => { "type" => "integer", "const" => 2 }
      )
    )

    assert_equal(
      { "value" => "minor_units", "currency" => "currency_code", "exponent" => "decimals" },
      mapping[:object_fields]
    )
    assert_equal 2, mapping[:default_exponent]
    assert_equal "GBP", mapping[:default_currency]
  end

  def test_minor_unit_factor_comes_from_the_declared_currency
    jpy, = AnalysisFixture.infer(integer_minor_amount("JPY"))
    bhd, = AnalysisFixture.infer(integer_minor_amount("BHD"))

    assert_equal 1, jpy[:factor]
    assert_equal 1_000, bhd[:factor]
  end

  def test_unknown_currency_has_no_invented_minor_unit_factor
    mapping, diagnostics = AnalysisFixture.infer(integer_minor_amount("ZZZ"))

    assert_equal :dynamic, mapping[:provider_scale]
    assert_nil mapping[:factor]
    assert diagnostics.find { |entry| entry.code == "MONEY-CURRENCY-INVALID" }&.error?
  end

  def test_currency_example_is_not_a_runtime_default
    mapping, = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => '^\d+\.\d{2}$' },
        "currency" => { "type" => "string", "example" => "USD" }
      )
    )

    assert_equal "UNKNOWN", mapping[:currency]
    assert_nil mapping[:default_currency]
    assert_empty mapping[:allowed_currencies]
  end

  def test_currency_default_is_not_a_runtime_contract
    mapping, = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => '^\d+\.\d{2}$' },
        "currency" => { "type" => "string", "default" => "USD" }
      )
    )

    assert_equal "UNKNOWN", mapping[:currency]
    assert_nil mapping[:default_currency]
    assert_empty mapping[:allowed_currencies]
  end

  def test_lowercase_currency_enum_is_not_silently_uppercased
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => '^\d+\.\d{2}$' },
        "currency" => { "type" => "string", "enum" => ["usd"] }
      )
    )

    assert_equal "UNKNOWN", mapping[:currency]
    assert_nil mapping[:default_currency]
    assert_empty mapping[:allowed_currencies]
    diagnostic = diagnostics.find { |entry| entry.code == "MONEY-CURRENCY-INVALID" }
    refute_nil diagnostic
    assert diagnostic.error?
    assert_equal "usd", diagnostic.details.fetch(:invalid_values).first.fetch(:value)
  end

  def test_unregistered_currency_in_a_mixed_enum_blocks_the_contract
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => '^\d+\.\d{2}$' },
        "currency" => { "type" => "string", "enum" => ["RUB", "ZZZ"] }
      )
    )

    assert_equal ["RUB"], mapping[:allowed_currencies]
    diagnostic = diagnostics.find { |entry| entry.code == "MONEY-CURRENCY-INVALID" }
    refute_nil diagnostic
    assert diagnostic.error?
    assert_equal "ZZZ", diagnostic.details.fetch(:invalid_values).first.fetch(:value)
  end

  def test_lowercase_currency_const_is_not_promoted_to_a_default
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => '^\d+\.\d{2}$' },
        "currency" => { "type" => "string", "const" => "usd" }
      )
    )

    assert_equal "UNKNOWN", mapping[:currency]
    assert_nil mapping[:default_currency]
    assert_empty mapping[:allowed_currencies]
    assert diagnostics.find { |entry| entry.code == "MONEY-CURRENCY-INVALID" }&.error?
  end

  def test_currency_const_and_enum_must_describe_the_same_wire_value
    mapping, diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => '^\d+\.\d{2}$' },
        "currency" => { "type" => "string", "enum" => ["EUR"], "const" => "USD" }
      )
    )

    assert_equal "UNKNOWN", mapping[:currency]
    assert_nil mapping[:default_currency]
    assert_empty mapping[:allowed_currencies]
    diagnostic = diagnostics.find { |entry| entry.code == "MONEY-CURRENCY-INVALID" }
    assert diagnostic&.error?
    assert_includes diagnostic.details.fetch(:invalid_values).map { |entry| entry.fetch(:reason) },
      "currency const must also be admitted by enum"
  end

  # --- where the representation is read from --------------------------------

  # The create request is the authority on how the provider writes money. When
  # nothing creates a payment - PayPal's payments API is the live example - the
  # generated service still decodes amounts out of the status response, and the
  # response is then the only statement of the same contract. Reading nothing
  # at all is what produced a service that demanded an exponent no part of the
  # specification mentions.
  def test_the_status_response_states_the_representation_when_nothing_creates_a_payment
    mapping, diagnostics = AnalysisFixture.infer_from_operations(
      [AnalysisFixture.status_operation(paypal_shaped_response)]
    )

    assert_equal :object, mapping[:provider_representation]
    assert_equal :decimal_string, mapping[:amount_representation]
    assert_equal({ "value" => "value", "currency" => "currency_code" }, mapping[:object_fields])
    assert_nil mapping[:default_exponent]
    assert_includes diagnostics.map(&:code), "MONEY-OBJECT-001"
  end

  # ...and only then. A specification that does create payments keeps stating
  # its money contract in the request it sends, whatever its responses say.
  def test_a_create_request_still_wins_over_a_response
    create = AnalysisFixture.operation(string_amount(pattern: '^\\d+\\.\\d{2}$'))
    status = AnalysisFixture.status_operation(paypal_shaped_response)
    mapping, _diagnostics = AnalysisFixture.infer_from_operations([status, create])

    assert_equal :decimal_string, mapping[:provider_representation]
    assert_equal "amount", mapping[:request_field]
    refute mapping.key?(:object_fields)
  end

  # --- what may keep the amount company -------------------------------------

  # PayPal's `amount` is `{currency_code, value, breakdown}`. The breakdown
  # describes the same amount from another angle; it is not a field beside it,
  # and refusing the whole object over it costs the representation.
  def test_a_structured_detail_member_does_not_disqualify_a_money_object
    mapping, _diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => "^((-?[0-9]+)|(-?([0-9]+)?[.][0-9]+))$" },
        "currency_code" => { "type" => "string", "example" => "USD" },
        "breakdown" => { "type" => "object", "properties" => { "item_total" => { "type" => "string" } } }
      )
    )

    assert_equal :object, mapping[:provider_representation]
    assert_equal({ "value" => "value", "currency" => "currency_code" }, mapping[:object_fields])
    assert_equal :decimal_string, mapping[:amount_representation]
  end

  def test_a_scalar_member_beside_the_amount_still_disqualifies_it
    mapping, _diagnostics = AnalysisFixture.infer(
      wrapped(
        "value" => { "type" => "string", "pattern" => '^\\d+\\.\\d{2}$' },
        "currency" => { "type" => "string", "example" => "EUR" },
        "order_id" => { "type" => "string" }
      )
    )

    refute mapping.key?(:object_fields)
  end

  # A pattern that admits a decimal point between digits says the amount is a
  # major-unit decimal: an integer count of minor units would never admit one.
  # Providers write that pattern with escapes or with character classes, and
  # the difference is notation, not contract.
  def test_a_character_class_pattern_states_a_fractional_amount_too
    mapping, _diagnostics = AnalysisFixture.infer(
      string_amount(pattern: "^((-?[0-9]+)|(-?([0-9]+)?[.][0-9]+))$", description: "The value")
    )

    assert_equal :decimal_string, mapping[:provider_representation]
    assert_equal :major, mapping[:provider_scale]
    assert_equal 1, mapping[:factor]
  end

  # ...and a pattern with no point at all still says nothing about the unit.
  def test_an_integer_only_pattern_is_not_evidence_of_a_decimal
    mapping, diagnostics = AnalysisFixture.infer(
      string_amount(pattern: "^[0-9]{1,10}$", description: "The value")
    )

    assert_equal :unresolved, mapping[:provenance].decision
    assert_includes diagnostics.map(&:code), "MONEY-UNIT-UNRESOLVED"
  end

  # Providers state the unit wherever it suited them to write the sentence. The
  # enclosing schema is one of those places, and the field is still silent, so
  # the reading is offered as an assumption rather than applied as an inference.
  def test_a_unit_stated_by_the_enclosing_schema_is_assumed_not_inferred
    schema = bare_integer_amount
    schema["description"] = "Payout request. Every amount is given in minor units."
    mapping, diagnostics = AnalysisFixture.infer(schema)

    assert_equal :assumed, mapping[:provenance].decision
    assert_equal :unknown, mapping[:provider_scale], "an assumption is applied by the decision layer, not here"
    unit = only(diagnostics, "MONEY-UNIT-UNRESOLVED")
    assert_equal "minor", unit.details[:assumed_unit]
    assert_match(/schema around amount/, unit.details[:evidence_source])
    assert_match(/given in minor units/, unit.details[:excerpt])
  end

  # The whole-API description is the weakest source the compiler reads, and the
  # commonest one: several vendor documents say "minor units" once, at the top.
  def test_a_unit_stated_only_by_the_api_description_is_assumed
    mapping, diagnostics = AnalysisFixture.infer(
      bare_integer_amount,
      document: {
        "openapi" => "3.0.3",
        "info" => { "description" => "Amounts are expressed in the smallest currency unit." },
        "paths" => {}
      }
    )

    assert_equal :assumed, mapping[:provenance].decision
    assert_equal "minor", only(diagnostics, "MONEY-UNIT-UNRESOLVED").details[:assumed_unit]
  end

  # Two readings of one sentence are equally strong, so neither wins. The
  # compiler quotes both and keeps the question open.
  def test_evidence_that_names_both_units_is_not_assumed_away
    schema = bare_integer_amount
    schema["description"] = "Amounts are in minor units, except where stated in whole currency units."
    mapping, diagnostics = AnalysisFixture.infer(schema)

    assert_equal :unresolved, mapping[:provenance].decision
    unit = only(diagnostics, "MONEY-UNIT-UNRESOLVED")
    assert_nil unit.details[:assumed_unit]
    assert_match(/minor units/, unit.details[:minor_excerpt])
    assert_match(/whole currency units/, unit.details[:major_excerpt])
  end

  # Nothing said the unit anywhere. That is the case the whole axis exists for.
  def test_silence_everywhere_stays_an_open_question
    mapping, diagnostics = AnalysisFixture.infer(bare_integer_amount)

    assert_equal :unresolved, mapping[:provenance].decision
    assert_nil only(diagnostics, "MONEY-UNIT-UNRESOLVED").details[:assumed_unit]
  end

  # `cents?` unanchored also matches "knowledgecenter", "percentage" and
  # "recent". That read a minor-unit contract out of a documentation URL, and it
  # got worse the moment the search widened past the field's own description.
  def test_a_unit_word_inside_a_longer_word_is_not_evidence
    schema = bare_integer_amount
    schema["properties"]["amount"]["description"] =
      "The total amount. See https://knowledgecenter.example.com/percentages for recent changes."
    mapping, _diagnostics = AnalysisFixture.infer(schema)

    assert_equal :unresolved, mapping[:provenance].decision
  end

  private

  def only(diagnostics, code)
    matching = diagnostics.select { |diagnostic| diagnostic.code == code }
    assert_equal 1, matching.length, "expected exactly one #{code} in #{diagnostics.map(&:code).inspect}"
    matching.first
  end

  def bare_integer_amount
    {
      "type" => "object",
      "properties" => {
        "amount" => { "type" => "integer", "description" => "The amount to transfer." },
        "currency" => { "type" => "string", "enum" => ["EUR"] }
      }
    }
  end

  def paypal_shaped_response
    {
      "200" => {
        "description" => "ok",
        "content" => {
          "application/json" => {
            "schema" => {
              "type" => "object",
              "properties" => {
                "id" => { "type" => "string" },
                "amount" => {
                  "type" => "object",
                  "properties" => {
                    "currency_code" => { "type" => "string" },
                    "value" => { "type" => "string", "pattern" => "^((-?[0-9]+)|(-?([0-9]+)?[.][0-9]+))$" }
                  }
                }
              }
            }
          }
        }
      }
    }
  end

  def wrapped(properties)
    {
      "type" => "object",
      "properties" => {
        "amount" => { "type" => "object", "properties" => properties }
      }
    }
  end

  def string_amount(pattern:, description: "Decimal amount in major units")
    amount = { "type" => "string", "description" => description }
    amount["pattern"] = pattern if pattern

    {
      "type" => "object",
      "properties" => {
        "amount" => amount,
        "currency" => { "type" => "string", "enum" => ["EUR"] }
      }
    }
  end

  def money_object(exponent:)
    {
      "type" => "object",
      "properties" => {
        "money" => {
          "type" => "object",
          "properties" => {
            "value" => { "type" => "integer" },
            "currency" => { "type" => "string", "enum" => ["USD", "EUR"] },
            "exponent" => exponent
          }
        }
      }
    }
  end

  def integer_minor_amount(currency)
    {
      "type" => "object",
      "properties" => {
        "amount" => { "type" => "integer", "description" => "Amount in minor units" },
        "currency" => { "type" => "string", "enum" => [currency] }
      }
    }
  end
end
