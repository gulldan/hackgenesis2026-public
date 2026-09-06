# frozen_string_literal: true

require_relative "test_helper"

class AnalysisConstraintValidatorTest < Minitest::Test
  def test_invalid_pattern_does_not_erase_other_violations
    bag = PayCompiler::Diagnostics::Bag.new
    validator = PayCompiler::Analysis::ConstraintValidator.new(
      document: { "openapi" => "3.1.0", "paths" => {} }, diagnostics: bag
    )

    violations = validator.validate(
      "x", { "type" => "string", "minLength" => 5, "pattern" => "[" },
      pointer: "#/components/schemas/Code/pattern"
    )

    assert_equal ["minLength"], violations.map(&:constraint)
    diagnostic = bag.to_a.fetch(0)
    assert_equal "SPEC-PATTERN-001", diagnostic.code
    assert_equal :error, diagnostic.severity
  end

  def test_invalid_pattern_without_an_example_blocks_analysis
    document = {
      "openapi" => "3.1.0",
      "paths" => {
        "/payments" => {
          "post" => {
            "requestBody" => {
              "content" => {
                "application/json" => {
                  "schema" => { "$ref" => "#/components/schemas/Payment" }
                }
              }
            },
            "responses" => { "204" => { "description" => "accepted" } }
          }
        }
      },
      "components" => {
        "schemas" => {
          "Payment" => {
            "type" => "object",
            "properties" => {
              "reference" => { "type" => "string", "pattern" => "[0-9a-zA-Z+-_.]{1,64}" },
              "parent" => { "$ref" => "#/components/schemas/Payment" }
            }
          }
        }
      }
    }
    bag = PayCompiler::Diagnostics::Bag.new

    _stdout, stderr = capture_io do
      PayCompiler::Analysis::ConstraintValidator.new(document: document, diagnostics: bag).call
    end

    assert_empty stderr
    diagnostics = bag.to_a.select { |diagnostic| diagnostic.code == "SPEC-PATTERN-001" }
    assert_equal 1, diagnostics.length
    assert_equal "#/components/schemas/Payment/properties/reference/pattern", diagnostics.first.pointer
  end

  def test_pattern_execution_is_bounded
    bag = PayCompiler::Diagnostics::Bag.new
    validator = PayCompiler::Analysis::ConstraintValidator.new(
      document: { "openapi" => "3.1.0", "paths" => {} }, diagnostics: bag
    )

    violations = validator.validate("aaa", { "type" => "string", "pattern" => "^a+$" })

    assert_empty violations
    assert_empty bag.to_a
  end

  def test_warning_only_ruby_patterns_are_rejected_instead_of_changing_meaning
    patterns = {
      "[0-9-_]" => "unescaped hyphen",
      "[0-9a-zA-Z+-_.]{1,64}" => "unescaped hyphen",
      "[\\x23-\\x5b]" => "square brackets",
      "[\\pL]" => "portable ECMA-262 subset",
      "\\Asecret\\z" => "portable ECMA-262 subset",
      "[a&&b]" => "intersection",
      "a++" => "possessive",
      "[\\S]" => "character-class member form"
    }

    patterns.each do |pattern, reason|
      bag = PayCompiler::Diagnostics::Bag.new
      validator = PayCompiler::Analysis::ConstraintValidator.new(
        document: { "openapi" => "3.1.0", "paths" => {} }, diagnostics: bag
      )

      violations = validator.validate("value", { "type" => "string", "pattern" => pattern })

      assert_empty violations, pattern
      diagnostic = bag.to_a.fetch(0)
      assert_equal "SPEC-PATTERN-001", diagnostic.code, pattern
      assert_includes diagnostic.message, reason, pattern
    end
  end

  def test_ecmascript_string_anchors_do_not_become_ruby_line_anchors
    bag = PayCompiler::Diagnostics::Bag.new
    validator = PayCompiler::Analysis::ConstraintValidator.new(
      document: { "openapi" => "3.1.0", "paths" => {} }, diagnostics: bag
    )

    assert_empty validator.validate("79001234567", { "type" => "string", "pattern" => "^7\\d{10}$" })
    violations = validator.validate("prefix\n79001234567\nsuffix", { "type" => "string", "pattern" => "^7\\d{10}$" })

    assert_equal ["pattern"], violations.map(&:constraint)
    assert_empty bag.to_a
  end

  def test_unanchored_ecmascript_patterns_remain_unanchored
    regexp = PayCompiler::Patterns::ECMA262.compile("[0-9]{3}", timeout: 0.05)

    assert_match(regexp, "prefix-123-suffix")
  end

  def test_ordinary_ranges_and_literal_hyphens_remain_supported
    bag = PayCompiler::Diagnostics::Bag.new
    validator = PayCompiler::Analysis::ConstraintValidator.new(
      document: { "openapi" => "3.1.0", "paths" => {} }, diagnostics: bag
    )

    %w[[A-Za-z0-9] [-A-Z] [A-Z-] [A-Z\-_]].each do |pattern|
      assert_empty validator.validate("A", { "type" => "string", "pattern" => pattern }), pattern
    end
    assert_empty bag.to_a
  end

  # `.` and `\s` differ between the dialects only by the line terminators and
  # the Unicode spaces, so they are translated into the exact class instead of
  # being refused: the compiled guard then accepts what the provider accepts.
  def test_dot_and_whitespace_escapes_translate_to_the_ecmascript_class
    any = PayCompiler::Patterns::ECMA262.compile("^a.b$", timeout: 0.05)
    space = PayCompiler::Patterns::ECMA262.compile("^a\\sb$", timeout: 0.05)
    non_space = PayCompiler::Patterns::ECMA262.compile("^\\S+$", timeout: 0.05)
    inside_class = PayCompiler::Patterns::ECMA262.compile("^[\\sx]+$", timeout: 0.05)

    assert_match any, "axb"
    refute_match any, "a\nb"
    refute_match any, "a\rb"
    assert_match space, "a\tb"
    assert_match space, "a\u{3000}b"
    refute_match space, "axb"
    assert_match non_space, "ab"
    refute_match non_space, "a b"
    assert_match inside_class, "x\u{00A0}x"
  end

  def test_escaped_dot_and_dot_in_a_character_class_remain_supported
    escaped = PayCompiler::Patterns::ECMA262.compile("^api\\.example$", timeout: 0.05)
    character_class = PayCompiler::Patterns::ECMA262.compile("^[.]$", timeout: 0.05)

    assert_match escaped, "api.example"
    refute_match escaped, "api-example"
    assert_match character_class, "."
  end

  def test_const_and_enum_diagnostics_do_not_serialize_actual_or_declared_values
    bag = PayCompiler::Diagnostics::Bag.new
    validator = PayCompiler::Analysis::ConstraintValidator.new(
      document: { "openapi" => "3.1.0", "paths" => {} }, diagnostics: bag
    )
    violations = validator.validate(
      "actual-leak-canary",
      { "type" => "string", "const" => "const-leak-canary", "enum" => ["enum-leak-canary"] }
    )

    serialized = violations.map(&:message).join(" ")
    refute_includes serialized, "actual-leak-canary"
    refute_includes serialized, "const-leak-canary"
    refute_includes serialized, "enum-leak-canary"
    assert_equal %w[const enum], violations.map(&:constraint)
  end
end
