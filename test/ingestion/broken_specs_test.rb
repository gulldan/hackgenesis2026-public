# frozen_string_literal: true

require_relative "test_helper"

class BrokenSpecsTest < Minitest::Test
  include IngestionTestPaths

  # An empty file is an input with no document, not an internal compiler error.
  def test_reports_an_empty_file_as_an_input_without_a_document
    with_spec("") do |path|
      result = PayCompiler::Ingestion::Loader.call(path)
      error = diagnostic(result, "SPEC-DOCUMENT-001")

      assert_predicate result, :failure?
      refute_nil error
      assert_predicate error, :error?
      assert_includes error.message, "found 0"
    end
  end

  def test_reports_invalid_yaml_with_line_and_column
    result = PayCompiler::Ingestion::Loader.call(broken("invalid-yaml.yaml"))
    error = diagnostic(result, "SPEC-SYNTAX-001")

    assert_predicate result, :failure?
    refute_nil error
    assert_predicate error, :error?
    assert_operator error.source_span.line, :>, 0
    assert_operator error.source_span.column, :>, 0
  end

  def test_reports_unresolved_reference_at_reference_site
    result = PayCompiler::Ingestion::Loader.call(broken("unresolved-ref.yaml"))
    error = diagnostic(result, "SPEC-REF-001")

    assert_predicate result, :failure?
    refute_nil error
    assert_predicate error, :error?
    assert_equal "/paths/~1payouts/post/requestBody/content/application~1json/schema/$ref", error.pointer
    assert_operator error.source_span.line, :>, 0
    assert_equal "#/components/schemas/DoesNotExist", error.details[:reference]
  end

  def test_reports_circular_reference_without_expanding_forever
    result = PayCompiler::Ingestion::Loader.call(broken("circular-ref.yaml"))
    error = diagnostic(result, "SPEC-REF-002")

    assert_predicate result, :success?
    refute_nil error
    assert_predicate error, :warning?
    assert_includes error.details[:cycle_targets], "/components/schemas/Node"
    assert_equal "#/components/schemas/Node",
      result.document.dig("paths", "/payouts", "post", "requestBody", "content",
        "application/json", "schema", "$ref")
  end

  def test_reports_duplicate_operation_id
    result = PayCompiler::Ingestion::Loader.call(broken("duplicate-operation-id.yaml"))
    error = diagnostic(result, "SPEC-OPERATION-ID-002")

    assert_predicate result, :failure?
    refute_nil error
    assert_equal 2, result.operation_index.by_id("createPayout").length
    assert_operator error.source_span.line, :>, 0
  end

  def test_reports_each_operation_without_success_and_missing_operation_id
    result = PayCompiler::Ingestion::Loader.call(broken("no-success-response.yaml"))

    assert_predicate result, :failure?
    assert_equal 2, result.diagnostics.count { |item| item.code == "SPEC-RESPONSE-001" }
    assert_equal 1, result.diagnostics.count { |item| item.code == "SPEC-OPERATION-ID-001" }
    assert_equal 2, result.operation_index.size
  end

  def test_no_money_evidence_is_syntactically_valid_for_later_semantic_analysis
    result = PayCompiler::Ingestion::Loader.call(broken("no-money-evidence.yaml"))

    assert_predicate result, :success?, result.diagnostics.join("\n")
    assert_equal 1, result.operation_index.size
  end

  def test_every_document_in_broken_fixture_directory_returns_a_result
    fixtures = Dir[File.join(IngestionTestPaths::BROKEN, "*.yaml")]

    assert_equal 6, fixtures.length
    fixtures.each do |path|
      result = PayCompiler::Ingestion::Loader.call(path)
      assert_instance_of PayCompiler::Ingestion::Result, result, path
      assert_instance_of PayCompiler::Source::SourceMap, result.source_map, path
    end
  end
end
