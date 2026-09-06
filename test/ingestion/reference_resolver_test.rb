# frozen_string_literal: true

require_relative "test_helper"

class ReferenceResolverTest < Minitest::Test
  include IngestionTestPaths

  # A "$ref" inside an example payload is data, not a Reference Object.
  # Real vendor specifications ship such examples, and treating them as
  # references produces a flood of bogus diagnostics.
  def test_ignores_ref_shaped_data_inside_examples
    document = {
      "openapi" => "3.0.3",
      "info" => { "title" => "Examples", "version" => "1" },
      "paths" => {
        "/things" => {
          "post" => {
            "responses" => {
              "200" => {
                "description" => "ok",
                "content" => {
                  "application/json" => {
                    "schema" => { "$ref" => "#/components/schemas/Thing" },
                    "example" => { "schema" => { "$ref" => "https://example.test/remote.json" } },
                    "examples" => {
                      "sample" => { "value" => { "nested" => { "$ref" => "./local-file.yaml" } } }
                    }
                  }
                }
              }
            }
          }
        }
      },
      "components" => { "schemas" => { "Thing" => { "type" => "object" } } }
    }

    result = resolve(document)

    assert_empty result.diagnostics.map(&:code), "example payloads must not be treated as references"
    media = result.document.dig("paths", "/things", "post", "responses", "200", "content", "application/json")
    assert_equal({ "type" => "object" }, media["schema"], "real $ref must still be expanded")
    assert_equal({ "$ref" => "https://example.test/remote.json" }, media.dig("example", "schema"))
    assert_equal({ "$ref" => "./local-file.yaml" }, media.dig("examples", "sample", "value", "nested"))
  end

  # A schema may legitimately declare a property named "example"; that
  # position is a schema, so references inside it must still resolve.
  def test_still_resolves_inside_a_property_named_example
    document = {
      "openapi" => "3.0.3",
      "info" => { "title" => "Property", "version" => "1" },
      "paths" => {},
      "components" => {
        "schemas" => {
          "Holder" => { "type" => "object", "properties" => { "example" => { "$ref" => "#/components/schemas/Leaf" } } },
          "Leaf" => { "type" => "string" }
        }
      }
    }

    result = resolve(document)

    assert_empty result.diagnostics.map(&:code)
    assert_equal({ "type" => "string" }, result.document.dig("components", "schemas", "Holder", "properties", "example"))
  end

  def test_reports_a_genuine_external_reference
    document = {
      "openapi" => "3.0.3",
      "info" => { "title" => "External", "version" => "1" },
      "paths" => {
        "/a" => { "get" => { "responses" => { "200" => { "$ref" => "https://example.test/x.json" } } } }
      }
    }

    codes = resolve(document).diagnostics.map(&:code)

    assert_includes codes, "SPEC-REF-003"
  end

  def test_does_not_expand_a_document_that_is_already_rejected_for_a_bad_reference
    document = {
      "openapi" => "3.0.3",
      "paths" => {
        "/things" => {
          "get" => {
            "responses" => {
              "200" => { "$ref" => "#/components/responses/Okay" },
              "400" => { "$ref" => "#/components/responses/Missing" }
            }
          }
        }
      },
      "components" => { "responses" => { "Okay" => { "description" => "ok" } } }
    }

    result = resolve(document)

    assert_same document, result.document
    assert_equal "#/components/responses/Okay", result.document.dig("paths", "/things", "get", "responses", "200", "$ref")
    assert_includes result.diagnostics.map(&:code), "SPEC-REF-001"
  end

  def test_detects_a_cycle_without_pairing_every_target_with_every_occurrence
    result = PayCompiler::Ingestion::Loader.call(broken("circular-ref.yaml"))

    assert_includes result.diagnostics.map(&:code), "SPEC-REF-002"
  end

  # Guards the cycle-detection index: an occurrence must be attributed to every
  # enclosing target, not only to its nearest one.
  def test_attributes_a_nested_reference_to_each_enclosing_target
    document = {
      "openapi" => "3.0.3",
      "info" => { "title" => "Nested", "version" => "1" },
      "paths" => {},
      "components" => {
        "schemas" => {
          "Outer" => { "properties" => { "inner" => { "$ref" => "#/components/schemas/Inner" } } },
          "Inner" => { "properties" => { "back" => { "$ref" => "#/components/schemas/Outer" } } }
        }
      }
    }

    cycle = resolve(document).diagnostics.find { |diagnostic| diagnostic.code == "SPEC-REF-002" }

    refute_nil cycle, "a two-node cycle across nested properties must be detected"
    assert_equal %w[/components/schemas/Inner /components/schemas/Outer], cycle.details[:cycle_targets]
  end

  private

  def resolve(document)
    source_map = PayCompiler::Source::SourceMap.empty(file: "memory.yaml")
    PayCompiler::Ingestion::ReferenceResolver.call(document, source_map: source_map)
  end
end
