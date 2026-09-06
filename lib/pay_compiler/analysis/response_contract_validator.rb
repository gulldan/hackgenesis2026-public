# frozen_string_literal: true

require_relative "indifferent"

module PayCompiler
  module Analysis
    # Validates runtime response invariants at the release boundary. Keeping
    # these checks outside the structural MIR verifier lets callers inspect a
    # lowered third-party contract while preventing an unusable service from
    # being emitted.
    class ResponseContractValidator
      CREATE_PROVIDER_ID_CODE = "CREATE-PROVIDER-ID-MISSING-001"
      CREATE_PLATFORM_ID_CODE = "CREATE-PLATFORM-ID-MISSING-001"
      UNBOUND_ROLE_CODE = "CONTRACT-ROLE-UNBOUND-001"
      # The procedure that would have carried each contract role, so the reason
      # lowering recorded on its `unsupported` instruction can be quoted back.
      ROLE_PROCEDURES = { create: :create_request, status: :fetch_status }.freeze

      def initialize(hir:, mir:, diagnostics:)
        @hir = hir
        @mir = mir
        @diagnostics = diagnostics
      end

      def call
        create_requests.each do |request|
          validate_create_provider_id(request)
          validate_replay_platform_id(request)
        end
        validate_bound_roles
        diagnostics
      end

      private

      attr_reader :hir, :mir, :diagnostics

      # Analysis proposes a contract role from specification evidence; lowering
      # decides whether the program can honour it, and drops the role it cannot.
      # A dropped role is a hole in the integration an operator has to know
      # about: the endpoint the provider documents is not one the generated
      # service ever calls.
      def validate_bound_roles
        return if mir.nil?

        bound = bound_operation_ids
        hir.operations.each do |operation|
          next unless operation.outbound? && IR::Lowerer::CONTRACT_ROLES.include?(operation.role)
          next if bound.include?(operation.id.to_s)

          report_unbound_role(operation)
        end
      end

      def report_unbound_role(operation)
        role = operation.role
        sequenced = sequenced_operation_ids.include?(operation.id.to_s)
        reason = unbound_reason(operation, sequenced)
        diagnostics.add(
          UNBOUND_ROLE_CODE,
          role == :follow_up && !sequenced ? :warning : :error,
          "#{operation.id} carries role=#{role} but the compiled program issues no request for it: #{reason}",
          pointer: operation.source&.pointer,
          details: {
            operation_id: operation.id.to_s,
            role: role.to_s,
            method: operation.method.to_s,
            path: operation.path.to_s,
            sequenced_by_specification: sequenced,
            reason: reason
          }
        )
      end

      def unbound_reason(operation, sequenced)
        return lowering_reason(operation.role) unless operation.role == :follow_up
        return "its success responses declare no state field, so the sequenced call has no response contract" if sequenced

        "the specification does not state that creation must be followed by this call"
      end

      # Lowering left the reason on the `unsupported` instruction it emitted in
      # place of the procedure; quoting it beats restating a guess here.
      def lowering_reason(role)
        procedure = mir.procedure(ROLE_PROCEDURES.fetch(role, role))
        unsupported = Array(procedure&.instructions).find { |instruction| instruction.opcode == :unsupported }
        Indifferent.read(unsupported&.arguments, :reason) || "lowering built no HTTP contract for it"
      end

      def bound_operation_ids
        mir.procedures.flat_map(&:instructions)
          .select { |instruction| instruction.opcode == :http_request }
          .map { |instruction| Indifferent.read(instruction.arguments, :operation_id).to_s }
      end

      def sequenced_operation_ids
        @sequenced_operation_ids ||= begin
          flow = Indifferent.read(hir.mappings, :flow)
          Array(flow.is_a?(Hash) ? Indifferent.read(flow, :steps) : nil).filter_map do |step|
            identifier = Indifferent.read(step, :operation_id).to_s
            identifier unless identifier.empty?
          end
        end
      end

      def create_requests
        procedure = mir&.procedure(:create_request)
        return [] unless procedure

        procedure.instructions.select do |instruction|
          instruction.opcode == :http_request && Indifferent.read(instruction.arguments, :role).to_s == "create"
        end
      end

      def validate_create_provider_id(request)
        paths = Indifferent.read(request.arguments, :response_paths)
        return unless paths.is_a?(Hash)
        return unless Indifferent.read(paths, :provider_id).to_s.empty?

        operation_id = Indifferent.read(request.arguments, :operation_id).to_s
        operation = hir.operations.find { |candidate| candidate.id.to_s == operation_id }
        diagnostics.add(
          CREATE_PROVIDER_ID_CODE,
          :error,
          "create_request: create success responses do not expose a common provider operation id",
          pointer: response_pointer(operation),
          details: {
            procedure: "create_request",
            operation_id: operation_id,
            role: "create",
            success_statuses: Array(Indifferent.read(request.arguments, :success_statuses)).map(&:to_s).sort
          }
        )
      end

      def validate_replay_platform_id(request)
        arguments = request.arguments
        actions = Indifferent.read(arguments, :response_actions)
        return unless actions.is_a?(Hash) && Indifferent.read(actions, "409").to_s == "idempotent_success"

        success_statuses = Array(Indifferent.read(arguments, :success_statuses)).map(&:to_s)
        return unless success_statuses.include?("409")

        paths = Indifferent.read(arguments, :response_paths)
        return unless paths.is_a?(Hash) && Indifferent.read(paths, :platform_id).to_s.empty?

        operation_id = Indifferent.read(arguments, :operation_id).to_s
        operation = hir.operations.find { |candidate| candidate.id.to_s == operation_id }
        pointer = response_status_pointer(operation, "409")
        diagnostics.add(
          CREATE_PLATFORM_ID_CODE,
          :fatal,
          "create_request: idempotent replay response 409 cannot be correlated to the platform operation",
          pointer: pointer,
          details: {
            procedure: "create_request",
            operation_id: operation_id,
            role: "create",
            response_status: "409",
            response_action: "idempotent_success",
            success_statuses: success_statuses.sort
          }
        )
      end

      def response_pointer(operation)
        pointer = operation&.source&.pointer.to_s
        pointer.empty? ? nil : "#{pointer}/responses"
      end

      def response_status_pointer(operation, status)
        pointer = response_pointer(operation)
        pointer && "#{pointer}/#{status}"
      end
    end
  end
end
