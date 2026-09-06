# frozen_string_literal: true

require_relative "test_helper"

# Which syntax an input is written in is a fact about its bytes. The extension
# is a hint, and a wrong hint used to decide the answer: a JSON document routed
# through the YAML reader is rejected as invalid YAML, because libyaml
# implements YAML 1.1, whose escape vocabulary is narrower than JSON's.
class IngestionParserFormatTest < Minitest::Test
  include IngestionTestPaths

  MINIMAL = {
    "openapi" => "3.0.3",
    "info" => { "title" => "Format", "version" => "1" },
    "paths" => {}
  }.freeze

  def test_json_is_read_as_json_whatever_the_extension_says
    with_spec(JSON.generate(MINIMAL), extension: ".yaml") do |path|
      result = PayCompiler::Ingestion::Parser.call(path)

      assert_equal "3.0.3", result.document["openapi"]
      assert_empty result.diagnostics
    end
  end

  def test_yaml_is_read_as_yaml_whatever_the_extension_says
    with_spec("openapi: 3.0.3\ninfo:\n  title: Format\n  version: '1'\npaths: {}\n", extension: ".json") do |path|
      result = PayCompiler::Ingestion::Parser.call(path)

      assert_equal "3.0.3", result.document["openapi"]
      assert_empty result.diagnostics
    end
  end

  # The escape that started this. JSON writes an astral character as a
  # surrogate pair of two `\uXXXX` escapes and combines them; libyaml refuses a
  # surrogate code point outright, so a 1.3MB vendor document was rejected as
  # invalid YAML over one emoji in a description. The document is read, and the
  # loss of source spans is reported rather than passed off as a syntax error
  # in the input.
  UNREADABLE_AS_YAML = '{"openapi":"3.0.3","info":{"title":"party \ud83c\udf89","version":"1"},"paths":{}}'

  def test_json_that_yaml_cannot_read_is_still_read
    with_spec(UNREADABLE_AS_YAML, extension: ".json") do |path|
      result = PayCompiler::Ingestion::Parser.call(path)

      refute_nil result.document
      assert_equal "party \u{1F389}", result.document.dig("info", "title")
      assert_equal ["SPEC-SOURCEMAP-001"], result.diagnostics.map(&:code)
      assert_equal :info, result.diagnostics.first.severity
    end
  end

  # Spans are the ordinary case and must not be lost by the change: a JSON
  # document that Psych can also read keeps its source map.
  def test_ordinary_json_keeps_its_source_map
    with_spec(JSON.pretty_generate(MINIMAL), extension: ".json") do |path|
      result = PayCompiler::Ingestion::Parser.call(path)

      assert_empty result.diagnostics
      refute_nil result.source_map.span_for("/openapi")
    end
  end

  # Flow style YAML opens with a brace too, so a failed JSON reading is not the
  # end of the attempt.
  def test_flow_style_yaml_falls_back_to_the_yaml_reader
    with_spec("{openapi: 3.0.3, info: {title: Flow, version: '1'}, paths: {}}\n", extension: ".yaml") do |path|
      result = PayCompiler::Ingestion::Parser.call(path)

      assert_equal "3.0.3", result.document["openapi"]
    end
  end

  # An input that is neither says so, and names both readings. Reporting only
  # the YAML failure would send the reader looking for a YAML bug in a file
  # that was meant to be JSON.
  def test_an_input_that_is_neither_json_nor_yaml_says_so
    with_spec("{\"openapi\": \"3.0.3\",\n\t\"info\": {\n", extension: ".json") do |path|
      result = PayCompiler::Ingestion::Parser.call(path)

      assert_nil result.document
      diagnostic = result.diagnostics.first

      assert_equal "SPEC-SYNTAX-002", diagnostic.code
      assert_includes diagnostic.message, "neither valid JSON nor valid YAML"
      assert_equal %w[json yaml], diagnostic.details[:attempted_formats]
    end
  end

  # Broken YAML is still a YAML syntax error, with the line and column it was
  # reported at before.
  def test_broken_yaml_is_still_reported_as_a_yaml_syntax_error
    result = PayCompiler::Ingestion::Parser.call(broken("invalid-yaml.yaml"))
    diagnostic = result.diagnostics.first

    assert_nil result.document
    assert_equal "SPEC-SYNTAX-001", diagnostic.code
    assert_equal "yaml", diagnostic.details[:format]
    assert_operator diagnostic.source_span.start_line, :>, 0
  end

  # Multi-document YAML has one meaning per document and the compiler compiles
  # one contract, so the count is still checked.
  def test_two_yaml_documents_are_still_refused
    with_spec("openapi: 3.0.3\n---\nopenapi: 3.0.3\n", extension: ".yaml") do |path|
      result = PayCompiler::Ingestion::Parser.call(path)

      assert_equal "SPEC-DOCUMENT-001", result.diagnostics.first.code
    end
  end

  # The vendor document the sniffing was written for.
  def test_the_bundled_json_specification_that_yaml_rejects_now_loads
    path = fixture("docs/specs/real/bunq.json")
    skip("bunq.json is not present in this checkout") unless File.file?(path)

    result = PayCompiler::Ingestion::Parser.call(path)

    assert_equal "3.0.0", result.document["openapi"]
  end
end
