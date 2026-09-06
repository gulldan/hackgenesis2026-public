# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require_relative "../lib/pay_compiler"
require_relative "../lib/pay_compiler/cli"

class RussianDiagnosticsTest < Minitest::Test
  def test_explanation_keeps_the_code_and_adds_russian_guidance
    output = StringIO.new
    status = PayCompiler::CLI.start(["explain", "MONEY-UNIT-UNRESOLVED", "--locale", "ru"], out: output, err: StringIO.new)
    assert_equal 0, status
    assert_includes output.string, "MONEY-UNIT-UNRESOLVED"
    assert_includes output.string, "Единицы суммы не определены"
    assert_includes output.string, "Уточните валюту"
  end

  # README.md quotes this block verbatim, so the English
  # form is part of the published contract: the message, nothing else.
  def test_english_assumption_lines_print_the_bare_message
    assumed = PayCompiler::Diagnostics::Diagnostic.new(
      code: "DECISION-ASSUMED-001", severity: :info,
      message: "field.required_if.Recipient.bank_code = documented", pointer: "#/components/schemas/Recipient"
    )

    english = ["", "Assumed 1 decision(s) the specification does not state:",
               "  field.required_if.Recipient.bank_code = documented",
               "  each is listed in INTEGRATION.md and overridable with `paycompiler resolve`"]

    assert_equal english, assumption_report(assumed, locale: nil)
    assert_includes assumption_report(assumed, locale: "ru")[2], "Компилятор применил"
  end

  def assumption_report(diagnostic, locale:)
    output = StringIO.new
    cli = PayCompiler::CLI.new(out: output, err: StringIO.new)
    cli.send(:extract_locale!, ["--locale", locale]) if locale
    cli.send(:report_assumptions, [diagnostic])
    output.string.split("\n", -1)[0..3]
  end

  def test_locale_is_validated_and_does_not_change_machine_diagnostics
    error = StringIO.new
    assert_equal 2, PayCompiler::CLI.start(["--locale=xx"], out: StringIO.new, err: error)
    diagnostic = PayCompiler::Diagnostics::Diagnostic.new(code: "SPEC-EXAMPLE-001", severity: :warning, message: "original example", pointer: "#/example")
    original = diagnostic.to_h
    text = PayCompiler::Diagnostics::Russian.render(diagnostic)
    assert_includes text, "Пример не соответствует схеме"
    assert_includes text, "#/example"
    assert_equal original, diagnostic.to_h
  end
end
