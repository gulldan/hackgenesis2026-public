# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Analysis
    class StatusRequestInferenceTest < Minitest::Test
      def test_maps_the_single_provider_identifier_and_reports_other_required_fields
        operation = Domain::HIR::Operation.new(
          id: "getPayment", method: "POST", path: "/payments/get",
          direction: :outbound, role: :status, summary: "Get payment",
          parameters: [],
          request_schema: {
            "type" => "object",
            "required" => %w[payment_id merchant_account],
            "properties" => {
              "payment_id" => { "type" => "string" },
              "merchant_account" => { "type" => "string" }
            }
          },
          responses: {}, auth: [],
          source: Domain::Source.new(path: "spec.yml", pointer: "#/paths/~1payments~1get/post")
        )
        diagnostics = Diagnostics::Bag.new

        fields = StatusRequestInference.new(diagnostics: diagnostics).call(operation)

        assert_equal({ "payment_id" => "operation.provider_operation_id" }, fields)
        unresolved = diagnostics.to_a.select { |item| item.code == "FIELD-REQUIRED-UNMAPPED-001" }
        assert_equal ["merchant_account"], unresolved.map { |item| item.details.fetch(:provider_field) }
        assert_equal ["getPayment"], unresolved.map { |item| item.details.fetch(:operation_id) }
      end

      def test_does_not_add_a_body_contract_to_get_status_operations
        operation = Domain::HIR::Operation.new(
          id: "getPayment", method: "GET", path: "/payments/{payment_id}",
          direction: :outbound, role: :status, summary: "Get payment",
          parameters: [],
          request_schema: {
            "required" => ["payment_id"],
            "properties" => { "payment_id" => { "type" => "string" } }
          },
          responses: {}, auth: [],
          source: Domain::Source.new(path: "spec.yml", pointer: "#/paths/~1payments/get")
        )
        diagnostics = Diagnostics::Bag.new

        assert_empty StatusRequestInference.new(diagnostics: diagnostics).call(operation)
        assert_empty diagnostics.to_a
      end
    end
  end
end
