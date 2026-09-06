# frozen_string_literal: true

require_relative "test_helper"
require "json"

class AnalysisFieldMappingTest < Minitest::Test
  def test_required_unmapped_create_field_is_a_compilation_error
    AnalysisFixtures.analyze_source(specification) do |model|
      diagnostic = model.diagnostics.find { |item| item.code == "FIELD-REQUIRED-UNMAPPED-001" }

      refute_nil diagnostic
      assert_equal :error, diagnostic.severity
      assert_equal "merchant_account", diagnostic.details.fetch(:provider_field)
    end
  end

  def test_field_names_are_classified_by_tokens_without_substring_collisions
    AnalysisFixtures.analyze_source(semantic_fields_specification) do |model|
      fields = model.mappings.fetch(:fields)

      assert_equal "operation.amount", fields.fetch("amount")
      assert_equal "operation.amount", fields.fetch("value")
      assert_equal "unresolved", fields.fetch("checksum")
      assert_equal "unresolved", fields.fetch("check_sum")
      assert_equal "unresolved", fields.fetch("checkSum")
      assert_equal "unresolved", fields.fetch("summary")
      assert_equal "unresolved", fields.fetch("summary_value")
      assert_equal "operation.currency", fields.fetch("reference_currency")

      unmapped = model.diagnostics
        .select { |item| item.code == "FIELD-REQUIRED-UNMAPPED-001" }
        .map { |item| item.details.fetch(:provider_field) }
      assert_equal %w[checkSum check_sum checksum summary summary_value], unmapped.sort
    end
  end

  def test_all_of_merges_properties_and_required_independently_of_branch_order
    branches = [
      object_schema("amount" => { "type" => "integer", "description" => "Amount in minor units" }),
      object_schema("merchant_account" => { "type" => "string" })
    ]

    snapshots = [branches, branches.reverse].map do |ordered|
      analyze_schema("allOf" => ordered) do |model|
        fields = model.mappings.fetch(:fields)
        assert_equal "operation.amount", fields.fetch("amount")
        assert_equal "unresolved", fields.fetch("merchant_account")
        assert_equal ["merchant_account"], required_unmapped_fields(model)
        [fields, field_diagnostic_signature(model)]
      end
    end

    assert_equal snapshots.first, snapshots.last
  end

  def test_alternatives_fail_closed_when_required_fields_select_different_shapes
    branches = [
      object_schema("amount" => { "type" => "integer", "description" => "Amount in minor units" }),
      object_schema("merchant_account" => { "type" => "string" })
    ]

    %w[oneOf anyOf].each do |keyword|
      snapshots = [branches, branches.reverse].map do |ordered|
        analyze_schema(keyword => ordered) do |model|
          fields = model.mappings.fetch(:fields)
          assert_equal "unresolved", fields.fetch("amount")
          assert_equal "unresolved", fields.fetch("merchant_account")
          assert_equal %w[amount merchant_account], required_unmapped_fields(model)
          assert model.diagnostics
            .select { |diagnostic| diagnostic.code == "FIELD-REQUIRED-UNMAPPED-001" }
            .all? { |diagnostic| diagnostic.details.fetch(:reason) == "ambiguous_composition" }
          [fields, field_diagnostic_signature(model)]
        end
      end

      assert_equal snapshots.first, snapshots.last, keyword
    end
  end

  def test_alternatives_keep_a_required_field_when_every_branch_agrees
    branches = [
      object_schema("amount" => { "type" => "integer", "maximum" => 99 }),
      object_schema("amount" => { "type" => "integer", "minimum" => 100 })
    ]

    %w[oneOf anyOf].each do |keyword|
      analyze_schema(keyword => branches) do |model|
        assert_equal "operation.amount", model.mappings.fetch(:fields).fetch("amount")
        assert_empty required_unmapped_fields(model)
      end
    end
  end

  def test_field_discovery_is_cycle_safe
    schema = object_schema("amount" => { "type" => "integer" })
    schema["allOf"] = [schema]

    discovery = PayCompiler::Analysis::RequestFieldDiscovery.new.call(schema)

    assert_equal({ "amount" => "operation.amount" }, discovery.fields)
    assert_equal ["amount"], discovery.required
    assert_empty discovery.ambiguous
    refute discovery.complete
  end

  def test_cyclic_composition_blocks_analysis_instead_of_hiding_fields
    document = document_with_request_schema("$ref" => "#/components/schemas/A")
    document["components"] = {
      "schemas" => {
        "A" => {
          "type" => "object",
          "required" => ["amount"],
          "properties" => { "amount" => { "type" => "integer" } },
          "allOf" => [{ "$ref" => "#/components/schemas/B" }]
        },
        "B" => {
          "type" => "object",
          "required" => ["merchant_account"],
          "properties" => { "merchant_account" => { "type" => "string" } },
          "allOf" => [{ "$ref" => "#/components/schemas/A" }]
        }
      }
    }

    AnalysisFixtures.analyze_source(JSON.generate(document), extension: ".json") do |model|
      assert_includes model.diagnostics.map(&:code), "FIELD-COMPOSITION-001"
      assert model.diagnostics.find { |diagnostic| diagnostic.code == "FIELD-COMPOSITION-001" }.error?
    end
  end

  private

  def analyze_schema(schema, &block)
    AnalysisFixtures.analyze_source(
      JSON.generate(document_with_request_schema(schema)),
      extension: ".json",
      &block
    )
  end

  def document_with_request_schema(schema)
    {
      "openapi" => "3.0.3",
      "info" => { "title" => "Fixture", "version" => "1" },
      "paths" => {
        "/payouts" => {
          "post" => {
            "operationId" => "createPayout",
            "summary" => "Create payout",
            "requestBody" => { "content" => { "application/json" => { "schema" => schema } } },
            "responses" => {
              "201" => {
                "description" => "Created",
                "content" => {
                  "application/json" => {
                    "schema" => object_schema(
                      "id" => { "type" => "string" },
                      "status" => { "type" => "string", "enum" => ["pending"] }
                    )
                  }
                }
              }
            }
          }
        }
      }
    }
  end

  def object_schema(properties)
    { "type" => "object", "required" => properties.keys, "properties" => properties }
  end

  def required_unmapped_fields(model)
    model.diagnostics
      .select { |diagnostic| diagnostic.code == "FIELD-REQUIRED-UNMAPPED-001" }
      .map { |diagnostic| diagnostic.details.fetch(:provider_field) }
      .sort
  end

  def field_diagnostic_signature(model)
    model.diagnostics
      .select { |diagnostic| diagnostic.code == "FIELD-REQUIRED-UNMAPPED-001" }
      .map { |diagnostic| [diagnostic.message, diagnostic.details] }
      .sort_by(&:first)
  end

  def specification
    <<~YAML
      openapi: 3.0.3
      info: { title: Fixture, version: "1" }
      paths:
        /payouts:
          post:
            operationId: createPayout
            summary: Create payout
            requestBody:
              content:
                application/json:
                  schema:
                    type: object
                    required: [amount, merchant_account]
                    properties:
                      amount: { type: integer, description: Amount in minor units }
                      merchant_account: { type: string }
            responses:
              "201":
                description: Created
                content:
                  application/json:
                    schema:
                      type: object
                      required: [id, status]
                      properties:
                        id: { type: string }
                        status: { type: string, enum: [pending] }
    YAML
  end

  def semantic_fields_specification
    <<~YAML
      openapi: 3.0.3
      info: { title: Fixture, version: "1" }
      paths:
        /payouts:
          post:
            operationId: createPayout
            summary: Create payout
            requestBody:
              content:
                application/json:
                  schema:
                    type: object
                    required: [amount, checksum, check_sum, checkSum, summary, summary_value, reference_currency]
                    properties:
                      amount: { type: integer, description: Amount in minor units }
                      value: { type: number, description: Payment value }
                      checksum: { type: string }
                      check_sum: { type: string }
                      checkSum: { type: string }
                      summary: { type: string }
                      summary_value: { type: string }
                      reference_currency: { type: string }
            responses:
              "201":
                description: Created
                content:
                  application/json:
                    schema:
                      type: object
                      required: [id, status]
                      properties:
                        id: { type: string }
                        status: { type: string, enum: [pending] }
    YAML
  end
end
