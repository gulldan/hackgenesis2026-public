# frozen_string_literal: true

require "json"
require_relative "test_helper"

# The compiler is handed whatever the file contains. These are whole-document
# analyses of specifications whose nodes have the wrong shape: the run has to
# finish, the mismatch has to be visible, and everything the document got right
# has to be analysed anyway.
#
# The fixtures are built as data rather than as text, because the point of each
# one is a node of the wrong type and indentation is a poor way to say that.
class AnalysisMalformedShapesTest < Minitest::Test
  # `properties` written as a list of one mapping is what a careless editor
  # produces, and the money search used to index it by name and raise.
  def test_properties_written_as_a_list_is_reported_by_the_money_search
    schema = { "type" => "object", "properties" => [{ "amount" => { "type" => "integer" } }] }
    mapping, diagnostics = AnalysisFixture.infer(schema)
    shape = diagnostics.select { |item| item.code == "SPEC-SHAPE-001" }

    assert_equal :unknown, mapping[:provider_scale]
    refute_empty shape
    assert(shape.any? { |item| item.pointer.to_s.end_with?("/properties") })
    assert_equal "an array", shape.first.details[:found]
  end

  # A response whose media type map is a list has no body schema to read. The
  # status vocabulary of every other response is collected anyway.
  def test_a_media_type_map_written_as_a_list_is_reported_by_the_status_search
    bag = PayCompiler::Diagnostics::Bag.new
    statuses = PayCompiler::Analysis::StatusInference.new(
      document: { "openapi" => "3.0.3", "paths" => {} },
      operations: [
        status_operation("brokenStatus", { "200" => { "content" => [{ "application/json" => {} }] } }),
        status_operation("goodStatus", { "200" => json_response(%w[pending completed]) })
      ],
      provider_name: "fixture",
      diagnostics: bag
    ).call

    assert_equal %w[pending completed], statuses.keys
    shape = bag.to_a.select { |item| item.code == "SPEC-SHAPE-001" }

    assert_equal ["content"], shape.map { |item| item.details[:member] }
  end

  def test_responses_written_as_a_list_never_reaches_hash_indexing
    document = base_document
    create = document.dig("paths", "/payouts", "post")
    create["responses"] = [create.fetch("responses")]

    analyze_document(document) do |model|
      shape = diagnostics(model, "SPEC-SHAPE-001")

      assert_equal 2, model.operations.length
      assert(shape.any? { |item| item.details[:member] == "responses" })
    end
  end

  def test_request_body_written_as_a_list_is_reported_without_hash_dig
    document = base_document
    create = document.dig("paths", "/payouts", "post")
    create["requestBody"] = [create.fetch("requestBody")]

    analyze_document(document) do |model|
      shape = diagnostics(model, "SPEC-SHAPE-001")

      assert_equal 2, model.operations.length
      assert(shape.any? { |item| item.details[:member] == "request body" && item.details[:found] == "an array" })
    end
  end

  # The schema of a property written as a bare name is not a schema. It is
  # reported where it stands, and its siblings are still searched.
  def test_a_schema_written_as_a_string_is_reported_by_the_status_search
    bag = PayCompiler::Diagnostics::Bag.new
    schema = {
      "type" => "object",
      "properties" => {
        "recipient" => "Recipient",
        "status" => { "type" => "string", "enum" => ["completed"] }
      }
    }
    statuses = PayCompiler::Analysis::StatusInference.new(
      document: { "openapi" => "3.0.3", "paths" => {} },
      operations: [status_operation("getStatus", { "200" => { "content" => { "application/json" => { "schema" => schema } } } })],
      provider_name: "fixture",
      diagnostics: bag
    ).call

    assert_equal({ "completed" => "approved" }, statuses)
    found = bag.to_a.select { |item| item.code == "SPEC-SHAPE-001" }.map { |item| item.details[:found] }

    assert_includes found, "a string"
  end

  # A bound the compiler cannot compare is dropped and said out loud. The
  # alternative is `Integer < String` at analysis time, which is invariant 2.
  def test_a_quoted_numeric_bound_is_reported_and_the_guard_is_dropped
    properties = { "amount" => { "type" => "integer", "description" => "Amount in minor units", "minimum" => "1000" } }
    analyze(request_properties: properties) do |model|
      shape = diagnostics(model, "SPEC-SHAPE-001")

      assert(shape.any? { |item| item.details[:member] == "minimum" })
      assert_nil model.mappings[:money][:provider_minimum]
    end
  end

  # An enum written as a bare scalar still states one value, so the value is
  # kept - and the notation is reported.
  def test_a_scalar_enum_is_read_as_one_value_and_reported
    analyze(status_enum: "paid") do |model|
      assert_equal({ "paid" => "approved" }, model.mappings[:statuses])
      assert(diagnostics(model, "SPEC-SHAPE-001").any? { |item| item.details[:member] == "enum" })
    end
  end

  # A specification whose components refer to each other in a cycle is legal
  # and common in vendor documents. Walking it must terminate.
  def test_a_reference_cycle_in_the_schemas_terminates
    document = base_document
    document["components"] = {
      "schemas" => {
        "Node" => {
          "type" => "object",
          "properties" => {
            "child" => { "$ref" => "#/components/schemas/Leaf", "description" => "forces a fresh object per visit" }
          }
        },
        "Leaf" => {
          "type" => "object",
          "properties" => {
            "parent" => { "$ref" => "#/components/schemas/Node", "description" => "back to the top" }
          }
        }
      }
    }
    document.dig("paths", "/payouts", "post", "requestBody", "content", "application/json")["schema"] =
      { "$ref" => "#/components/schemas/Node" }

    analyze_document(document) do |model|
      assert_equal 2, model.operations.length
    end
  end

  private

  def status_operation(id, responses)
    PayCompiler::Domain::HIR::Operation.new(
      id: id,
      method: "get",
      path: "/payouts/{id}",
      direction: :outbound,
      role: :status,
      summary: "Payout status",
      parameters: [],
      request_schema: nil,
      responses: responses,
      auth: [],
      source: PayCompiler::Domain::Source.new(path: "spec.yaml", pointer: "#/paths/~1payouts~1{id}/get")
    )
  end

  def json_response(enum)
    {
      "content" => {
        "application/json" => {
          "schema" => { "type" => "object", "properties" => { "status" => { "type" => "string", "enum" => enum } } }
        }
      }
    }
  end

  def diagnostics(model, code)
    model.diagnostics.select { |diagnostic| diagnostic.code == code }
  end

  def analyze(request_properties: nil, status_enum: nil, &block)
    document = base_document
    create = document.dig("paths", "/payouts", "post")
    if request_properties
      create.dig("requestBody", "content", "application/json", "schema")["properties"] = request_properties
    end
    status = document.dig("paths", "/payouts/{payout_id}", "get")
    if status_enum
      status.dig("responses", "200", "content", "application/json", "schema", "properties", "status")["enum"] = status_enum
    end
    analyze_document(document, &block)
  end

  def analyze_document(document, &block)
    AnalysisFixtures.analyze_source(JSON.pretty_generate(document), extension: ".json", &block)
  end

  def base_document
    {
      "openapi" => "3.0.3",
      "info" => { "title" => "Malformed", "version" => "1" },
      "paths" => {
        "/payouts" => {
          "post" => {
            "operationId" => "createPayout",
            "summary" => "Create a payout",
            "requestBody" => {
              "required" => true,
              "content" => {
                "application/json" => {
                  "schema" => {
                    "type" => "object",
                    "properties" => {
                      "amount" => { "type" => "integer", "description" => "Amount in minor units" }
                    }
                  }
                }
              }
            },
            "responses" => {
              "201" => {
                "description" => "created",
                "content" => {
                  "application/json" => {
                    "schema" => { "type" => "object", "required" => ["id"], "properties" => { "id" => { "type" => "string" } } }
                  }
                }
              }
            }
          }
        },
        "/payouts/{payout_id}" => {
          "get" => {
            "operationId" => "getPayout",
            "summary" => "Payout status",
            "parameters" => [
              { "name" => "payout_id", "in" => "path", "required" => true, "schema" => { "type" => "string" } }
            ],
            "responses" => {
              "200" => {
                "description" => "ok",
                "content" => {
                  "application/json" => {
                    "schema" => {
                      "type" => "object",
                      "required" => %w[id status],
                      "properties" => {
                        "id" => { "type" => "string" },
                        "status" => { "type" => "string", "enum" => %w[pending completed] }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
  end
end
