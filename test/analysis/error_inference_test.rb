# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Analysis
    class ErrorInferenceTest < Minitest::Test
      # The declared error vocabulary is read by keyword onto platform actions,
      # every reading reported, and only the amount limit refuses an operation
      # on its own.
      def test_declared_codes_are_read_by_keyword_and_reported
        model = AnalysisFixtures.analyze(
          File.join(AnalysisFixtures::ROOT, "docs/provider_api.yaml"), "novapay"
        )
        errors = model.mappings.fetch(:errors)

        assert_equal "reject", errors.fetch("amount_limit_exceeded")
        assert_equal "reject", errors.fetch("validation_error")
        assert_equal "reject", errors.fetch("recipient_not_found")
        assert_equal "retry_later", errors.fetch("insufficient_balance")
        assert_equal "retry_later", errors.fetch("bank_unavailable")
        assert_equal "backoff", errors.fetch("rate_limit_exceeded")
        assert_equal "reconcile", errors.fetch("internal_error")
        reported = model.diagnostics.select { |item| item.code == "ERROR-CODE-001" }
        assert_equal 7, reported.length
        assert reported.all? { |item| item.severity == :info }
        assert ErrorInference.amount_limit_code?("amount_limit_exceeded")
        refute ErrorInference.amount_limit_code?("recipient_not_found")
        refute ErrorInference.amount_limit_code?("422")
      end

      def test_certgate_replay_is_classified_from_its_status_identifier
        model = AnalysisFixtures.analyze(
          File.join(AnalysisFixtures::ROOT, "docs/specs/certgate.yaml"), "certgate"
        )

        assert_equal "idempotent_success",
          model.mappings.fetch(:operation_errors).fetch("createSettlement").fetch("409")
      end

      def test_nested_referenced_provider_identifier_is_successful
        schema = {
          "allOf" => [
            {
              "properties" => {
                "data" => {
                  "anyOf" => [
                    { "properties" => { "settlement_id" => { "type" => "string" } } },
                    { "properties" => { "settlement_id" => { "type" => "integer" } } }
                  ]
                }
              }
            }
          ]
        }
        document = document_with_schema("Replay" => schema)
        response = { "$ref" => "#/components/responses/Replay" }

        assert_equal "idempotent_success", infer(response, document: document)
      end

      def test_data_without_a_provider_identifier_is_a_conflict
        schema = {
          "type" => "object",
          "properties" => {
            "data" => {
              "type" => "object",
              "properties" => { "message" => { "type" => "string" } }
            }
          }
        }

        assert_equal "conflict", infer(response_for(schema))
      end

      def test_status_path_placeholder_is_an_identifier_even_with_provider_specific_spelling
        response = response_for(
          "properties" => { "opaque_handle" => { "type" => "integer" } }
        )
        operations = [
          create_operation(response),
          status_operation(path: "/payments/{opaque_handle}")
        ]

        action = inference(operations).call.operations.fetch("createPayment").fetch("409")

        assert_equal "idempotent_success", action
      end

      def test_generic_exact_id_is_allowed_but_non_scalar_identifier_is_not
        assert_equal "idempotent_success",
          infer(response_for("properties" => { "id" => { "type" => "string" } }))
        assert_equal "conflict",
          infer(response_for("properties" => { "transaction_id" => { "type" => "object" } }))
        assert_equal "conflict",
          infer(response_for("properties" => { "transaction_id" => { "type" => "number" } }))
        assert_equal "idempotent_success",
          infer(response_for("properties" => { "payment_id" => { "type" => %w[string null] } }))
        assert_equal "conflict",
          infer(response_for("properties" => { "payment_id" => { "type" => "null" } }))
      end

      def test_provider_specific_psp_reference_is_a_replay_identifier
        response = response_for("properties" => { "pspReference" => { "type" => "string" } })

        assert_equal "idempotent_success", infer(response)
      end

      def test_recursive_references_terminate_without_inventing_an_identifier
        document = document_with_schema(
          "Replay" => {
            "type" => "object",
            "properties" => { "next" => { "$ref" => "#/components/schemas/Replay" } }
          }
        )

        assert_equal "conflict", infer(response_for("$ref" => "#/components/schemas/Replay"), document: document)
      end

      def test_schema_and_response_order_do_not_change_the_result
        left = {
          "oneOf" => [
            { "properties" => { "data" => {}, "transfer_id" => { "type" => "string" } } },
            { "properties" => { "transfer_id" => { "type" => "string" }, "data" => {} } }
          ]
        }
        right = { "oneOf" => left.fetch("oneOf").reverse }
        first = create_operation(response_for(left), responses: { "500" => {}, "409" => response_for(left) })
        second = create_operation(response_for(right), responses: { "409" => response_for(right), "500" => {} })

        first_result = inference([first, status_operation]).call
        second_result = inference([status_operation, second]).call

        assert_equal first_result.to_h, second_result.to_h
        assert_equal "idempotent_success", first_result.operations.fetch("createPayment").fetch("409")
      end

      private

      def infer(response, document: { "openapi" => "3.1.0" })
        inference([create_operation(response), status_operation], document: document)
          .call.operations.fetch("createPayment").fetch("409")
      end

      def inference(operations, document: { "openapi" => "3.1.0" })
        ErrorInference.new(operations: operations, view: DocumentView.new(document))
      end

      def response_for(schema)
        { "content" => { "application/json" => { "schema" => schema } } }
      end

      def document_with_schema(schemas)
        {
          "openapi" => "3.1.0",
          "components" => {
            "schemas" => schemas,
            "responses" => { "Replay" => response_for("$ref" => "#/components/schemas/Replay") }
          }
        }
      end

      def create_operation(response, responses: { "409" => response })
        operation(
          id: "createPayment", role: :create, method: "post", path: "/payments", responses: responses
        )
      end

      def status_operation(path: "/payments/{settlement_id}")
        operation(
          id: "getPayment", role: :status, method: "get", path: path,
          responses: { "200" => {} }
        )
      end

      def operation(id:, role:, method:, path:, responses:)
        escaped = path.gsub("~", "~0").gsub("/", "~1")
        Domain::HIR::Operation.new(
          id: id,
          method: method,
          path: path,
          direction: :outbound,
          role: role,
          summary: "fixture",
          parameters: [],
          request_schema: nil,
          responses: responses,
          auth: [],
          source: Domain::Source.new(path: "fixture.yaml", pointer: "#/paths/#{escaped}/#{method}")
        )
      end
    end
  end
end
