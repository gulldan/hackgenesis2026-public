# frozen_string_literal: true

require_relative "../money/currency_registry"
require_relative "../money/platform_type"
require_relative "../domain/semantic_field_classifier"
require_relative "response_path_resolver"

module PayCompiler
  module IR
    class Lowerer
      # Roles whose bearer the emitted service has to call. Everything
      # downstream reads the program's operation table as the list of contracts
      # the program implements, so a role listed here has to have a lowered HTTP
      # request behind it.
      CONTRACT_ROLES = %i[create status follow_up].freeze
      UNBOUND_ROLE_RULE = "ROLE-UNBOUND-001"
      UNBOUND_ROLE = :unknown

      MONEY_CURRENCY_SOURCE = "operation.currency"
      IDEMPOTENCY_PARAMETER = /idempoten/i
      DEFAULT_MONEY_OBJECT_FIELDS = { "value" => "value", "currency" => "currency", "exponent" => "exponent" }.freeze

      def initialize(hir, profile: nil, currency_registry: Money::CurrencyRegistry.new)
        @hir = hir
        @profile = profile
        support = LoweringSupport.new(hir, profile: profile, currency_registry: currency_registry)
        @procedure_builder = ProcedureBuilder.new(hir, support: support)
      end

      def call
        procedures = procedure_builder.call
        bound = bound_operation_ids(procedures)
        Program.new(
          provider_name: hir.provider_name,
          procedures: procedures,
          metadata: {
            source_title: hir.title,
            source_version: hir.version,
            servers: hir.servers,
            transport: scoped_transport(bound),
            operations: program_operations(bound),
            schemas: hir.schemas,
            mappings: hir.mappings,
            target_contract: profile&.contract
          }
        )
      end

      private

      attr_reader :hir, :profile, :procedure_builder

      # The analyzer proposes a role from specification evidence; lowering is
      # what decides whether the program can honour it. An operation the
      # analyzer called `follow_up` that no flow sequences, or a status endpoint
      # whose responses carry no state, never becomes a request here - and a
      # role the program does not implement must not survive into the table the
      # emitter reads, or the emitter goes looking for a contract that the MIR
      # was never able to build.
      def program_operations(bound)
        hir.operations.map do |operation|
          next operation unless operation.outbound? && CONTRACT_ROLES.include?(operation.role)
          next operation if bound.include?(operation.id.to_s)

          unbind_role(operation)
        end.freeze
      end

      # The transport plan analysis produced covers every operation analysis
      # selected; the program is what the backend will actually send. A token
      # origin recorded for an operation the program issues no request for is an
      # origin nobody can reach, and the verifier reads the plan as a statement
      # about *this* program - so a role the lowering dropped has to leave the
      # plan with it.
      def scoped_transport(bound)
        plan = hir.transport
        origins = plan["oauth_origins"] if plan.is_a?(Hash)
        return plan unless origins.is_a?(Hash)

        plan.merge("oauth_origins" => origins.select { |id, _origin| bound.key?(id.to_s) }.freeze).freeze
      end

      def bound_operation_ids(procedures)
        procedures.flat_map(&:instructions)
          .select { |instruction| instruction.opcode == :http_request }
          .map { |instruction| instruction.arguments[:operation_id].to_s }
          .to_h { |id| [id, true] }
      end

      def unbind_role(operation)
        provenance = Domain::Provenance.new(
          rule: UNBOUND_ROLE_RULE,
          decision: :unresolved,
          source: operation.source,
          evidence: { proposed_role: operation.role, reason: :no_lowered_http_contract },
          note: "the lowered program contains no HTTP request for this operation"
        )
        operation.with(role: UNBOUND_ROLE, provenance: operation.provenance + [provenance])
      end
    end
  end
end

require_relative "lowerer/lowering_support"
require_relative "lowerer/procedure_builder"
