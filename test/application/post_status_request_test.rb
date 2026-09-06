# frozen_string_literal: true

require "json"
require "psych"
require "tmpdir"
require_relative "test_helper"
require_relative "../conformance/test_helper"

module PayCompiler
  module Application
    class PostStatusRequestTest < Minitest::Test
      ROOT = File.expand_path("../..", __dir__)

      def test_post_status_body_is_lowered_verified_and_sent
        with_post_status_spec do |spec_path|
          profile = Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
          result = CompileSpecification.new.call(
            spec_path: spec_path, provider_name: "post_status", profile: profile
          )

          assert_predicate result, :success?, result.diagnostics.map(&:message).join("\n")
          assert_equal(
            { "payout_id" => "operation.provider_operation_id" },
            result.compilation.hir.mappings.fetch(:status_request_fields)
          )
          request = result.compilation.mir.procedure(:fetch_status).instructions.find do |instruction|
            instruction.opcode == :http_request
          end
          assert_equal "%status_payload", request.arguments.fetch(:body)
          assert_predicate IR::Verifier.new.call(result.compilation.mir), :success?
          tampered = replace_status_payload(
            result.compilation.mir,
            "payout_id" => "operation.id"
          )
          verification = IR::Verifier.new.call(tampered)
          assert_includes verification.diagnostics.map(&:code), "MIR-HTTP-001"

          with_generated_service(result.compilation) do |service|
            captured = nil
            response = Struct.new(:code, :body, :headers).new(
              "200",
              JSON.generate(
                id: "np_7f3a9b2c", external_id: "op_abc123", status: "completed",
                amount: 150_000, currency: "RUB"
              ),
              {}
            )
            service.define_singleton_method(:perform_request) do |method, path, **arguments|
              captured = [method, path, arguments]
              response
            end
            operation = {
              id: "op_abc123", provider_operation_id: "np_7f3a9b2c",
              amount: "1500", currency: "RUB"
            }

            fetched = service.fetch_status(operation)

            assert fetched.ok?, fetched.message
            assert_equal "POST", captured.fetch(0)
            assert_equal "/payouts/get", captured.fetch(1)
            assert_equal({ "payout_id" => "np_7f3a9b2c" }, captured.fetch(2).fetch(:payload))
          end
        end
      end

      private

      def with_post_status_spec
        document = Psych.safe_load_file(
          File.join(ROOT, "docs/provider_api.yaml"), permitted_classes: [], permitted_symbols: [], aliases: true
        )
        status = document.fetch("paths").delete("/payouts/{payout_id}").fetch("get")
        status.delete("parameters")
        status["requestBody"] = {
          "required" => true,
          "content" => {
            "application/json" => {
              "schema" => {
                "type" => "object", "required" => ["payout_id"],
                "properties" => { "payout_id" => { "type" => "string" } }
              }
            }
          }
        }
        document.fetch("paths")["/payouts/get"] = { "post" => status }

        Dir.mktmpdir("paycompiler-post-status") do |directory|
          path = File.join(directory, "provider.yaml")
          File.binwrite(path, Psych.dump(document))
          yield path
        end
      end

      def with_generated_service(compilation)
        Dir.mktmpdir("paycompiler-post-status-service") do |directory|
          context = Emission::Context.new(compilation, strict_mir: true)
          service_path = File.join(directory, context.service_filename)
          harness_path = File.join(directory, "platform_contract.rb")
          File.write(service_path, Emission::RubyServiceRenderer.new(context).render.content)
          File.write(harness_path, Conformance::HarnessRenderer.new(context).render)
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
          load harness_path
          load service_path
          yield Provider.const_get("#{context.provider_class}Service").new
        ensure
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
        end
      end

      def replace_status_payload(program, fields)
        procedures = program.procedures.map do |procedure|
          next procedure unless procedure.name == :fetch_status

          instructions = procedure.instructions.map do |instruction|
            next instruction unless instruction.result == "%status_payload"

            IR::Instruction.new(**instruction.to_h.merge(arguments: { fields: fields }))
          end
          IR::Procedure.new(**procedure.to_h.merge(instructions: instructions))
        end
        IR::Program.new(**program.to_h.merge(procedures: procedures))
      end
    end
  end
end
