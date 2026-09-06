# frozen_string_literal: true

require "psych"
require "tmpdir"
require_relative "test_helper"

module PayCompiler
  module IR
    class MultistepLoweringTest < Minitest::Test
      include IRTestSupport

      def test_create_and_confirm_are_ordered_and_bound_by_the_declared_path_name
        source_path = File.join(IRTestSupport::ROOT, IRTestSupport::SPECIFICATIONS.fetch(:steppepay))
        ingestion = Ingestion::Loader.call(source_path)
        hir = Analysis::Analyzer.new(
          document: ingestion.document,
          source_path: source_path,
          provider_name: "steppepay"
        ).call
        program = Lowerer.new(hir, profile: profile_for(:steppepay)).call
        requests = program.procedure(:create_request).instructions.select { |instruction| instruction.opcode == :http_request }

        assert_equal 2, requests.length
        create, confirm = requests
        assert_equal ["POST", "/transfers"], create.arguments.values_at(:method, :path)
        assert_equal ["POST", "/transfers/{transfer_id}/confirm"], confirm.arguments.values_at(:method, :path)
        assert_equal({ "transfer_id" => "%follow_up_1_transfer_id" }, confirm.arguments.fetch(:path_parameters))
        assert_equal "%response", confirm.arguments.fetch(:prerequisite_response)
        assert_equal ["200"], confirm.arguments.fetch(:prerequisite_success_statuses)
        assert_equal ["never", "never"], requests.map { |request| request.arguments.fetch(:retry_policy) }
        assert(requests.all? { |request| request.arguments.dig(:unknown_outcome, :action) == "reconcile" })
        assert(requests.all? { |request| request.arguments.dig(:unknown_outcome, :persistent_dispatch_claim) == false })
        assert_equal "conflict", confirm.arguments.fetch(:response_actions).fetch("409")
        assert_equal "%follow_up_1_response.status", program.procedure(:create_request).terminator.arguments.fetch(:value)
        assert_predicate Verifier.new.call(program), :success?
      end

      def test_each_money_moving_operation_has_its_own_stable_idempotency_derivation
        source_path = File.join(IRTestSupport::ROOT, IRTestSupport::SPECIFICATIONS.fetch(:steppepay))
        document = Psych.safe_load(File.binread(source_path), aliases: false)
        operations = [
          document.dig("paths", "/transfers", "post"),
          document.dig("paths", "/transfers/{transfer_id}/confirm", "post")
        ]
        operations.each do |operation|
          operation.fetch("parameters") << {
            "name" => "Idempotency-Key", "in" => "header", "required" => true,
            "schema" => { "type" => "string" }
          }
        end

        Dir.mktmpdir("paycompiler-multistep-keys") do |directory|
          synthetic_path = File.join(directory, "steppepay.yaml")
          File.binwrite(synthetic_path, Psych.dump(document))
          ingestion = Ingestion::Loader.call(synthetic_path)
          hir = Analysis::Analyzer.new(
            document: ingestion.document,
            source_path: synthetic_path,
            provider_name: "steppepay"
          ).call
          profile = profile_for(:steppepay)
          program = Lowerer.new(hir, profile: profile).call
          procedure = program.procedure(:create_request)
          requests = procedure.instructions.select { |instruction| instruction.opcode == :http_request }
          key_references = requests.map { |request| request.arguments.fetch(:headers).fetch("Idempotency-Key") }
          definitions = procedure.instructions.to_h { |instruction| [instruction.result, instruction] }

          assert_equal 2, key_references.uniq.length
          namespaces = []
          requests.zip(key_references).each do |request, reference|
            derivation = definitions.fetch(reference)
            assert_equal :uuid5, derivation.opcode
            assert_equal "%platform_id", derivation.arguments.fetch(:name)
            assert_equal request.arguments.fetch(:operation_id), derivation.arguments.fetch(:operation_id)
            namespaces << derivation.arguments.fetch(:namespace)
          end
          assert_equal 2, namespaces.uniq.length
          compilation = Compilation.new(
            provider_name: "steppepay", source_path: synthetic_path,
            spec_digest: ingestion.source_digest, profile: profile, hir: hir, mir: program,
            operations: hir.operations, mappings: hir.mappings, diagnostics: hir.diagnostics,
            provenance: hir.provenance
          )
          context = Emission::Context.new(compilation)
          assert_equal "Idempotency-Key", context.idempotency_header
          assert_equal "Idempotency-Key", context.follow_up_steps.first.fetch("idempotency_header")
          assert_predicate Verifier.new.call(program), :success?
        end
      end
    end
  end
end
