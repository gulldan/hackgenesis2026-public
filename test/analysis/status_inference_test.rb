# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Analysis
    class StatusInferenceTest < Minitest::Test
      def test_uses_primary_success_status_and_ignores_unrelated_state_machines
        diagnostics = Diagnostics::Bag.new
        statuses = StatusInference.new(
          document: { "openapi" => "3.0.3", "paths" => {} },
          operations: [status_operation, unrelated_operation],
          provider_name: "fixture",
          diagnostics: diagnostics
        ).call

        assert_equal(
          { "pending" => "in_progress", "completed" => "approved" },
          statuses
        )
        assert_empty diagnostics.to_a.select { |diagnostic| diagnostic.code == "STATUS-UNMAPPED-001" }
      end

      def test_event_only_callback_derives_only_closed_unambiguous_suffixes
        diagnostics = Diagnostics::Bag.new
        callback = operation(
          id: "paymentCallback",
          role: :callback,
          direction: :inbound,
          request_schema: {
            "properties" => {
              "event" => { "enum" => ["payment.completed", "payment.failed"] }
            }
          },
          responses: { "204" => {} }
        )

        statuses = StatusInference.new(
          document: { "openapi" => "3.0.3", "paths" => {} },
          operations: [callback],
          provider_name: "fixture",
          diagnostics: diagnostics
        ).call

        assert_equal({ "completed" => "approved", "failed" => "rejected" }, statuses)
        assert_empty diagnostics.to_a.select { |entry| entry.code == "STATUS-UNMAPPED-001" }
      end

      def test_unknown_event_suffix_is_not_guessed
        diagnostics = Diagnostics::Bag.new
        callback = operation(
          id: "paymentCallback",
          role: :callback,
          direction: :inbound,
          request_schema: { "properties" => { "event" => { "const" => "payment.updated" } } },
          responses: { "204" => {} }
        )

        statuses = StatusInference.new(
          document: { "openapi" => "3.0.3", "paths" => {} },
          operations: [callback],
          provider_name: "fixture",
          diagnostics: diagnostics
        ).call

        assert_equal({ "updated" => "unresolved" }, statuses)
        diagnostic = diagnostics.to_a.find { |entry| entry.code == "STATUS-UNMAPPED-001" }
        refute_nil diagnostic
        assert_equal "updated", diagnostic.details.fetch(:provider_status)
      end

      # The provider declares one status twice, in two spellings. Both rows stay
      # in the map because the wire carries whichever it likes, but an operator
      # is asked about it once.
      def test_a_status_declared_in_two_cases_is_mapped_twice_and_asked_once
        diagnostics = Diagnostics::Bag.new
        status = operation(
          id: "getCheckout", role: :status,
          responses: {
            "200" => response("status" => { "enum" => %w[SUCCESSFUL successful SELECTING_TIP selecting_tip] })
          }
        )

        statuses = StatusInference.new(
          document: { "openapi" => "3.0.3", "paths" => {} },
          operations: [status], provider_name: "sumup", diagnostics: diagnostics
        ).call

        assert_equal(
          { "SUCCESSFUL" => "approved", "successful" => "approved",
            "SELECTING_TIP" => "unresolved", "selecting_tip" => "unresolved" },
          statuses
        )
        unmapped = diagnostics.to_a.select { |entry| entry.code == "STATUS-UNMAPPED-001" }
        assert_equal ["SELECTING_TIP"], unmapped.map { |entry| entry.details.fetch(:provider_status) }
      end

      # No enum, but the document still shows the vocabulary. It is read so the
      # compiler can say what it found; nothing about it is a contract.
      def test_a_status_without_an_enum_is_read_from_the_documents_own_evidence
        status = operation(
          id: "getPayment", role: :status,
          responses: {
            "200" => response(
              "status" => {
                "type" => "string",
                "description" => "Possible values: pending, settled, returned."
              }
            )
          }
        )

        assert_equal(
          { "pending" => "in_progress", "settled" => "approved", "returned" => "rejected" },
          infer([status])
        )
      end

      def test_an_example_is_read_only_when_nothing_declares_the_vocabulary
        declared = operation(
          id: "getPayment", role: :status,
          responses: {
            "200" => response("status" => { "enum" => %w[pending settled], "example" => "reticulating" })
          }
        )

        assert_equal({ "pending" => "in_progress", "settled" => "approved" }, infer([declared]))
      end

      def test_any_of_response_wrapper_contributes_every_closed_status_branch
        status = operation(
          id: "getPayment",
          role: :status,
          responses: {
            "200" => {
              "content" => {
                "application/json" => {
                  "schema" => {
                    "anyOf" => [
                      { "properties" => { "status" => { "const" => "pending" } } },
                      { "properties" => { "status" => { "enum" => %w[completed failed] } } }
                    ]
                  }
                }
              }
            }
          }
        )

        statuses = infer([status])

        assert_equal(
          { "completed" => "approved", "failed" => "rejected", "pending" => "in_progress" },
          statuses
        )
      end

      def test_any_of_event_wrapper_contributes_every_event_only_callback_branch
        callback = operation(
          id: "paymentCallback",
          role: :callback,
          direction: :inbound,
          request_schema: {
            "anyOf" => [
              { "properties" => { "event" => { "const" => "payment.completed" } } },
              { "properties" => { "event" => { "const" => "payment.failed" } } }
            ]
          },
          responses: { "204" => {} }
        )

        statuses = infer([callback])

        assert_equal({ "completed" => "approved", "failed" => "rejected" }, statuses)
      end

      def test_idempotent_success_409_status_is_inferred_independent_of_response_order
        create = operation(
          id: "createPayment",
          role: :create,
          responses: {
            "201" => response(
              "id" => { "type" => "string" },
              "status" => { "enum" => ["pending"] }
            ),
            "409" => response(
              "id" => { "type" => "string" },
              "status" => { "enum" => ["created"] }
            )
          }
        )
        variants = [create, create.with(responses: create.responses.to_a.reverse.to_h)]

        mappings = variants.map do |operation|
          infer([operation], operation_errors: { "createPayment" => { "409" => "idempotent_success" } })
        end

        expected = { "created" => "in_progress", "pending" => "in_progress" }
        assert_equal [expected, expected], mappings
      end

      def test_bare_numeric_statuses_are_not_guessed
        status = operation(
          id: "getPayment",
          role: :status,
          responses: {
            "200" => response("state" => { "type" => "integer", "enum" => [0, 1, 2] })
          }
        )
        diagnostics = Diagnostics::Bag.new

        statuses = StatusInference.new(
          document: { "openapi" => "3.0.3", "paths" => {} },
          operations: [status], provider_name: "fixture", diagnostics: diagnostics
        ).call

        assert_equal({ "0" => "unresolved", "1" => "unresolved", "2" => "unresolved" }, statuses)
        assert_equal [0, 1, 2], diagnostics.to_a.map { |entry| entry.details.fetch(:provider_status) }
      end

      def test_numbered_status_descriptions_use_the_declared_meaning
        status = operation(
          id: "getPayment",
          role: :status,
          responses: {
            "200" => response(
              "state" => {
                "type" => "integer",
                "description" => "0 = draft, 1 = in flight, 2 = delivered, 3 = returned, 4 = cancelled by operator."
              }
            )
          }
        )

        assert_equal(
          {
            "0" => "in_progress", "1" => "in_progress", "2" => "approved",
            "3" => "rejected", "4" => "rejected"
          },
          infer([status])
        )
      end

      private

      def infer(operations, operation_errors: {})
        StatusInference.new(
          document: { "openapi" => "3.0.3", "paths" => {} },
          operations: operations,
          provider_name: "fixture",
          diagnostics: Diagnostics::Bag.new,
          operation_errors: operation_errors
        ).call
      end

      def status_operation
        operation(
          id: "getPayment", role: :status,
          responses: {
            "200" => response(
              "status" => { "type" => "string", "enum" => %w[pending completed] },
              "seller_protection" => {
                "type" => "object",
                "properties" => { "status" => { "type" => "string", "enum" => %w[ELIGIBLE NOT_ELIGIBLE] } }
              }
            ),
            "400" => response("status" => { "type" => "string", "enum" => ["invalid_request"] })
          }
        )
      end

      def unrelated_operation
        operation(
          id: "getWebhook", role: :unknown,
          direction: :inbound,
          request_schema: {
            "type" => "object",
            "properties" => { "status" => { "type" => "string", "enum" => %w[active inactive] } }
          },
          responses: { "200" => response("status" => { "type" => "string", "enum" => %w[active inactive] }) }
        )
      end

      def operation(id:, role:, responses:, direction: :outbound, request_schema: nil)
        Domain::HIR::Operation.new(
          id: id, method: "GET", path: "/#{id}", direction: direction,
          role: role, summary: id, parameters: [], request_schema: request_schema,
          responses: responses, auth: [],
          source: Domain::Source.new(path: "spec.yaml", pointer: "#/paths/#{id}/get")
        )
      end

      def response(properties)
        {
          "content" => {
            "application/json" => {
              "schema" => { "type" => "object", "properties" => properties }
            }
          }
        }
      end
    end
  end
end
