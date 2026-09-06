# frozen_string_literal: true

require "tmpdir"
require_relative "test_helper"

module PayCompiler
  module IR
    class VerifierTest < Minitest::Test
      include IRTestSupport

      USD = Domain::Types::Money.new(currency: "USD", scale: :major, representation: :decimal)
      PROVIDER_STATUS = Domain::Types::Status.new(vocabulary: "novapay", values: %w[pending completed])
      PLATFORM_STATUS = Domain::Types::Status.new(vocabulary: "space", values: %w[in_progress approved])
      EVENT = Domain::Types::Scalar.new(name: :event, representation: :string)
      PLATFORM_ID = Domain::Types::Identifier.new(domain: :platform)
      PROVIDER_ID = Domain::Types::Identifier.new(domain: :provider)

      def setup
        @verifier = Verifier.new
      end

      def verify(program)
        @verifier.call(program)
      end

      def codes(result)
        result.diagnostics.map(&:code)
      end

      def test_every_lowered_specification_verifies_before_and_after_optimization
        IRTestSupport::SPECIFICATIONS.each_key do |provider|
          original = lowered(provider)
          assert_predicate verify(original), :success?, provider.to_s

          optimized = optimize(original, profile: profile_for(provider))
          assert_predicate verify(optimized.program), :success?, provider.to_s
        end
      end

      # Analysis builds the transport plan over the operations it selected;
      # lowering is what decides which of them the program actually calls. A
      # status endpoint whose responses carry no state never becomes a request,
      # and the OAuth origin analysis recorded for it then describes a call the
      # program never makes - which the verifier reads as a plan that does not
      # match its own program.
      def test_transport_plan_drops_the_oauth_origin_of_a_role_lowering_refused
        spec = <<~YAML
          openapi: 3.0.3
          info: { title: Dropped, version: "1.0" }
          servers: [{ url: https://api.example }]
          security: [{ client: [] }]
          components:
            securitySchemes:
              client:
                type: oauth2
                flows:
                  clientCredentials:
                    tokenUrl: https://auth.example/oauth/token
                    scopes: {}
          paths:
            /payouts:
              post:
                operationId: createPayout
                summary: Create a payout
                requestBody:
                  content:
                    application/json:
                      schema:
                        type: object
                        required: [amount, recipient]
                        properties:
                          amount: { type: string, description: Amount in major units }
                          currency: { type: string, enum: [USD] }
                          recipient: { type: string }
                responses:
                  '201':
                    description: created
                    content:
                      application/json:
                        schema:
                          type: object
                          properties:
                            id: { type: string }
                            status: { type: string, enum: [pending, completed] }
            /payouts/{payoutId}:
              get:
                operationId: getPayout
                summary: Retrieve a payout
                parameters:
                  - { name: payoutId, in: path, required: true, schema: { type: string } }
                responses:
                  '200':
                    description: ok
                    content:
                      application/json:
                        schema:
                          type: object
                          properties:
                            id: { type: string }
        YAML

        Dir.mktmpdir("paycompiler-transport-scope") do |directory|
          path = File.join(directory, "dropped.yaml")
          File.binwrite(path, spec)
          ingestion = Ingestion::Loader.call(path)
          hir = Analysis::Analyzer.new(document: ingestion.document, source_path: path, provider_name: "dropped").call

          assert_equal %w[createPayout getPayout], hir.transport.fetch("oauth_origins").keys.sort,
            "analysis plans an origin for every operation it selected"

          program = Lowerer.new(hir, profile: TargetProfileFixture.for_currency("USD")).call

          assert_nil program.procedure(:fetch_status).instructions.find { |item| item.opcode == :http_request }
          assert_equal ["createPayout"], program.metadata.fetch(:transport).fetch("oauth_origins").keys
          assert_predicate verify(program), :success?
        end
      end

      def test_http_authorization_cannot_be_weakened_after_analysis
        source = lowered(:novapay)
        procedures = source.procedures.map do |procedure|
          instructions = procedure.instructions.map do |entry|
            next entry unless entry.opcode == :http_request && entry.arguments[:role] == :create

            entry.with(arguments: entry.arguments.merge(
              authorization: { "anonymous" => true, "schemes" => [] }
            ))
          end
          procedure.with(instructions: instructions)
        end
        tampered = source.with(procedures: procedures)

        result = verify(tampered)

        refute_predicate result, :success?
        assert_includes codes(result), "MIR-AUTH-001"
        assert(fatal_messages(result).any? { |message| message.include?("does not match the analyzed per-operation plan") })
      end

      def test_a_missing_contract_procedure_is_fatal
        result = verify(Program.new(provider_name: "testpay", procedures: [procedure(name: :create_request)]))

        assert_equal 3, result.diagnostics.length
        assert(result.diagnostics.all?(&:fatal?))
        assert_includes result.diagnostics.map(&:message), "MIR is missing required procedure check_conditions"
      end

      def test_a_value_must_be_defined_before_it_is_used
        result = verify(program(procedure(
          name: :create_request,
          instructions: [instruction(result: "%body", opcode: :object, arguments: { fields: { amount: "%missing" } })]
        )))

        assert_includes codes(result), "MIR-TYPE-001"
        assert(fatal_messages(result).any? { |message| message.include?("uses undefined value %missing") })
      end

      def test_a_dangling_reference_left_by_a_pass_is_fatal
        result = verify(program(procedure(
          name: :fetch_status,
          instructions: [],
          terminator: terminator(opcode: :switch, arguments: { value: "%response.status" }, targets: { "_" => "unknown" })
        )))

        assert_includes codes(result), "MIR-TERM-001"
        assert(fatal_messages(result).any? { |message| message.include?("terminator uses undefined value %response.status") })
      end

      def test_a_value_may_only_be_defined_once
        definition = instruction(result: "%a", opcode: :const, arguments: { value: "1" }, type: MONEY)
        result = verify(program(procedure(name: :create_request, instructions: [definition, definition])))

        assert(fatal_messages(result).any? { |message| message.include?("%a is defined more than once") })
      end

      def test_a_unit_conversion_may_not_change_the_currency
        result = verify(program(procedure(
          name: :create_request,
          instructions: [
            instruction(result: "%a", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
            instruction(result: "%b", opcode: :scale, arguments: { input: "%a", factor: 100 }, type: USD)
          ]
        )))

        assert_includes codes(result), "MIR-TYPE-002"
        assert(fatal_messages(result).any? { |message| message.include?("changes currency from RUB to USD") })
      end

      # The nominal currency is the target profile's usual one; the currency a
      # payment is actually made in arrives with the operation at run time, and
      # the generated check_conditions refuses one the provider does not accept.
      # A profile that names RUB against a USD-only provider is therefore a
      # finding to report, not a program the backend cannot execute.
      def test_a_provider_allowlist_without_the_nominal_currency_is_reported_not_rejected
        result = verify(money_object_program(money_object_arguments(
          allowed_currencies: ["USD"],
          currency_exponents: { "RUB" => 2, "USD" => 2 }
        )))

        assert_predicate result, :success?, result.diagnostics.map(&:message).join("\n")
        diagnostic = result.diagnostics.find { |item| item.code == "MONEY-CURRENCY-001" }
        refute_nil diagnostic, "the mismatch has to be reported, not swallowed"
        assert_equal :warning, diagnostic.severity
        assert_equal "create_request: provider accepts USD, which excludes the profile's RUB", diagnostic.message
        assert_equal "RUB", diagnostic.details.fetch(:nominal_currency)
        assert_equal ["USD"], diagnostic.details.fetch(:allowed_currencies)
      end

      # The allowlist itself still has to be a wire-valid set of codes: the
      # generated check_conditions compares against it verbatim.
      def test_a_malformed_provider_currency_allowlist_is_still_fatal
        result = verify(money_object_program(money_object_arguments(
          allowed_currencies: ["rub", "RUB"],
          currency_exponents: { "RUB" => 2 }
        )))

        refute_predicate result, :success?
        assert_includes codes(result), "MIR-TYPE-002"
        assert(fatal_messages(result).any? do |message|
          message.include?("allowlist must contain unique uppercase three-letter codes")
        end)
      end

      def test_money_may_not_be_reshaped_by_an_opcode_that_is_not_a_conversion
        result = verify(program(procedure(
          name: :create_request,
          instructions: [
            instruction(result: "%a", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
            instruction(result: "%b", opcode: :extract, arguments: { input: "%a", path: "value" }, type: MINOR_MONEY)
          ]
        )))

        assert_includes codes(result), "MIR-TYPE-002"
        assert(fatal_messages(result).any? { |message| message.include?("implicitly converts Money<RUB,major,decimal> to Money<RUB,minor,integer>") })
      end

      # A money_object the backend cannot execute is a compiler bug, not a
      # provider quirk: the instruction is the only place the field names and
      # the amount encoding are stated.
      def test_a_money_object_must_name_the_fields_it_writes
        result = verify(money_object_program({ input: "%a", amount_representation: :integer_scaled }))

        assert_includes codes(result), "MIR-TYPE-001"
        assert(fatal_messages(result).any? { |message| message.include?("states no value/currency field names") })
      end

      def test_a_money_object_must_state_a_known_amount_representation
        result = verify(money_object_program(money_object_arguments(amount_representation: :satoshi)))

        assert_includes codes(result), "MIR-TYPE-001"
        assert(fatal_messages(result).any? { |message| message.include?("unknown amount representation") })
      end

      def test_a_money_object_may_not_name_a_role_the_backend_cannot_write
        arguments = money_object_arguments(fields: { "value" => "value", "currency" => "currency", "memo" => "memo" })
        result = verify(money_object_program(arguments))

        assert_includes codes(result), "MIR-TYPE-001"
        assert(fatal_messages(result).any? { |message| message.include?("unknown object roles: memo") })
      end

      def test_a_decimal_string_of_unstated_width_is_fatal
        arguments = money_object_arguments(amount_representation: :decimal_string).except(
          :decimal_places, :currency_exponents
        )
        result = verify(money_object_program(arguments))

        assert_includes codes(result), "MIR-MONEY-001"
        refute_predicate result, :success?
      end

      def test_a_scaled_money_object_without_any_exponent_is_reported
        arguments = money_object_arguments.except(:exponent, :default_exponent)
        result = verify(money_object_program(arguments))

        assert_includes codes(result), "MIR-MONEY-001"
        assert(result.diagnostics.any? { |item| item.message.include?("neither an exponent source nor a declared exponent") })
      end

      def test_format_decimal_without_a_width_is_fatal
        result = verify(program(procedure(
          name: :create_request,
          instructions: [
            instruction(result: "%a", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
            instruction(result: "%b", opcode: :format_decimal, arguments: { input: "%a" }, type: MONEY)
          ]
        )))

        assert_includes codes(result), "MIR-MONEY-001"
        refute_predicate result, :success?
      end

      def test_every_money_encoding_requires_an_exact_currency_exponent_contract
        source = lowered(:novapay)
        procedures = source.procedures.map do |procedure|
          instructions = procedure.instructions.map do |entry|
            next entry unless Verifier::MONEY_CONVERSIONS.include?(entry.opcode)

            entry.with(arguments: entry.arguments.except(:currency_exponents))
          end
          procedure.with(instructions: instructions)
        end

        result = verify(source.with(procedures: procedures))

        refute_predicate result, :success?
        assert(fatal_messages(result).any? { |message| message.include?("no canonical exponent") })
      end

      def test_currency_exponents_cannot_diverge_from_the_reviewed_registry
        source = lowered(:novapay)
        procedures = source.procedures.map do |procedure|
          instructions = procedure.instructions.map do |entry|
            next entry unless Verifier::MONEY_CONVERSIONS.include?(entry.opcode)

            table = entry.arguments.fetch(:currency_exponents).merge("RUB" => 3)
            entry.with(arguments: entry.arguments.merge(currency_exponents: table))
          end
          procedure.with(instructions: instructions)
        end

        result = verify(source.with(procedures: procedures))

        refute_predicate result, :success?
        assert(fatal_messages(result).any? { |message| message.include?("reviewed currency registry") })
      end

      def test_http_endpoint_and_success_semantics_cannot_diverge_from_hir_metadata
        source = lowered(:novapay)
        variants = [
          { method: "DELETE", path: "/admin/wipe" },
          { success_statuses: ["422"] }
        ]

        variants.each do |override|
          procedures = source.procedures.map do |procedure|
            instructions = procedure.instructions.map do |entry|
              next entry unless entry.opcode == :http_request && entry.arguments[:role] == :create

              entry.with(arguments: entry.arguments.merge(override))
            end
            procedure.with(instructions: instructions)
          end
          result = verify(source.with(procedures: procedures))

          refute_predicate result, :success?, override.inspect
          assert_includes codes(result), "MIR-HTTP-001", override.inspect
        end
      end

      def test_executable_money_factor_cannot_diverge_from_analyzed_mapping
        source = lowered(:novapay)
        procedures = source.procedures.map do |procedure|
          instructions = procedure.instructions.map do |entry|
            next entry unless entry.opcode == :scale

            entry.with(arguments: entry.arguments.merge(factor: 1))
          end
          procedure.with(instructions: instructions)
        end

        result = verify(source.with(procedures: procedures))

        refute_predicate result, :success?
        assert_includes codes(result), "MIR-MONEY-002"
      end

      def test_executable_status_tables_cannot_diverge_from_analyzed_mapping
        source = lowered(:novapay)
        procedures = source.procedures.map do |procedure|
          instructions = procedure.instructions.map do |entry|
            next entry unless entry.opcode == :map_status

            entry.with(arguments: entry.arguments.merge(table: entry.arguments.fetch(:table).merge("failed" => "approved")))
          end
          procedure.with(instructions: instructions)
        end

        result = verify(source.with(procedures: procedures))

        refute_predicate result, :success?
        assert_includes codes(result), "MIR-STATUS-001"
      end

      def test_a_status_vocabulary_may_only_change_through_map_status
        result = verify(program(procedure(
          name: :process_callback,
          instructions: [
            instruction(result: "%p", opcode: :extract, arguments: { input: "payload", path: "status" }, type: PROVIDER_STATUS),
            instruction(result: "%s", opcode: :extract, arguments: { input: "%p", path: "value" }, type: PLATFORM_STATUS)
          ]
        )))

        assert(fatal_messages(result).any? { |message| message.include?("implicitly converts Status<novapay> to Status<space>") })
      end

      def test_event_status_derivation_is_bounded_by_an_explicit_table
        valid = verify(event_status_program("payout.completed" => "completed"))
        assert_predicate valid, :success?, valid.diagnostics.join("\n")

        invalid = verify(event_status_program("payout.completed" => "not_in_the_provider_vocabulary"))
        assert_includes codes(invalid), "MIR-TYPE-001"
        assert(fatal_messages(invalid).any? { |message| message.include?("non-empty event table bounded") })
      end

      def test_callback_audit_rejects_raw_body_and_requires_mir_derived_byte_size
        source = lowered(:novapay)
        tampered = replace_callback_instruction(source, :atomic_transition) do |arguments|
          audit = arguments.fetch(:audit).merge(raw_body: "payload.raw_body").reject { |key, _value| key == :body_bytes }
          arguments.merge(audit: audit)
        end

        result = verify(tampered)

        refute_predicate result, :success?
        assert(fatal_messages(result).any? { |message| message.include?("body_bytes/body_sha256") })
      end

      def test_callback_event_status_agreement_requires_a_closed_matching_table
        source = lowered(:novapay)
        tampered = replace_callback_instruction(source, :assert_event_status_agreement) do |arguments|
          arguments.merge(table: arguments.fetch(:table).reject { |event, _status| event == "payout.completed" })
        end

        result = verify(tampered)

        refute_predicate result, :success?
        assert(fatal_messages(result).any? { |message| message.include?("closed event-to-status table") })
      end

      def test_callback_signature_rejects_auto_encoding_even_when_audit_is_tampered_to_match
        source = lowered(:novapay)
        tampered = replace_callback_instruction(source, :verify_signature) do |arguments|
          arguments.merge(encoding: "auto")
        end
        tampered = replace_callback_instruction(tampered, :atomic_transition) do |arguments|
          signature = arguments.dig(:audit, :signature).merge(encoding: "auto")
          arguments.merge(audit: arguments.fetch(:audit).merge(signature: signature))
        end

        result = verify(tampered)

        refute_predicate result, :success?
        assert(fatal_messages(result).any? { |message| message.include?("executable verify_signature contract") })
      end

      # The audit the platform stores names the credentials the procedure
      # compares. Renaming one in either place without the other would leave a
      # receipt claiming an authentication that never ran.
      def test_callback_inbound_auth_must_agree_with_the_transition_audit
        source = lowered(:tollgate)
        tampered = replace_callback_instruction(source, :verify_inbound_auth) do |arguments|
          arguments.merge(scheme: "bearer")
        end

        result = verify(tampered)

        refute_predicate result, :success?
        assert(fatal_messages(result).any? { |message| message.include?("verify_inbound_auth contracts") })
      end

      def test_callback_inbound_auth_must_read_the_header_it_names
        source = lowered(:tollgate)
        tampered = replace_callback_instruction(source, :verify_inbound_auth) do |arguments|
          arguments.merge(header: "payload.headers[\"X-Somewhere-Else\"]")
        end

        result = verify(tampered)

        refute_predicate result, :success?
        assert(fatal_messages(result).any? { |message| message.include?("verify_inbound_auth contracts") })
      end

      def test_callback_transition_hook_must_match_the_target_profile
        source = lowered(:novapay)
        tampered = replace_callback_instruction(source, :atomic_transition) do |arguments|
          arguments.merge(method: "unsafe_transition")
        end

        result = verify(tampered)

        refute_predicate result, :success?
        assert_includes codes(result), "MIR-CALLBACK-001"
      end

      def test_nil_status_path_requires_an_explicit_create_http_success_default
        valid = verify(response_path_program(role: :create, status_path: nil, status_default: "in_progress"))
        assert_predicate valid, :success?, valid.diagnostics.join("\n")

        missing_default = verify(response_path_program(role: :create, status_path: nil, status_default: nil))
        assert(fatal_messages(missing_default).any? { |message| message.include?("response-path contract") })

        status_poll = verify(response_path_program(role: :status, status_path: nil, status_default: "in_progress"))
        assert(fatal_messages(status_poll).any? { |message| message.include?("response-path contract") })

        mixed = verify(response_path_program(role: :create, status_path: "status", status_default: "in_progress"))
        assert(fatal_messages(mixed).any? { |message| message.include?("response-path contract") })
      end

      def test_an_absent_identifier_path_has_an_absent_type
        result = verify(response_path_program(
          role: :create,
          status_path: "status",
          status_default: nil,
          provider_id_path: nil,
          provider_id_type: nil
        ))

        assert_predicate result, :success?, result.diagnostics.join("\n")
      end

      def test_response_identifier_type_must_be_string_or_integer
        result = verify(response_path_program(
          role: :create,
          status_path: "status",
          status_default: nil,
          provider_id_type: "boolean"
        ))

        assert_includes codes(result), "MIR-RESPONSE-ID-TYPE-001"
        assert(fatal_messages(result).any? { |message| message.include?('unsupported JSON type "boolean"') })
      end

      def test_an_identifier_domain_may_never_be_reinterpreted
        result = verify(program(procedure(
          name: :create_request,
          instructions: [
            instruction(result: "%p", opcode: :load, arguments: { path: "operation.id" }, type: PLATFORM_ID),
            instruction(result: "%q", opcode: :object, arguments: { fields: { id: "%p" } }, type: PROVIDER_ID)
          ]
        )))

        assert(fatal_messages(result).any? { |message| message.include?("implicitly converts Id<platform> to Id<provider>") })
      end

      def test_comparison_operands_must_share_a_type
        result = verify(program(procedure(
          name: :check_conditions,
          instructions: [
            instruction(result: "%a", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
            instruction(result: "%b", opcode: :const, arguments: { value: "1" }, type: MINOR_MONEY),
            instruction(result: "%ok", opcode: :compare_gte, arguments: { left: "%a", right: "%b" }, type: BOOLEAN)
          ]
        )))

        assert(fatal_messages(result).any? { |message| message.include?("comparison operands have different types") })
      end

      def test_a_guard_predicate_must_be_boolean
        result = verify(program(procedure(
          name: :check_conditions,
          instructions: [
            instruction(result: "%a", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
            instruction(opcode: :guard, arguments: { predicate: "%a", failure: "amount_too_low" }, type: RESULT, effects: [:control])
          ]
        )))

        assert(fatal_messages(result).any? { |message| message.include?("is Money<RUB,major,decimal>, not Boolean") })
      end

      def money_object_arguments(**overrides)
        {
          input: "%a",
          fields: { "value" => "value", "currency" => "currency", "exponent" => "exponent" },
          amount_representation: :integer_scaled,
          decimal_places: 2,
          exponent: "operation.currency_exponent",
          default_exponent: 2,
          currency: "operation.currency",
          currency_exponents: { "RUB" => 2 },
          exact: true
        }.merge(overrides)
      end

      def money_object_program(arguments)
        program(procedure(
          name: :create_request,
          instructions: [
            instruction(result: "%a", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
            instruction(result: "%b", opcode: :money_object, arguments: arguments, type: MONEY)
          ]
        ))
      end

      def event_status_program(table)
        program(procedure(
          name: :process_callback,
          instructions: [
            instruction(
              result: "%event", opcode: :extract,
              arguments: { input: "payload", path: "event" }, type: EVENT
            ),
            instruction(
              result: "%status", opcode: :derive_status,
              arguments: { input: "%event", table: table }, type: PROVIDER_STATUS
            )
          ]
        ))
      end

      def replace_callback_instruction(program, opcode)
        procedures = program.procedures.map do |procedure|
          next procedure unless procedure.name == :process_callback

          instructions = procedure.instructions.map do |entry|
            next entry unless entry.opcode == opcode

            Instruction.new(**entry.to_h.merge(arguments: yield(entry.arguments)))
          end
          Procedure.new(**procedure.to_h.merge(instructions: instructions))
        end
        Program.new(**program.to_h.merge(procedures: procedures))
      end

      def response_path_program(
        role:,
        status_path:,
        status_default:,
        provider_id_path: "id",
        provider_id_type: "string"
      )
        request = instruction(
          result: "%response", opcode: :http_request,
          arguments: {
            operation_id: "operation", role: role, method: role == :status ? "GET" : "POST", path: "/payments",
            response_statuses: ["200"], success_statuses: ["200"], response_actions: { "200" => "success" },
            response_paths: {
              status: status_path, provider_id: provider_id_path, platform_id: nil, amount: nil, currency: nil
            },
            response_identifier_types: { provider_id: provider_id_type, platform_id: nil },
            response_status_default: status_default,
            retry_policy: "never", unknown_outcome: { action: "reconcile", status_operation_id: "get_payment" }
          },
          type: RESPONSE, effects: %i[io raises]
        )
        procedure_name = role == :status ? :fetch_status : :create_request
        program(procedure(
          name: procedure_name,
          instructions: [request],
          terminator: terminator(
            opcode: :switch, arguments: { value: "%response.status" },
            targets: { "200" => "success", "_" => "unknown" }
          )
        ))
      end

      def test_a_procedure_must_end_in_a_known_terminator
        result = verify(program(procedure(name: :fetch_status, terminator: terminator(opcode: :fallthrough, arguments: {}))))

        assert_includes codes(result), "MIR-TERM-001"
        assert(fatal_messages(result).any? { |message| message.include?("does not end in a known terminator") })
      end

      def test_every_declared_http_status_needs_an_arm
        result = verify(program(procedure(
          name: :fetch_status,
          instructions: [instruction(
            result: "%response", opcode: :http_request,
            arguments: { method: "GET", path: "/x", response_statuses: %w[200 404] },
            type: RESPONSE, effects: %i[io raises]
          )],
          terminator: terminator(opcode: :switch, arguments: { value: "%response.status" }, targets: { "200" => "success", "_" => "unknown" })
        )))

        assert_includes codes(result), "MIR-COVERAGE-001"
        assert(fatal_messages(result).any? { |message| message.include?("response statuses are not handled: 404") })
      end

      def test_a_switch_must_keep_its_fallback_arm
        result = verify(program(procedure(
          name: :process_callback,
          instructions: [instruction(result: "%s", opcode: :extract, arguments: { input: "payload", path: "status" }, type: PLATFORM_STATUS)],
          terminator: terminator(opcode: :switch, arguments: { value: "%s" }, targets: { "approved" => "approve" })
        )))

        assert_includes codes(result), "MIR-COVERAGE-002"
      end

      def test_ordered_http_requests_require_explicit_intermediate_handling_and_gating
        create = instruction(
          result: "%created", opcode: :http_request,
          arguments: {
            method: "POST", path: "/transfers", response_statuses: %w[200 400],
            success_statuses: ["200"], response_actions: { "200" => "success", "400" => "reject" },
            retry_policy: "never", unknown_outcome: { action: "reconcile", status_operation_id: "get_transfer" }
          },
          type: RESPONSE, effects: %i[io raises]
        )
        confirm = instruction(
          result: "%confirmed", opcode: :http_request,
          arguments: {
            method: "POST", path: "/transfers/{id}/confirm", response_statuses: %w[200 409],
            prerequisite_response: "%created", prerequisite_success_statuses: ["200"],
            retry_policy: "never", unknown_outcome: { action: "reconcile", status_operation_id: "get_transfer" }
          },
          type: RESPONSE, effects: %i[io raises]
        )
        result = verify(program(procedure(
          name: :create_request,
          instructions: [create, confirm],
          terminator: terminator(
            opcode: :switch, arguments: { value: "%confirmed.status" },
            targets: { "200" => "success", "409" => "conflict", "_" => "unknown" }
          )
        )))

        assert_predicate result, :success?

        ungated = confirm.with(arguments: confirm.arguments.reject { |key, _value| key == :prerequisite_response })
        invalid = verify(program(procedure(
          name: :create_request,
          instructions: [create, ungated],
          terminator: terminator(
            opcode: :switch, arguments: { value: "%confirmed.status" },
            targets: { "200" => "success", "409" => "conflict", "_" => "unknown" }
          )
        )))
        assert_includes codes(invalid), "MIR-COVERAGE-001"
        assert(fatal_messages(invalid).any? { |message| message.include?("is not gated") })
      end

      def test_an_http_response_must_be_dispatched_by_a_switch
        result = verify(program(procedure(
          name: :fetch_status,
          instructions: [instruction(
            result: "%response", opcode: :http_request,
            arguments: { method: "GET", path: "/x", response_statuses: ["200"] },
            type: RESPONSE, effects: %i[io raises]
          )],
          terminator: terminator(arguments: { value: "success" })
        )))

        assert_includes codes(result), "MIR-COVERAGE-001"
        assert(fatal_messages(result).any? { |message| message.include?("must be dispatched by a switch terminator") })
      end
    end
  end
end
