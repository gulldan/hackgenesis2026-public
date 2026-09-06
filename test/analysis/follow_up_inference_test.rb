# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Analysis
    class FollowUpInferenceTest < Minitest::Test
      def test_steppepay_explicit_confirm_is_bound_inside_create_request
        model = AnalysisFixtures.model("steppepay")
        flow = model.mappings.fetch(:flow)

        assert_equal :create_request, flow.fetch(:placement)
        assert_equal 1, flow.fetch(:steps).length
        step = flow.fetch(:steps).first
        assert_equal "post_transfers_transfer_id_confirm", step.fetch(:operation_id)
        assert_equal(
          { "transfer_id" => { response: "post_transfers", path: "transfer_id" } },
          step.fetch(:path_bindings)
        )
        assert_equal "conflict", model.mappings.dig(:operation_errors, "post_transfers_transfer_id_confirm", "409")
        assert_empty model.diagnostics.select { |diagnostic| diagnostic.code == "FLOW-MULTISTEP-001" }
      end

      def test_a_related_endpoint_is_not_called_without_explicit_sequence_evidence
        diagnostics = Diagnostics::Bag.new
        flow = FollowUpInference.new(
          document: {}, diagnostics: diagnostics,
          operations: [create_operation("Creates a payment."), confirm_operation]
        ).call

        assert_empty flow.fetch(:steps)
        assert_empty diagnostics.to_a
      end

      private

      def create_operation(summary)
        Domain::HIR::Operation.new(
          id: "createPayment", method: "POST", path: "/payments", direction: :outbound,
          role: :create, summary: summary, parameters: [], request_schema: {},
          responses: {
            "201" => {
              "content" => {
                "application/json" => {
                  "schema" => { "type" => "object", "properties" => { "payment_id" => { "type" => "string" } } }
                }
              }
            }
          },
          auth: [], source: Domain::Source.new(path: "spec.yaml", pointer: "#/paths/~1payments/post")
        )
      end

      def confirm_operation
        Domain::HIR::Operation.new(
          id: "confirmPayment", method: "POST", path: "/payments/{payment_id}/confirm", direction: :outbound,
          role: :follow_up, summary: "Confirm payment", request_schema: {}, responses: { "200" => {} }, auth: [],
          parameters: [{ "name" => "payment_id", "in" => "path", "required" => true }],
          source: Domain::Source.new(path: "spec.yaml", pointer: "#/paths/~1payments~1{payment_id}~1confirm/post")
        )
      end
    end
  end
end
