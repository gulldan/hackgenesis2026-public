# frozen_string_literal: true

require "digest"
require_relative "test_helper"

class LoaderTest < Minitest::Test
  include IngestionTestPaths

  def test_loads_openapi_30_resolves_refs_and_indexes_operations
    result = PayCompiler::Ingestion::Loader.call(fixture("docs/provider_api.yaml"))

    assert_predicate result, :success?, result.diagnostics.join("\n")
    assert_equal "3.0.3", result.document["openapi"]
    assert_equal 5, result.operation_index.size
    assert_equal "POST", result.operation_index.fetch("createPayout").method.upcase
    assert_equal Digest::SHA256.file(fixture("docs/provider_api.yaml")).hexdigest, result.source_digest

    schema = result.document.dig(
      "paths", "/payouts", "post", "requestBody", "content", "application/json", "schema"
    )
    refute schema.key?("$ref")
    assert_equal "object", schema["type"]
    assert_equal "integer", schema.dig("properties", "amount", "type")
  end

  def test_resolved_nodes_map_back_to_component_definition
    result = PayCompiler::Ingestion::Loader.call(fixture("docs/provider_api.yaml"))
    pointer = "/paths/~1payouts/post/requestBody/content/application~1json/schema/properties/amount/type"
    span = result.source_map.span_for(pointer)

    assert_equal "/components/schemas/CreatePayoutRequest/properties/amount/type", span.pointer
    assert_operator span.line, :>, 250
    assert_equal File.expand_path(fixture("docs/provider_api.yaml")), span.file
  end

  # A reference expanded inside a component that was itself expanded has to be
  # followed twice to reach the definition that owns the line.
  def test_resolved_nodes_map_back_through_a_chain_of_expansions
    result = PayCompiler::Ingestion::Loader.call(fixture("docs/provider_api.yaml"))
    pointer = "/paths/~1payouts/post/responses/201/content/application~1json/schema" \
      "/properties/recipient/properties/phone/pattern"
    span = result.source_map.span_for(pointer)

    assert_equal "/components/schemas/Recipient/properties/phone/pattern", span.pointer
    refute_nil result.source_map[pointer], "an expanded pointer still reports an exact span"
  end

  def test_loads_openapi_31_and_indexes_top_level_webhooks
    result = PayCompiler::Ingestion::Loader.call(fixture("docs/specs/fintrail.yaml"))

    assert_predicate result, :success?, result.diagnostics.join("\n")
    assert_equal 4, result.operation_index.size
    webhook = result.operation_index.fetch("depositWebhook")
    assert_equal :webhook, webhook.kind
    assert_equal "post", webhook.method
  end

  def test_indexes_openapi_callbacks
    result = PayCompiler::Ingestion::Loader.call(fixture("docs/specs/cascade.yaml"))

    assert_predicate result, :success?, result.diagnostics.join("\n")
    callback = result.operation_index.fetch("payoutCallback")
    assert_equal :callback, callback.kind
    assert_match(/callback/, callback.path)
  end

  def test_loads_json_without_object_additions
    json = <<~JSON
      {
        "openapi": "3.1.0",
        "info": {"title": "JSON API", "version": "1"},
        "paths": {
          "/ping": {
            "get": {
              "operationId": "ping",
              "responses": {"204": {"description": "ok"}}
            }
          }
        }
      }
    JSON

    with_spec(json, extension: ".json") do |path|
      result = PayCompiler::Ingestion::Loader.call(path)

      assert_predicate result, :success?, result.diagnostics.join("\n")
      assert_equal "ping", result.operation_index.fetch("ping").operation_id
      assert_equal 6, result.source_map.span_for("/paths/~1ping/get").line
    end
  end

  def test_loads_swagger_20_and_indexes_operations
    with_spec(<<~YAML) do |path|
      swagger: "2.0"
      info: { title: Legacy API, version: "1" }
      paths:
        /payments:
          post:
            operationId: createPayment
            responses:
              "201": { description: created }
    YAML
      result = PayCompiler::Ingestion::Loader.call(path)

      assert_predicate result, :success?, result.diagnostics.join("\n")
      assert_equal "2.0", result.document["swagger"]
      assert_equal "POST", result.operation_index.fetch("createPayment").method.upcase
    end
  end

  def test_rejects_unsupported_api_documents
    with_spec("swagger: '1.2'\npaths: {}\n") do |path|
      result = PayCompiler::Ingestion::Loader.call(path)

      assert_predicate result, :failure?
      assert diagnostic(result, "SPEC-VERSION-001")
    end
  end

  def test_rejects_documents_with_both_dialect_markers
    with_spec("openapi: '3.0.3'\nswagger: '2.0'\npaths: {}\n") do |path|
      result = PayCompiler::Ingestion::Loader.call(path)

      assert_predicate result, :failure?
      diagnostic = diagnostic(result, "SPEC-VERSION-001")
      assert diagnostic
      assert_equal "", diagnostic.pointer
    end
  end
end
