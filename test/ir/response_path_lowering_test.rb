# frozen_string_literal: true

require "timeout"
require_relative "test_helper"

module PayCompiler
  module IR
    class ResponsePathLoweringTest < Minitest::Test
      include IRTestSupport

      EXPECTED_PATHS = {
        status: "data.status",
        provider_id: "data.payout_id",
        platform_id: "external_id",
        amount: "money.value",
        currency: "money.currency"
      }.freeze
      EXPECTED_IDENTIFIER_TYPES = { provider_id: "string", platform_id: "string" }.freeze

      def test_response_paths_are_stable_under_schema_property_permutations
        programs = [response_properties, reverse_hash(response_properties)].map do |properties|
          Lowerer.new(hir_with_response_properties(properties), profile: profile).call
        end

        programs.each do |program|
          requests = response_requests(program)
          assert_equal EXPECTED_PATHS, requests.fetch("createPayout").arguments.fetch(:response_paths)
          assert_equal EXPECTED_PATHS, requests.fetch("getPayoutStatus").arguments.fetch(:response_paths)
          assert_equal EXPECTED_IDENTIFIER_TYPES,
            requests.fetch("createPayout").arguments.fetch(:response_identifier_types)
          assert_equal EXPECTED_IDENTIFIER_TYPES,
            requests.fetch("getPayoutStatus").arguments.fetch(:response_identifier_types)

          extraction = program.procedure(:create_request).instructions.find do |instruction|
            instruction.result == "%provider_status"
          end
          assert_equal EXPECTED_PATHS.fetch(:status), extraction.arguments.fetch(:path)
        end
        assert_equal response_path_arguments(programs.first), response_path_arguments(programs.last)
      end

      def test_real_emission_context_reads_response_paths_from_mir_not_schemas
        lowered_hir = hir_with_response_properties(response_properties)
        program = Lowerer.new(lowered_hir, profile: profile).call
        divergent_hir = hir_with_response_properties(
          "status" => { "type" => "string" },
          "id" => { "type" => "string" },
          "amount" => { "type" => "integer" }
        )
        context = Emission::Context.new(compilation(divergent_hir, program))

        [context.create_operation, context.status_operation].each do |operation|
          assert_equal EXPECTED_PATHS.fetch(:status), context.response_status_path(operation)
          assert_equal EXPECTED_PATHS.fetch(:provider_id), context.response_provider_id_path(operation)
          assert_equal EXPECTED_IDENTIFIER_TYPES.fetch(:provider_id), context.response_provider_id_type(operation)
          assert_equal EXPECTED_PATHS.fetch(:platform_id), context.response_platform_id_path(operation)
          assert_equal EXPECTED_IDENTIFIER_TYPES.fetch(:platform_id), context.response_platform_id_type(operation)
          assert_equal EXPECTED_PATHS.fetch(:amount), context.response_amount_path(operation)
          assert_equal EXPECTED_PATHS.fetch(:currency), context.response_currency_path(operation)
        end
      end

      def test_real_emission_context_rejects_an_incomplete_mir_response_contract
        source_hir = hir_with_response_properties(response_properties)
        program = Lowerer.new(source_hir, profile: profile).call
        create = program.procedure(:create_request)
        instructions = create.instructions.map do |instruction|
          next instruction unless instruction.opcode == :http_request && instruction.arguments[:role] == :create

          instruction.with(arguments: instruction.arguments.except(:response_paths))
        end
        broken = program.with(
          procedures: program.procedures.map do |procedure|
            procedure.name == :create_request ? procedure.with(instructions: instructions) : procedure
          end
        )
        verification = Verifier.new.call(broken)
        refute_predicate verification, :success?
        assert(fatal_messages(verification).any? { |message| message.include?("response-path contract") })
        context = Emission::Context.new(compilation(source_hir, broken))

        error = assert_raises(Emission::InvalidCompilation) do
          context.response_status_path(context.create_operation)
        end
        assert_includes error.message, "MIR response paths are incomplete"
      end

      def test_statusless_create_is_lowered_to_an_explicit_http_success_default
        operations = source_hir.operations.map do |operation|
          next operation unless operation.role == :create

          responses = operation.responses.to_h do |status, response|
            next [status, response] unless status.to_s.match?(/\A2\d\d\z/)

            [
              status,
              {
                "content" => {
                  "application/json" => {
                    "schema" => { "properties" => { "id" => { "type" => "string" } } }
                  }
                }
              }
            ]
          end
          operation.with(responses: responses)
        end
        program = Lowerer.new(source_hir.with(operations: operations), profile: profile).call
        request = response_requests(program).fetch("createPayout")
        platform_status = program.procedure(:create_request).instructions.find do |instruction|
          instruction.result == "%platform_status"
        end

        assert_nil request.arguments.dig(:response_paths, :status)
        assert_equal "in_progress", request.arguments.fetch(:response_status_default)
        assert_equal :const, platform_status.opcode
        assert_equal({ value: "in_progress", derived_from: "http_success" }, platform_status.arguments)
        assert_predicate Verifier.new.call(program), :success?
      end

      def test_status_path_is_common_to_all_success_responses_independent_of_order
        operation = source_hir.operations.find { |candidate| candidate.role == :create }
        with_status = {
          "content" => {
            "application/json" => {
              "schema" => {
                "properties" => {
                  "data" => { "properties" => { "status" => { "type" => "string" } } }
                }
              }
            }
          }
        }
        without_status = {
          "content" => {
            "application/json" => {
              "schema" => { "properties" => { "id" => { "type" => "string" } } }
            }
          }
        }
        resolver = ResponsePathResolver.new(source_hir)

        common = [
          { "200" => with_status, "202" => with_status },
          { "202" => with_status, "200" => with_status }
        ].map do |responses|
          resolver.call(operation.with(responses: responses), success_statuses: responses.keys).fetch(:status)
        end
        partial = [
          { "200" => with_status, "202" => without_status },
          { "202" => without_status, "200" => with_status }
        ].map do |responses|
          resolver.call(operation.with(responses: responses), success_statuses: responses.keys).fetch(:status)
        end

        assert_equal ["data.status", "data.status"], common
        assert_equal [nil, nil], partial
      end

      def test_incompatible_success_response_shapes_do_not_depend_on_response_order
        flat = response_with(
          "status" => { "type" => "string" },
          "payout_id" => { "type" => "string" },
          "external_id" => { "type" => "string" },
          "amount" => { "type" => "integer" },
          "currency" => { "type" => "string" }
        )
        nested = response_with(
          "data" => {
            "properties" => {
              "status" => { "type" => "string" },
              "payout_id" => { "type" => "string" },
              "external_id" => { "type" => "string" },
              "amount" => { "type" => "integer" },
              "currency" => { "type" => "string" }
            }
          }
        )
        operation = source_hir.operations.find { |candidate| candidate.role == :create }
        resolver = ResponsePathResolver.new(source_hir)

        permutations = [
          operation.with(responses: { "200" => nested, "201" => flat, "409" => nested }),
          operation.with(responses: { "409" => nested, "201" => flat, "200" => nested })
        ]
        paths = permutations.map { |candidate| resolver.call(candidate, success_statuses: %w[200 201 409]) }

        assert_equal paths.first, paths.last
        assert_nil paths.first.fetch(:provider_id)
        assert_nil paths.first.fetch(:platform_id)
        assert_nil paths.first.fetch(:amount)
        assert_nil paths.first.fetch(:currency)
      end

      def test_identifier_types_are_common_to_every_success_response_and_order_independent
        string_ids = response_with(
          "status" => { "type" => "string" },
          "payout_id" => { "type" => "string" },
          "external_id" => { "type" => "string" }
        )
        integer_provider_id = response_with(
          "status" => { "type" => "string" },
          "payout_id" => { "type" => "integer" },
          "external_id" => { "type" => "string" }
        )
        operation = source_hir.operations.find { |candidate| candidate.role == :create }
        resolver = ResponsePathResolver.new(source_hir)

        contracts = [
          { "201" => string_ids, "409" => integer_provider_id },
          { "409" => integer_provider_id, "201" => string_ids }
        ].map do |responses|
          candidate = operation.with(responses: responses)
          paths = resolver.call(candidate, success_statuses: responses.keys)
          resolver.identifier_types(candidate, success_statuses: responses.keys, paths: paths)
        end

        assert_equal contracts.first, contracts.last
        assert_equal "mixed", contracts.first.fetch(:provider_id)
        assert_equal "string", contracts.first.fetch(:platform_id)
      end

      def test_one_of_and_any_of_require_provider_id_in_every_branch
        %w[oneOf anyOf].each do |keyword|
          schema = {
            keyword => [
              object_schema(
                "id" => { "type" => "string" },
                "status" => { "type" => "string" }
              ),
              object_schema("status" => { "type" => "string" })
            ]
          }
          hir = hir_with_create_response_schema(schema)
          program = Lowerer.new(hir, profile: profile).call
          request = response_requests(program).fetch("createPayout")

          assert_nil request.arguments.dig(:response_paths, :provider_id), keyword
          assert_includes response_contract_codes(hir, program), "CREATE-PROVIDER-ID-MISSING-001", keyword
        end
      end

      def test_alternative_provider_identifier_paths_must_be_identical
        schema = {
          "oneOf" => [
            object_schema(
              "id" => { "type" => "string" },
              "status" => { "type" => "string" }
            ),
            object_schema(
              "payout_id" => { "type" => "string" },
              "status" => { "type" => "string" }
            )
          ]
        }
        hir = hir_with_create_response_schema(schema)
        program = Lowerer.new(hir, profile: profile).call

        assert_nil response_requests(program).fetch("createPayout").arguments.dig(:response_paths, :provider_id)
        assert_includes response_contract_codes(hir, program), "CREATE-PROVIDER-ID-MISSING-001"
      end

      def test_all_of_unions_fields_split_across_conjuncts
        schema = {
          "allOf" => [
            object_schema(
              "id" => { "type" => "string" },
              "external_id" => { "type" => "string" }
            ),
            object_schema(
              "status" => { "type" => "string" },
              "amount" => { "type" => "integer" },
              "currency" => { "type" => "string" }
            )
          ]
        }
        hir = hir_with_create_response_schema(schema)
        program = Lowerer.new(hir, profile: profile).call
        paths = response_requests(program).fetch("createPayout").arguments.fetch(:response_paths)

        assert_equal "id", paths.fetch(:provider_id)
        assert_equal "external_id", paths.fetch(:platform_id)
        assert_equal "status", paths.fetch(:status)
        assert_equal "amount", paths.fetch(:amount)
        assert_equal "currency", paths.fetch(:currency)
        refute_includes response_contract_codes(hir, program), "CREATE-PROVIDER-ID-MISSING-001"
      end

      def test_provider_specific_psp_reference_is_a_provider_identifier
        schema = object_schema(
          "pspReference" => { "type" => "string" },
          "status" => { "type" => "string" }
        )
        hir = hir_with_create_response_schema(schema)
        program = Lowerer.new(hir, profile: profile).call
        request = response_requests(program).fetch("createPayout")

        assert_equal "pspReference", request.arguments.dig(:response_paths, :provider_id)
        assert_equal "string", request.arguments.dig(:response_identifier_types, :provider_id)
        refute_includes response_contract_codes(hir, program), "CREATE-PROVIDER-ID-MISSING-001"
      end

      def test_alternative_provider_identifier_types_must_agree
        schema = {
          "anyOf" => [
            object_schema(
              "id" => { "type" => "string" },
              "status" => { "type" => "string" }
            ),
            object_schema(
              "id" => { "type" => "integer" },
              "status" => { "type" => "string" }
            )
          ]
        }
        hir = hir_with_create_response_schema(schema)
        program = Lowerer.new(hir, profile: profile).call

        assert_nil response_requests(program).fetch("createPayout").arguments.dig(:response_paths, :provider_id)
        assert_includes response_contract_codes(hir, program), "CREATE-PROVIDER-ID-MISSING-001"
      end

      def test_alternative_order_and_property_order_do_not_change_paths
        branches = [
          object_schema(
            "id" => { "type" => "string" },
            "status" => { "type" => "string" },
            "external_id" => { "type" => "string" }
          ),
          object_schema(
            "external_id" => { "type" => "string" },
            "status" => { "type" => "string" },
            "id" => { "type" => "string" }
          )
        ]
        schemas = [
          { "oneOf" => branches },
          { "oneOf" => branches.reverse.map { |branch| reverse_hash(branch) } }
        ]

        paths = schemas.map do |schema|
          program = Lowerer.new(hir_with_create_response_schema(schema), profile: profile).call
          response_requests(program).fetch("createPayout").arguments.fetch(:response_paths)
        end

        assert_equal paths.first, paths.last
        assert_equal "id", paths.first.fetch(:provider_id)
        assert_equal "external_id", paths.first.fetch(:platform_id)
      end

      def test_recursive_response_reference_terminates_without_losing_direct_fields
        recursive = object_schema(
          "id" => { "type" => "string" },
          "status" => { "type" => "string" },
          "next" => { "$ref" => "#/components/schemas/RecursiveResponse" }
        )
        hir = hir_with_create_response_schema(
          { "$ref" => "#/components/schemas/RecursiveResponse" },
          schemas: source_hir.schemas.merge("RecursiveResponse" => recursive)
        )

        paths = Timeout.timeout(2) do
          program = Lowerer.new(hir, profile: profile).call
          response_requests(program).fetch("createPayout").arguments.fetch(:response_paths)
        end

        assert_equal "id", paths.fetch(:provider_id)
        assert_equal "status", paths.fetch(:status)
      end

      private

      def source_hir
        @source_hir ||= begin
          path = File.join(IRTestSupport::ROOT, IRTestSupport::SPECIFICATIONS.fetch(:novapay))
          ingestion = Ingestion::Loader.call(path)
          Analysis::Analyzer.new(
            document: ingestion.document,
            source_path: path,
            provider_name: "novapay"
          ).call
        end
      end

      def test_a_money_object_named_unlike_the_request_amount_is_not_the_echoed_amount
        money = { "properties" => { "value" => { "type" => "integer" }, "currency" => { "type" => "string" } } }
        quoted = hir_with_response_properties("pspReference" => { "type" => "string" }, "dccAmount" => money)
        paths = ResponsePathResolver.new(quoted).call(
          quoted.operations.find { |operation| operation.role == :create }, success_statuses: ["201"]
        )

        assert_nil paths[:amount], "dccAmount is a conversion quote, not the payout amount"
        assert_nil paths[:currency]

        echoed = hir_with_response_properties("pspReference" => { "type" => "string" }, "amount" => money)
        paths = ResponsePathResolver.new(echoed).call(
          echoed.operations.find { |operation| operation.role == :create }, success_statuses: ["201"]
        )

        assert_equal "amount.value", paths[:amount]
        assert_equal "amount.currency", paths[:currency]
      end

      def hir_with_response_properties(properties)
        operations = source_hir.operations.map do |operation|
          next operation unless %i[create status].include?(operation.role)

          response = response_with(properties)
          responses = operation.responses.to_h do |status, original|
            success = status.to_s.match?(/\A2\d\d\z/) || (operation.role == :create && status.to_s == "409")
            [status, success ? response : original]
          end
          operation.with(responses: responses)
        end
        source_hir.with(operations: operations)
      end

      def response_properties
        {
          "state" => { "type" => "string" },
          "id" => { "type" => "string" },
          "external_id" => { "type" => "string" },
          "amount" => { "type" => "integer" },
          "data" => {
            "properties" => {
              "status" => { "type" => "string" },
              "payout_id" => { "type" => "string" }
            }
          },
          "money" => {
            "properties" => {
              "value" => { "type" => "integer" },
              "currency" => { "type" => "string" }
            }
          }
        }
      end

      def response_with(properties)
        {
          "content" => {
            "application/json" => {
              "schema" => { "type" => "object", "properties" => properties }
            }
          }
        }
      end

      def object_schema(properties)
        { "type" => "object", "properties" => properties }
      end

      def hir_with_create_response_schema(schema, schemas: source_hir.schemas)
        response = {
          "content" => {
            "application/json" => { "schema" => schema }
          }
        }
        operations = source_hir.operations.map do |operation|
          operation.role == :create ? operation.with(responses: { "201" => response }) : operation
        end
        source_hir.with(operations: operations, schemas: schemas)
      end

      def response_contract_codes(hir, program)
        bag = Diagnostics::Bag.new
        Analysis::ResponseContractValidator.new(hir: hir, mir: program, diagnostics: bag).call
        bag.map(&:code)
      end

      def response_requests(program)
        %i[create_request fetch_status].flat_map do |procedure_name|
          program.procedure(procedure_name).instructions.select { |instruction| instruction.opcode == :http_request }
        end.to_h { |instruction| [instruction.arguments.fetch(:operation_id), instruction] }
      end

      def reverse_hash(value)
        return value unless value.is_a?(Hash)

        value.to_a.reverse.to_h { |key, child| [key, reverse_hash(child)] }
      end

      def response_path_arguments(program)
        response_requests(program).transform_values { |request| request.arguments.fetch(:response_paths) }
      end

      def compilation(hir, mir)
        Compilation.new(
          provider_name: hir.provider_name,
          source_path: __FILE__,
          spec_digest: "response-path-test",
          profile: profile,
          hir: hir,
          mir: mir,
          operations: hir.operations,
          mappings: hir.mappings,
          diagnostics: hir.diagnostics,
          provenance: hir.provenance,
          metadata: {}
        )
      end
    end
  end
end
