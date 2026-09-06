# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require_relative "test_helper"

module PayCompiler
  module Application
    class Swagger2SupportTest < Minitest::Test
      ROOT = File.expand_path("../..", __dir__)

      def test_swagger_two_reaches_verified_mir_and_generated_artifacts
        Dir.mktmpdir("paycompiler-swagger2") do |directory|
          spec_path = File.join(directory, "legacy_pay.yaml")
          output_path = File.join(directory, "output")
          File.binwrite(spec_path, swagger_source)

          result = GenerateIntegration.new.call(
            spec_path: spec_path,
            provider_name: "legacy_pay",
            profile: Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml")),
            output_dir: output_path
          )

          assert_predicate result, :success?, result.diagnostics.join("\n")
          assert_equal "2.0", result.compilation.metadata.fetch(:openapi)
          assert_equal %w[https://api.legacy-pay.example/v2],
            result.compilation.hir.transport.fetch("provider_server_urls")
          assert_equal %w[CreatePayment Payment], result.compilation.hir.schemas.keys.sort
          assert_equal "api_key", result.compilation.hir.mappings.dig(:auth_plan, "schemes", 0, "kind")
          assert_equal "pending", result.compilation.hir.mappings.fetch(:statuses).keys.first

          create = result.compilation.operations.find { |operation| operation.role == :create }
          status = result.compilation.operations.find { |operation| operation.role == :status }
          assert_equal "object", create.request_schema.fetch("type")
          assert_equal "GET", status.method
          assert_equal "status", response_path(result.compilation, :fetch_status, :status)

          unresolved = { "$ref" => "#/definitions/Payment" }
          assert_equal "status",
            Emission::ContextParts::SchemaNavigator.new(result.compilation.hir.schemas)
              .field_path(unresolved, ["status"])
          assert_equal "object", Conformance::SpecTools.resolve(
            unresolved, result.compilation.hir.schemas
          ).fetch("type")
          assert_equal "status", IR::ResponsePathResolver.new(result.compilation.hir).call(
            status.with(responses: { "200" => { "schema" => unresolved } }), success_statuses: ["200"]
          ).fetch(:status)

          service_path = result.artifacts.fetch("legacy_pay_service.rb")
          stdout, stderr, process = Open3.capture3(RbConfig.ruby, "-c", service_path)
          assert process.success?, "#{stdout}\n#{stderr}"
          assert_includes File.binread(service_path), 'AUTH_HEADER = "X-API-Key"'
          assert_includes File.binread(result.artifacts.fetch("generation.json")), '"source_dialect": "swagger"'
        end
      end

      private

      def response_path(compilation, procedure_name, name)
        procedure = compilation.mir.procedures.find { |candidate| candidate.name == procedure_name }
        request = procedure.instructions.find { |instruction| instruction.opcode == :http_request }
        request.arguments.fetch(:response_paths).fetch(name)
      end

      def swagger_source
        <<~YAML
          swagger: "2.0"
          info:
            title: Legacy Pay
            version: "1"
          schemes: [https]
          host: api.legacy-pay.example
          basePath: /v2
          consumes: [application/json]
          produces: [application/json]
          securityDefinitions:
            ApiKey:
              type: apiKey
              in: header
              name: X-API-Key
          security:
            - ApiKey: []
          paths:
            /payments:
              post:
                operationId: createPayment
                parameters:
                  - name: Idempotency-Key
                    in: header
                    required: true
                    type: string
                  - name: payment
                    in: body
                    required: true
                    schema:
                      $ref: "#/definitions/CreatePayment"
                responses:
                  "201":
                    description: created
                    schema:
                      $ref: "#/definitions/Payment"
            /payments/{payment_id}:
              get:
                operationId: getPayment
                parameters:
                  - name: payment_id
                    in: path
                    required: true
                    type: string
                responses:
                  "200":
                    description: found
                    schema:
                      $ref: "#/definitions/Payment"
          definitions:
            CreatePayment:
              type: object
              required: [amount, currency, external_id]
              properties:
                amount: { type: integer, description: Amount in minor units }
                currency: { type: string, enum: [USD] }
                external_id: { type: string }
            Payment:
              type: object
              required: [id, status, amount, currency]
              properties:
                id: { type: string }
                status: { type: string, enum: [pending, completed, failed] }
                amount: { type: integer, description: Amount in minor units }
                currency: { type: string, enum: [USD] }
        YAML
      end
    end
  end
end
