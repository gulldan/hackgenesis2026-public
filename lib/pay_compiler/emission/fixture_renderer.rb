# frozen_string_literal: true

require "bigdecimal"
require_relative "schema_examples"
require_relative "support"

module PayCompiler
  module Emission
    class FixtureRenderer
      def initialize(context)
        @context = context
      end

      def render
        Support.json(fixture_document)
      end

      private

      attr_reader :context

      def fixture_document
        document = {
          "provider" => context.provider_name,
          "create_request" => create_fixture,
          "fetch_status" => status_fixture,
          "callback" => callback_fixture,
          "callback_failed" => failed_callback_fixture
        }
        document.reject { |_key, value| value.nil? }
      end

      def create_fixture
        operation = context.create_operation
        return nil unless operation

        fixture = {
          "method" => operation.method,
          "path" => operation.path,
          "request" => request_example(operation)
        }
        # The example is the logical payload; a form-encoded operation sends it
        # bracket-nested, so the fixture names the encoding rather than
        # pretending the JSON object is the wire body.
        fixture["media_type"] = operation.request_media_type if MediaTypes.form?(operation.request_media_type)
        response_examples(operation).each { |key, value| fixture[key] = value }
        fixture
      end

      def status_fixture
        operation = context.status_operation
        return nil unless operation

        fixture = { "method" => operation.method, "path" => operation.path }
        response_examples(operation).each { |key, value| fixture[key] = value }
        fixture
      end

      def callback_fixture
        operation = context.callback_operation
        return nil unless operation

        payloads = SchemaExamples.all(operation.request_schema)
        payload = payloads.find { |item| mapped_callback_status(item) == "approved" } || payloads.first || fallback_callback
        {
          "payload" => payload,
          "expected_operation_status" => mapped_callback_status(payload)
        }
      end

      def failed_callback_fixture
        operation = context.callback_operation
        return nil unless operation

        payloads = SchemaExamples.all(operation.request_schema)
        payload = payloads.find { |item| mapped_callback_status(item) == "rejected" }
        return nil unless payload

        {
          "payload" => payload,
          "expected_operation_status" => "rejected"
        }
      end

      def request_example(operation)
        example = SchemaExamples.all(operation.request_schema).first
        return example unless example.nil? || example == {}

        fallback_request
      end

      def response_examples(operation)
        context.response_pairs(operation).sort_by { |status, _response| status.to_s }.each_with_object({}) do |(status, response), output|
          example = SchemaExamples.all(response).first
          next if example.nil?

          output["response_#{status}"] = example
        end
      end

      def fallback_request
        amount = BigDecimal(context.minimum_amount || "1")
        # A provider that publishes no currency enum and no default has not
        # said the fixture is impossible, only that it did not choose. The
        # money contract chooses from the platform's nominal currency and the
        # reviewed registry, so the fixture is written instead of the whole
        # emission failing over one undeclared field.
        currency = context.fixture_currency
        encoded_amount = context.encode_money(amount, { "currency" => currency })
        request = { "amount" => encoded_amount, "currency" => currency, "external_id" => "op_example" }
        request
      end

      def fallback_callback
        status = context.status_map.keys.first
        { "event" => context.callback_events.first, "id" => "provider_operation_example", "status" => status }.compact
      end

      def mapped_callback_status(payload)
        status = payload.is_a?(Hash) ? Support.read(payload, :status) : nil
        context.status_map.fetch(status.to_s, "in_progress")
      end
    end
  end
end
