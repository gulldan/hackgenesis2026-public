# frozen_string_literal: true

require_relative "test_helper"

class ParserSecurityTest < Minitest::Test
  include IngestionTestPaths

  def test_rejects_yaml_aliases
    yaml = <<~YAML
      openapi: 3.0.3
      info: &info
        title: Unsafe alias
        version: "1"
      x-copy: *info
      paths: {}
    YAML

    with_spec(yaml) do |path|
      result = PayCompiler::Ingestion::Loader.call(path)
      error = diagnostic(result, "SPEC-YAML-ALIAS-001")

      assert_predicate result, :failure?
      refute_nil error
      assert_equal 5, error.source_span.line
    end
  end

  def test_rejects_tagged_ruby_objects
    yaml = <<~YAML
      --- !ruby/object:Object {}
    YAML

    with_spec(yaml) do |path|
      result = PayCompiler::Ingestion::Loader.call(path)

      assert_predicate result, :failure?
      error = diagnostic(result, "SPEC-YAML-TAG-001")
      assert error
      refute_includes error.to_h.inspect, "Object"
    end
  end

  def test_rejects_external_references_without_reading_them
    yaml = <<~YAML
      openapi: 3.0.3
      info: { title: External, version: "1" }
      paths:
        /payouts:
          post:
            operationId: createPayout
            requestBody:
              $ref: './request.yaml#/CreatePayout'
            responses:
              '201': { description: ok }
    YAML

    with_spec(yaml) do |path|
      result = PayCompiler::Ingestion::Loader.call(path)
      error = diagnostic(result, "SPEC-REF-003")

      assert_predicate result, :failure?
      refute_nil error
      assert_equal "external", error.details[:reference_kind]
      refute_includes error.to_h.inspect, "request.yaml"
    end
  end

  def test_missing_files_are_diagnostics_not_exceptions
    result = PayCompiler::Ingestion::Loader.call("/definitely/not/a/paycompiler/spec.yaml")

    assert_predicate result, :failure?
    assert diagnostic(result, "SPEC-IO-001")
    assert_empty result.operation_index
  end

  def test_rejects_input_larger_than_the_configured_budget_before_parsing
    with_spec("openapi: 3.1.0\npaths: {}\n") do |path|
      result = PayCompiler::Ingestion::Parser.new(path, max_source_bytes: 8).call

      assert_nil result.document
      assert_equal "SPEC-SIZE-001", result.diagnostics.first.code
    end
  end

  def test_rejects_excessively_deep_structures_without_recursive_normalization
    document = { "leaf" => true }
    8.times { document = { "nested" => document } }

    with_spec(JSON.generate(document), extension: ".json") do |path|
      result = PayCompiler::Ingestion::Parser.new(path, max_structure_depth: 4).call

      assert_nil result.document
      assert_equal "SPEC-DEPTH-001", result.diagnostics.first.code
    end
  end

  def test_rejects_structures_with_too_many_nodes
    with_spec(JSON.generate("items" => Array.new(20, 1)), extension: ".json") do |path|
      result = PayCompiler::Ingestion::Parser.new(path, max_structure_nodes: 10).call

      assert_nil result.document
      assert_equal "SPEC-NODES-001", result.diagnostics.first.code
    end
  end

  def test_syntax_diagnostics_do_not_reflect_an_invalid_top_level_token
    with_spec("{parser-leak-canary", extension: ".json") do |path|
      result = PayCompiler::Ingestion::Parser.call(path)
      serialized = result.diagnostics.map(&:to_h).inspect

      assert_nil result.document
      refute_includes serialized, "parser-leak-canary"
      assert_includes %w[SPEC-SYNTAX-001 SPEC-SYNTAX-002], result.diagnostics.first.code
    end
  end
end
