# frozen_string_literal: true

require_relative "test_helper"

require "pay_compiler/emission/schema_examples"

# A provider that documents `"api_secret": "sk_live_..."` in an example is not
# describing a shape, it is publishing a key. The example is copied into
# fixtures.json, into the generated specs, into the mock provider and into the
# conformance runner, so the copy has to be stopped once, here, rather than
# four times in four renderers.
class EmissionSchemaExamplesTest < Minitest::Test
  Examples = PayCompiler::Emission::SchemaExamples
  Support = PayCompiler::Emission::Support
  Redactor = PayCompiler::Emission::CredentialSourceRedactor

  def test_a_credential_example_is_replaced_by_a_visible_marker
    payload = Examples.all(schema("api_secret" => { "type" => "string", "example" => "sk_live_abcdef" })).first

    assert_equal({ "api_secret" => "[REDACTED]" }, payload)
  end

  # An empty string would be indistinguishable from a provider that documents
  # an empty value, and would still be copied into a request the harness sends.
  def test_the_marker_is_a_marker_and_not_an_empty_value
    refute_empty Support::REDACTED
    assert_includes Support::REDACTED, "REDACTED"
  end

  def test_a_default_is_redacted_as_well_as_an_example
    payload = Examples.all(schema("password" => { "type" => "string", "default" => "hunter2" })).first

    assert_equal({ "password" => "[REDACTED]" }, payload)
  end

  # The whole-body example is the one the fuzzer caught: a media type object
  # carrying a mapping of credential names to live values.
  def test_a_whole_body_example_is_redacted_key_by_key
    media = {
      "schema" => schema("api_secret" => { "type" => "string" }, "order_id" => { "type" => "string" }),
      "example" => { "api_secret" => "sk_live_abcdef", "order_id" => "op_1" }
    }

    assert_equal({ "api_secret" => "[REDACTED]", "order_id" => "op_1" }, Examples.all(media).first)
  end

  def test_password_format_redacts_a_top_level_scalar_without_guessing_its_value
    schema = { "type" => "string", "format" => "password", "example" => "scalar-leak-canary" }

    assert_equal ["[REDACTED]"], Examples.all(schema)
  end

  def test_password_format_redacts_an_unknown_property_alias_in_a_whole_body_example
    media = {
      "schema" => schema(
        "auth_material" => { "type" => "string", "format" => "password" },
        "order_id" => { "type" => "string" }
      ),
      "example" => { "auth_material" => "alias-leak-canary", "order_id" => "op_1" }
    }

    assert_equal({ "auth_material" => "[REDACTED]", "order_id" => "op_1" }, Examples.all(media).first)
  end

  def test_named_examples_are_redacted_too
    media = {
      "schema" => schema("token" => { "type" => "string" }),
      "examples" => { "live" => { "value" => { "token" => "tok_live_abcdef" } } }
    }

    assert_equal([{ "token" => "[REDACTED]" }], Examples.all(media))
  end

  def test_redaction_reaches_a_nested_object
    example = { "auth" => { "client_secret" => "s3cr3t", "client_id" => "public" } }
    media = { "schema" => { "type" => "object" }, "example" => example }

    assert_equal({ "auth" => { "client_secret" => "[REDACTED]", "client_id" => "public" } }, Examples.all(media).first)
  end

  def test_payment_and_personal_data_are_replaced_with_shape_compatible_synthetic_values
    payload = Examples.all(
      schema(
        "card_number" => { "type" => "string", "example" => "4111111111111111" },
        "holder_name" => { "type" => "string", "example" => "John Smith" },
        "phone" => { "type" => "string", "example" => "79001234567" },
        "email" => { "type" => "string", "example" => "john@example.com" }
      )
    ).first

    assert_equal "4000000000000000", payload["card_number"]
    assert_equal "Test", payload["holder_name"]
    assert_equal "70000000000", payload["phone"]
    assert_equal "user@example.invalid", payload["email"]
    refute_includes payload.values, "4111111111111111"
    refute_includes payload.values, "John Smith"
  end

  def test_nested_card_and_address_fields_keep_their_parent_security_context
    media = {
      "schema" => schema(
        "payment_method" => {
          "type" => "object",
          "properties" => {
            "card" => {
              "type" => "object",
              "properties" => {
                "number" => { "type" => "string" },
                "holder" => { "type" => "string" }
              }
            }
          }
        },
        "billing_address" => {
          "type" => "object",
          "properties" => {
            "line1" => { "type" => "string" },
            "city" => { "type" => "string" }
          }
        }
      ),
      "example" => {
        "payment_method" => { "card" => { "number" => "4111111111111111", "holder" => "Jane Doe" } },
        "billing_address" => { "line1" => "123 Main St", "city" => "Tokyo" }
      }
    }

    payload = Examples.all(media).first
    serialized = JSON.generate(payload)

    assert_equal "4000000000000000", payload.dig("payment_method", "card", "number")
    assert_equal "Test", payload.dig("payment_method", "card", "holder")
    assert_equal "Test address", payload.dig("billing_address", "line1")
    assert_equal "Test address", payload.dig("billing_address", "city")
    %w[4111111111111111 Jane\ Doe 123\ Main\ St Tokyo].each do |private_value|
      refute_includes serialized, private_value
    end
  end

  def test_luhn_pan_detection_is_fail_closed_but_does_not_rewrite_explicit_identifiers
    payload = Examples.redact(
      "opaque_value" => "5105 1051 0510 5100",
      "zero_value" => "0000000000000",
      "transaction_id" => "5105105105105100"
    )

    assert_equal "5000 0000 0000 0000", payload.fetch("opaque_value")
    assert_equal "9000000000000", payload.fetch("zero_value")
    assert_equal "5105105105105100", payload.fetch("transaction_id")
  end

  def test_schema_format_protects_personal_data_with_an_unknown_field_name
    payload = Examples.all(
      schema("destination" => { "type" => "string", "format" => "email", "example" => "alice@example.com" })
    ).first

    assert_equal "user@example.invalid", payload.fetch("destination")
  end

  def test_metadata_redaction_uses_synthetic_values_for_known_personal_data_fields
    metadata = { "contact" => { "phone" => "79001234567", "note" => "safe" } }

    assert_equal({ "contact" => { "phone" => "70000000000", "note" => "safe" } }, Support.redact_sensitive(metadata))
  end

  def test_metadata_redaction_keeps_context_for_generic_card_and_address_leaves
    metadata = {
      "card" => { "number" => "4111111111111111", "holder" => "Jane Doe" },
      "shipping_address" => { "line1" => "123 Main St" }
    }

    sanitized = Support.redact_sensitive(metadata)

    assert_equal "4000000000000000", sanitized.dig("card", "number")
    assert_equal "Test", sanitized.dig("card", "holder")
    assert_equal "Test address", sanitized.dig("shipping_address", "line1")
  end

  # The rule has to be able to say no, or the fixtures it protects stop
  # working: a card token and an idempotency key are identifiers the generated
  # conformance run sends and the provider echoes back.
  def test_an_identifier_that_borrows_a_credential_word_survives
    payload = Examples.all(
      schema(
        "card_token" => { "type" => "string", "example" => "tok_9f2b" },
        "idempotency_key" => { "type" => "string", "example" => "6f1a-4c2b" },
        "public_key" => { "type" => "string", "example" => "-----BEGIN PUBLIC KEY-----" }
      )
    ).first

    assert_equal(
      { "card_token" => "tok_9f2b", "idempotency_key" => "6f1a-4c2b", "public_key" => "-----BEGIN PUBLIC KEY-----" },
      payload
    )
  end

  def test_the_vocabulary_reads_the_head_noun_and_its_qualifier
    %w[api_secret password client_secret access_token refresh_token private_key apiKey X-API-Key token cvv].each do |name|
      assert Support.sensitive_name?(name), "#{name} names a credential"
    end

    %w[card_token idempotency_key Idempotence-Key public_key payment_method_token
       confirmation_token cvcResult dateOfSignature amount currency merchant_reference].each do |name|
      refute Support.sensitive_name?(name), "#{name} names an identifier, not a credential"
    end
  end

  # A word that only names the shape of the value does not change what the
  # value is.
  def test_a_shape_suffix_does_not_hide_a_credential
    assert Support.sensitive_name?("secret_value")
    assert Support.sensitive_name?("api_key_base64")
  end

  # The report quotes the specification itself as evidence, so the same value
  # must not survive there either.
  def test_a_source_line_keeps_its_shape_and_loses_its_value
    assert_equal '        api_secret: "[REDACTED]"', Support.redact_source_line("        api_secret: sk_live_abcdef")
    assert_equal '    "password": "[REDACTED]",', Support.redact_source_line('    "password": "hunter2",')
    assert_equal "  amount: 1500", Support.redact_source_line("  amount: 1500")
    assert_equal "        card_token: tok_9f2b", Support.redact_source_line("        card_token: tok_9f2b")
  end

  # The key that names a credential is usually not on the line that carries
  # it: `api_secret:` opens a schema and the secret sits under it as an
  # `example`. Nesting is read from the indentation, and inside a credential
  # the members that carry a value are redacted while the ones that describe
  # its shape are left, so the excerpt still shows what it is for.
  def test_a_secret_nested_under_its_key_is_redacted_in_the_source_excerpt
    lines = <<~YAML.lines.map(&:chomp)
      properties:
        api_secret:
          type: string
          example: sk_live_abcdef
          default: sk_live_default
        card_token:
          type: string
          example: tok_9f2b
    YAML

    assert_equal(
      [
        "properties:",
        "  api_secret:",
        "    type: string",
        '    example: "[REDACTED]"',
        '    default: "[REDACTED]"',
        "  card_token:",
        "    type: string",
        "    example: tok_9f2b"
      ],
      Support.redact_source_lines(lines)
    )
  end

  def test_a_list_of_secret_values_is_redacted_entry_by_entry
    lines = ["api_secret:", "  enum:", "  - sk_live_1", "  - sk_live_2", "order_id:", "  enum:", "  - op_1"]

    assert_equal(
      ["api_secret:", "  enum:", '  - "[REDACTED]"', '  - "[REDACTED]"', "order_id:", "  enum:", "  - op_1"],
      Support.redact_source_lines(lines)
    )
  end

  # A minified JSON specification has no lines to nest, so the pairs on the
  # one line it has are redacted where they stand.
  def test_pairs_on_a_single_json_line_are_redacted_in_place
    assert_equal(
      ['{"api_secret":"[REDACTED]","order_id":"op_1"}'],
      Support.redact_source_lines(['{"api_secret":"sk_live_1","order_id":"op_1"}'])
    )
  end

  def test_password_format_protects_unknown_aliases_in_source_excerpts
    lines = <<~YAML.lines.map(&:chomp)
      properties:
        auth_material:
          example: alias-leak-canary
          type: string
          format: password
        order_id:
          example: op_1
    YAML

    redacted = Support.redact_source_lines(lines)

    refute_includes redacted.join("\n"), "alias-leak-canary"
    assert_includes redacted, '    example: "[REDACTED]"'
    assert_includes redacted, "    example: op_1"
  end

  def test_private_schema_markers_protect_unknown_aliases_in_source_excerpts
    lines = <<~YAML.lines.map(&:chomp)
      properties:
        destination:
          type: string
          format: email
          example: alice@example.com
        customer_blob:
          type: string
          x-pii: true
          default: private-customer-value
        order_id:
          example: op_1
    YAML

    redacted = Support.redact_source_lines(lines)
    rendered = redacted.join("\n")

    refute_includes rendered, "alice@example.com"
    refute_includes rendered, "private-customer-value"
    assert_includes rendered, "example: \"[REDACTED]\""
    assert_includes rendered, "default: \"[REDACTED]\""
    assert_includes rendered, "example: op_1"
  end

  def test_minified_password_schema_source_is_not_echoed_wholesale
    source = '{"type":"string","format":"password","example":"minified-leak-canary"}'

    redacted = Support.redact_source_lines([source]).first

    refute_includes redacted, "minified-leak-canary"
    assert_includes redacted, "[REDACTED]"
  end

  def test_nested_private_values_are_removed_from_yaml_and_minified_json_source
    yaml = <<~YAML.lines.map(&:chomp)
      card:
        number: '4111111111111111'
        holder: Jane Doe
      billing_address:
        line1: 123 Main St
    YAML
    json = '{"card":{"number":"4111111111111111","holder":"Jane Doe"},"billing_address":{"line1":"123 Main St"}}'

    yaml_redacted = Support.redact_source_lines(yaml).join("\n")
    json_redacted = Support.redact_source_lines([json]).first

    [yaml_redacted, json_redacted].each do |redacted|
      refute_includes redacted, "4111111111111111"
      refute_includes redacted, "Jane Doe"
      refute_includes redacted, "123 Main St"
    end
    assert_includes yaml_redacted, "[REDACTED]"
    assert_includes json_redacted, "4000000000000000"
  end

  # Redaction changes what an example says, so it must not change how often it
  # says it: the same input still produces the same bytes.
  def test_redaction_is_deterministic
    media = { "schema" => schema("api_secret" => { "type" => "string", "example" => "sk_live_1" }) }

    assert_equal Examples.all(media), Examples.all(media)
  end

  def test_credential_source_redaction_is_independent_of_sibling_order_and_format
    parameter = {
      "in" => "header", "schema" => { "example" => "review-header-canary", "type" => "string" },
      "name" => "X-Fuzz-Key"
    }
    public_parameter = { "name" => "external_id", "in" => "query", "example" => "op_public" }
    document = {
      "parameters" => [parameter, public_parameter],
      "components" => { "securitySchemes" => {
        "opaque" => { "x-example" => "review-scheme-canary", "type" => "apiKey", "name" => "X-Opaque", "in" => "header" }
      } }
    }
    [Psych.dump(document), JSON.generate(document), JSON.pretty_generate(document)].each do |source|
      redacted = Support.redact_source_lines(source.lines.map(&:chomp)).join("\n")

      refute_includes redacted, "review-header-canary"
      refute_includes redacted, "review-scheme-canary"
      assert_includes redacted, "op_public"
      assert_equal source.lines.length, redacted.lines.length
    end
  end

  def test_credential_redaction_preserves_source_lines_with_unicode_and_multiline_values
    source = <<~YAML
      title: Русский текст
      parameters:
      - schema:
          example: |-
            review-secret-line-one
            review-secret-line-two
        name: X-Fuzz-Key
        in: header
      public: visible
    YAML
    redacted = Support.redact_source_lines(source.lines.map(&:chomp)).join("\n")

    refute_includes redacted, "review-secret-line"
    assert_includes redacted, "Русский текст"
    assert_equal source.lines.length, redacted.lines.length
    assert_equal "public: visible", redacted.lines.last.chomp
  end

  # The offset walk exists only to place a marker. With nothing to redact the
  # source must come back untouched, and the walk must not run at all: on a
  # 6 MB specification with no credential examples it cost 18 seconds.
  def test_a_source_without_credentials_comes_back_byte_identical
    source = <<~YAML
      title: Русский текст
      paths:
        /payouts:
          post:
            parameters:
            - name: amount
              in: query
              example: 1500
    YAML

    assert_equal source, Redactor.call(source)
  end

  # The exact line-break regexp carries non-ASCII separators, which puts the
  # engine on its slow path. When the source has only "\n" or "\r\n" breaks,
  # each_line counts the same breaks Psych does. Both paths must agree on
  # every offset, and the fast one must still land the marker on the right
  # line after multibyte text.
  def test_credential_spans_take_the_fast_offsets_on_plain_and_crlf_sources
    ["\n", "\r\n"].each do |newline|
      source = ["title: Русский текст", "securitySchemes:", "  key:", "    type: apiKey",
                "    in: header", "    name: X-Api-Key", "    x-example: fast-path-secret",
                "public: visible"].join(newline) + newline
      redactor = Redactor.new(source)
      expected = [0]
      source.scan(Redactor::LINE_BREAK) { expected << Regexp.last_match.end(0) }

      assert redactor.send(:plain_line_breaks?), "#{newline.inspect} should take the fast path"
      assert_equal expected, redactor.send(:line_offsets), "offsets diverge for #{newline.inspect}"
      redacted = redactor.call
      refute_includes redacted, "fast-path-secret"
      assert_includes redacted, "public: visible"
      assert_equal source.count("\n"), redacted.count("\n")
    end
  end

  # Psych ends a line on a lone CR, on NEL and on the Unicode separators;
  # `String#lines` ends one only on "\n". One of these anywhere above a
  # credential used to move every span below it down by a line, so the marker
  # landed on an innocent line and the credential itself reached report.html.
  def test_credential_spans_survive_line_breaks_that_string_lines_does_not_see
    ["\r", "\u{0085}", "\u{2028}", "\u{2029}"].each do |separator|
      source = <<~YAML
        title: "one#{separator}two"
        parameters:
        - schema:
            example: exotic-break-canary
          name: X-Fuzz-Key
          in: header
        public: visible
      YAML

      assert_equal(
        [%(title: "one#{separator}two"), "parameters:", "- schema:", '    example: "[REDACTED]"',
         "  name: X-Fuzz-Key", "  in: header", "public: visible"],
        Support.redact_source_lines(source.lines.map(&:chomp)),
        "separator #{separator.inspect}"
      )
    end
  end

  # libyaml refuses a byte order mark before the document start, and the whole
  # span pass used to fall back to the untouched source when it did.
  def test_a_byte_order_mark_does_not_disable_credential_source_redaction
    source = "\u{FEFF}#{<<~YAML}"
      parameters:
      - schema:
          example: byte-order-mark-canary
        name: X-Fuzz-Key
        in: header
      public: visible
    YAML

    assert_equal(
      ["\u{FEFF}parameters:", "- schema:", '    example: "[REDACTED]"',
       "  name: X-Fuzz-Key", "  in: header", "public: visible"],
      Support.redact_source_lines(source.lines.map(&:chomp))
    )
  end

  # `x-example` is where OpenAPI 3.0 vendors put the example the specification
  # itself has no member for, so the line pass has to read it like `example`.
  def test_a_vendor_example_under_a_named_credential_is_redacted_by_the_line_pass
    lines = ["properties:", "  api_secret:", "    type: string", "    x-example: vendor-canary",
             "  order_id:", "    type: string", "    x-example: op_public"]

    assert_equal(
      ["properties:", "  api_secret:", "    type: string", '    x-example: "[REDACTED]"',
       "  order_id:", "    type: string", "    x-example: op_public"],
      Support.redact_source_lines(lines)
    )
  end

  def test_non_finite_numbers_are_replaced_with_json_safe_schema_examples
    json_overflow = JSON.parse('{"value":1e999}').fetch("value")
    media = {
      "schema" => schema(
        "nan" => { "type" => "number", "example" => Float::NAN },
        "positive_infinity" => { "type" => "number", "minimum" => Float::INFINITY },
        "negative_infinity" => { "type" => "integer", "example" => -Float::INFINITY },
        "json_overflow" => { "type" => "number" }
      ),
      "example" => {
        "nan" => Float::NAN,
        "positive_infinity" => Float::INFINITY,
        "negative_infinity" => -Float::INFINITY,
        "json_overflow" => json_overflow
      }
    }

    payload = Examples.all(media).first

    assert_equal(
      {
        "nan" => 0.0, "positive_infinity" => 0.0, "negative_infinity" => 0,
        "json_overflow" => 0.0
      },
      payload
    )
    assert_equal payload, JSON.parse(JSON.generate(payload))
  end

  def test_non_finite_replacement_obeys_media_schema_constraints
    schema = { "type" => "number", "enum" => [2.5, 5], "minimum" => 3 }
    response = { "content" => { "application/json" => { "schema" => schema, "example" => Float::NAN } } }
    assert_equal [5], Examples.all(response)
    assert_equal [6], Examples.all({ "type" => "integer", "minimum" => 5, "exclusiveMinimum" => true, "example" => Float::INFINITY })
    assert_equal [-3], Examples.all({ "type" => "number", "maximum" => -2, "exclusiveMaximum" => true, "example" => Float::NAN })
    assert_equal [6], Examples.all({ "type" => "integer", "minimum" => 5, "multipleOf" => 3, "example" => Float::NAN })
    assert_raises(Examples::InvalidNumericExample) do
      Examples.all({ "type" => "integer", "enum" => [Float::INFINITY], "example" => Float::NAN })
    end
  end

  # The tighter bound wins and the exclusivity follows whichever one that is -
  # the rule money_contract.rb already applies to the amount bounds. Letting
  # the exclusive spelling overwrite unconditionally published an example below
  # the declared inclusive minimum. An invalid `multipleOf` states nothing and
  # is ignored, the same way the money contract ignores it.
  def test_non_finite_replacement_keeps_the_tighter_of_two_bound_spellings
    assert_equal [10], Examples.all({ "type" => "integer", "minimum" => 10, "exclusiveMinimum" => 5, "example" => Float::NAN })
    assert_equal [-10], Examples.all({ "type" => "integer", "maximum" => -10, "exclusiveMaximum" => -5, "example" => Float::NAN })
    assert_equal [11], Examples.all({ "type" => "integer", "minimum" => 5, "exclusiveMinimum" => 10, "example" => Float::NAN })
    assert_equal [5], Examples.all({ "type" => "integer", "minimum" => 5, "multipleOf" => 0, "example" => Float::NAN })
  end

  private

  def schema(properties)
    { "type" => "object", "properties" => properties }
  end
end
