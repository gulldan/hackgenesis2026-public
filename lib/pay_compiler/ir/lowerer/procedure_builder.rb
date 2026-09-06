# frozen_string_literal: true

require "forwardable"

module PayCompiler
  module IR
    class Lowerer
      class ProcedureBuilder
        extend Forwardable

        # Every question the builder asks about the lowered contract is answered
        # by LoweringSupport; the two classes exist only for each other.
        SUPPORT_METHODS = %i[
          money status_map platform_money_type money_conversion_arguments provider_money_type
          instruction response_paths response_identifier_types money_conversion request_uses_money?
          build_request_fields status_request_fields path_parameters query_parameters request_headers
          operation_auth_plan success_statuses response_actions unknown_outcome_contract follow_up_steps
          callback_event_statuses callback_transition_contract
        ].freeze

        def initialize(hir, support:)
          @hir = hir
          @support = support
        end

        def call
          [lower_check_conditions, lower_create_request, lower_callback, lower_fetch_status]
        end

        private

        attr_reader :hir, :support

        def_delegators :support, *SUPPORT_METHODS
        private(*SUPPORT_METHODS)

        def lower_check_conditions
          instructions = []
          unless request_uses_money?
            return Procedure.new(
              name: :check_conditions,
              parameters: { operation: "Operation", request_method: "RequestMethod" },
              return_type: Domain::Types::RESULT,
              instructions: instructions,
              terminator: Terminator.new(opcode: :return, arguments: { value: "success" })
            )
          end

          source_type = platform_money_type
          instructions << instruction("%amount", :load, { path: "operation.amount" }, source_type, provenance: money[:provenance])

          if money[:provider_minimum] && money[:factor]
            provider_ref = "%amount"
            if money[:factor].to_i != 1
              provider_ref = "%provider_amount"
              instructions << instruction(
                provider_ref, :scale,
                money_conversion_arguments(input: "%amount", factor: money[:factor]),
                provider_money_type,
                provenance: money[:provenance]
              )
            end
            minimum_value = money[:factor].to_i == 1 ? (money[:platform_minimum] || money[:provider_minimum]) : money[:provider_minimum]
            minimum_type = money[:factor].to_i == 1 ? source_type : provider_money_type
            instructions << instruction(
              "%minimum", :const,
              { value: minimum_value },
              minimum_type,
              provenance: money[:provenance]
            )
            instructions << instruction(
              "%amount_ok", :compare_gte,
              { left: provider_ref, right: "%minimum" },
              Domain::Types::BOOLEAN,
              provenance: money[:provenance]
            )
            instructions << instruction(
              nil, :guard,
              { predicate: "%amount_ok", failure: "amount_too_low" },
              Domain::Types::RESULT,
              effects: [:control],
              provenance: money[:provenance]
            )
          end

          Procedure.new(
            name: :check_conditions,
            parameters: { operation: "Operation", request_method: "RequestMethod" },
            return_type: Domain::Types::RESULT,
            instructions: instructions,
            terminator: Terminator.new(opcode: :return, arguments: { value: "success" })
          )
        end

        def lower_create_request
          operation = hir.operations.find { |candidate| candidate.role == :create }
          return unsupported_procedure(:create_request, "No create operation was identified") unless operation

          instructions = []
          current_response_paths = response_paths(operation)
          current_response_identifier_types = response_identifier_types(operation, current_response_paths)
          if request_uses_money?
            instructions << instruction(
              "%amount", :load, { path: "operation.amount" }, platform_money_type, provenance: money[:provenance]
            )
            conversion = money_conversion
            amount_ref = conversion ? conversion.result : "%amount"
            instructions << conversion if conversion
          end

          instructions << instruction("%platform_id", :load, { path: "operation.id" }, Domain::Types::Identifier.new(domain: :platform))
          instructions << instruction(
            "%idempotency_key", :uuid5,
            { namespace: idempotency_namespace(operation), operation_id: operation.id, name: "%platform_id" },
            Domain::Types::Scalar.new(name: :uuid, representation: :string)
          )

          fields = build_request_fields(amount_ref)
          instructions << instruction(
            "%payload", :object,
            { fields: fields },
            Domain::Types::Object.new(name: "ProviderRequest", fields: fields)
          )

          instructions << instruction(
            "%response", :http_request,
            {
              operation_id: operation.id,
              role: operation.role,
              method: operation.method,
              path: operation.path,
              path_parameters: path_parameters(operation),
              query_parameters: query_parameters(operation),
              body: "%payload",
              headers: request_headers(operation, idempotency_key: "%idempotency_key"),
              authorization: operation_auth_plan(operation),
              response_statuses: operation.responses.keys.map(&:to_s),
              success_statuses: success_statuses(operation),
              response_actions: response_actions(operation),
              response_paths: current_response_paths,
              response_identifier_types: current_response_identifier_types,
              response_status_default: current_response_paths[:status].nil? ? "in_progress" : nil,
              retry_policy: "never",
              unknown_outcome: unknown_outcome_contract
            },
            Domain::Types::RESPONSE,
            effects: %i[io raises],
            provenance: operation.provenance.first
          )

          response_ref = "%response"
          response_operation = operation
          response_refs = { operation.id => response_ref }
          follow_up_steps.each_with_index do |step, index|
            follow_up = hir.operations.find { |candidate| candidate.id == step.fetch(:operation_id) }
            next unless follow_up

            # A sequenced call still has to yield a state the caller can act on;
            # without one the request cannot carry a complete response contract,
            # so the step stays out of the program rather than entering it half
            # lowered. ResponseContractValidator reports the gap.
            follow_up_response_paths = response_paths(follow_up)
            next if follow_up_response_paths[:status].to_s.empty?

            bindings = step.fetch(:path_bindings)
            lowered_bindings = bindings.to_h do |parameter, binding|
              identifier_ref = "%follow_up_#{index + 1}_#{parameter}"
              source_response = response_refs.fetch(binding.fetch(:response))
              instructions << instruction(
                identifier_ref, :extract,
                { input: source_response, path: binding.fetch(:path) },
                Domain::Types::Identifier.new(domain: :provider),
                provenance: operation.provenance.first
              )
              [parameter, identifier_ref]
            end
            next_response = "%follow_up_#{index + 1}_response"
            follow_up_idempotency_key = "%follow_up_#{index + 1}_idempotency_key"
            instructions << instruction(
              follow_up_idempotency_key, :uuid5,
              { namespace: idempotency_namespace(follow_up), operation_id: follow_up.id, name: "%platform_id" },
              Domain::Types::Scalar.new(name: :uuid, representation: :string)
            )
            follow_up_response_identifier_types = response_identifier_types(follow_up, follow_up_response_paths)
            instructions << instruction(
              next_response, :http_request,
              {
                operation_id: follow_up.id,
                role: follow_up.role,
                method: follow_up.method,
                path: follow_up.path,
                path_parameters: lowered_bindings,
                query_parameters: query_parameters(follow_up),
                headers: request_headers(follow_up, idempotency_key: follow_up_idempotency_key),
                authorization: operation_auth_plan(follow_up),
                response_statuses: follow_up.responses.keys.map(&:to_s),
                success_statuses: success_statuses(follow_up),
                response_actions: response_actions(follow_up),
                response_paths: follow_up_response_paths,
                response_identifier_types: follow_up_response_identifier_types,
                prerequisite_response: response_ref,
                prerequisite_success_statuses: success_statuses(response_operation),
                retry_policy: "never",
                unknown_outcome: unknown_outcome_contract(provider_id: lowered_bindings.values.first)
              },
              Domain::Types::RESPONSE,
              effects: %i[io raises],
              provenance: follow_up.provenance.first
            )
            response_ref = next_response
            response_operation = follow_up
            current_response_paths = follow_up_response_paths
            response_refs[follow_up.id] = next_response
          end
          if current_response_paths[:status].nil? && response_operation.role == :create
            instructions << instruction(
              "%platform_status", :const,
              { value: "in_progress", derived_from: "http_success" },
              Domain::Types::Status.new(vocabulary: "space", values: %w[in_progress approved rejected])
            )
          else
            instructions << instruction(
              "%provider_status", :extract,
              { input: response_ref, path: current_response_paths.fetch(:status) },
              Domain::Types::Status.new(vocabulary: hir.provider_name, values: status_map.keys)
            )
            instructions << instruction(
              "%platform_status", :map_status,
              { input: "%provider_status", table: status_map },
              Domain::Types::Status.new(vocabulary: "space", values: %w[in_progress approved rejected])
            )
          end

          Procedure.new(
            name: :create_request,
            parameters: { operation: "Operation", request_method: "RequestMethod" },
            return_type: Domain::Types::RESULT,
            instructions: instructions,
            terminator: response_switch(response_operation, response_ref: response_ref)
          )
        end

        def lower_callback
          operation = hir.operations.find(&:inbound?)
          return unsupported_procedure(:process_callback, "Provider specification has no inbound webhook") unless operation

          webhook = hir.mappings.fetch(:webhook)
          inbound_auth = Array(webhook[:inbound_auth])
          instructions = []
          # Transport credentials are checked before the signature: they cost
          # one constant-time comparison and settle whether the sender holds the
          # shared secret at all, without touching the body.
          inbound_auth.each do |credential|
            instructions << instruction(
              nil, :verify_inbound_auth,
              {
                scheme: credential["scheme"],
                header_name: credential["header"],
                header: "payload.headers[#{credential['header'].inspect}]"
              },
              Domain::Types::BOOLEAN,
              effects: %i[crypto raises],
              provenance: operation.provenance.first
            )
          end
          if webhook[:signature_header]
            instructions << instruction(
              nil, :verify_signature,
              {
                algorithm: webhook[:signature_algorithm],
                encoding: webhook[:signature_encoding],
                header_name: webhook[:signature_header],
                header: "payload.headers[#{webhook[:signature_header].inspect}]",
                body: "payload.raw_body",
                material: webhook[:signature_material] || "raw_body",
                unverified: webhook[:unverified_callback] == "accept" ? "accept" : "reject",
                tolerance: webhook[:signature_tolerance_seconds],
                jwks_path: webhook[:jwks_path]
              }.compact,
              Domain::Types::BOOLEAN,
              effects: %i[crypto raises],
              provenance: operation.provenance.first
            )
          end
          instructions << instruction(
            "%provider_id", :extract,
            { input: "payload", path: webhook[:provider_correlation_key] || "id" },
            Domain::Types::Identifier.new(domain: :provider)
          )
          if webhook[:event_key]
            instructions << instruction(
              "%provider_event", :extract,
              { input: "payload", path: webhook[:event_key] },
              Domain::Types::Scalar.new(name: :event, representation: :string)
            )
          end
          provider_status_type = Domain::Types::Status.new(vocabulary: hir.provider_name, values: status_map.keys)
          event_statuses = callback_event_statuses(webhook)
          allowed_events = Array(webhook[:events]).map(&:to_s).reject(&:empty?).uniq.sort.freeze
          if webhook[:status_key]
            instructions << instruction(
              "%provider_status", :extract,
              { input: "payload", path: webhook[:status_key] },
              provider_status_type
            )
          elsif webhook[:event_key] && !event_statuses.empty?
            instructions << instruction(
              "%provider_status", :derive_status,
              { input: "%provider_event", table: event_statuses },
              provider_status_type
            )
          else
            # No schema-declared state can be read safely. The status vocabulary
            # validator reports an open event field when one exists; nil keeps
            # this inspectable MIR fail-closed at runtime as well.
            instructions << instruction(
              "%provider_status", :const,
              { value: nil },
              provider_status_type
            )
          end
          if webhook[:event_key] && webhook[:status_key]
            instructions << instruction(
              nil, :assert_event_status_agreement,
              {
                event: "%provider_event", status: "%provider_status",
                allowed_events: allowed_events, table: event_statuses
              },
              Domain::Types::RESULT,
              effects: %i[control raises]
            )
          end
          instructions << instruction(
            "%platform_status", :map_status,
            { input: "%provider_status", table: status_map },
            Domain::Types::Status.new(vocabulary: "space", values: %w[in_progress approved rejected])
          )
          instructions << instruction(
            "%callback_body_bytes", :byte_size,
            { input: "payload.raw_body" },
            Domain::Types::INTEGER
          )
          if webhook[:delivery_key]
            instructions << instruction(
              "%callback_event_id", :extract,
              { input: "payload", path: webhook[:delivery_key] },
              Domain::Types::STRING
            )
            instructions << instruction(
              "%delivery_id", :extract,
              { input: "payload", path: webhook[:delivery_key] },
              Domain::Types::Identifier.new(domain: :provider_delivery)
            )
            instructions << instruction(
              "%callback_body_sha256", :digest,
              { algorithm: "sha256", input: "payload.raw_body" },
              Domain::Types::STRING,
              effects: [:crypto]
            )
            callback_body_sha256 = "%callback_body_sha256"
          else
            instructions << instruction(
              "%delivery_id", :digest,
              { algorithm: "sha256", input: "payload.raw_body" },
              Domain::Types::Identifier.new(domain: :provider_delivery),
              effects: [:crypto]
            )
            callback_body_sha256 = "%delivery_id"
          end
          if webhook[:platform_correlation_key]
            instructions << instruction(
              "%platform_id", :extract,
              { input: "payload", path: webhook[:platform_correlation_key] },
              Domain::Types::Identifier.new(domain: :platform)
            )
          end
          if webhook[:amount_key]
            instructions << instruction(
              "%callback_amount", :extract,
              { input: "payload", path: webhook[:amount_key] },
              Domain::Types::UNKNOWN
            )
          end
          if webhook[:currency_key]
            instructions << instruction(
              "%callback_currency", :extract,
              { input: "payload", path: webhook[:currency_key] },
              Domain::Types::STRING
            )
          end
          if webhook[:timestamp_key]
            instructions << instruction(
              "%callback_event_timestamp", :extract,
              { input: "payload", path: webhook[:timestamp_key] },
              Domain::Types::UNKNOWN
            )
          end
          transition = callback_transition_contract
          audit = {
            delivery_id: "%delivery_id",
            event_id: webhook[:delivery_key] ? "%callback_event_id" : nil,
            event: webhook[:event_key] ? "%provider_event" : nil,
            event_timestamp: webhook[:timestamp_key] ? "%callback_event_timestamp" : nil,
            body_bytes: "%callback_body_bytes",
            body_sha256: callback_body_sha256,
            signature: webhook[:signature_header] ? {
              header: webhook[:signature_header],
              algorithm: webhook[:signature_algorithm],
              encoding: webhook[:signature_encoding]
            }.compact : nil,
            inbound_auth: inbound_auth.empty? ? nil : inbound_auth.map do |credential|
              { scheme: credential["scheme"], header: credential["header"] }.freeze
            end.freeze
          }.compact
          instructions << instruction(
            nil, :atomic_transition,
            {
              method: transition[:method],
              approve: transition[:approve],
              reject: transition[:reject],
              provider_id: "%provider_id",
              platform_status: "%platform_status",
              delivery_id: "%delivery_id",
              platform_id: webhook[:platform_correlation_key] ? "%platform_id" : nil,
              provider_amount: webhook[:amount_key] ? "%callback_amount" : nil,
              provider_currency: webhook[:currency_key] ? "%callback_currency" : nil,
              audit: audit,
              guarantees: transition[:guarantees]
            }.compact,
            Domain::Types::RESULT,
            effects: %i[storage control]
          )

          Procedure.new(
            name: :process_callback,
            parameters: { payload: "CallbackEnvelope" },
            return_type: Domain::Types::RESULT,
            instructions: instructions,
            terminator: Terminator.new(
              opcode: :switch,
              arguments: { value: "%platform_status", correlation: "%provider_id" },
              targets: { "approved" => "approve", "rejected" => "reject", "in_progress" => "ack", "_" => "unknown" },
              provenance: operation.provenance.first
            )
          )
        end

        # A status poll exists to read the provider's state. When no state field
        # is common to the operation's success responses there is nothing to
        # read, and lowering a request whose response contract cannot be
        # completed only produces a program the verifier has to reject. The
        # procedure declares itself unsupported instead, and the operation loses
        # the status role it cannot honour.
        def lower_fetch_status
          operation = hir.operations.find { |candidate| candidate.role == :status }
          return unsupported_procedure(:fetch_status, "Provider specification has no status operation") unless operation

          lowered_response_paths = response_paths(operation)
          if lowered_response_paths[:status].to_s.empty?
            return unsupported_procedure(
              :fetch_status,
              "Status operation #{operation.id} declares no state field shared by its success responses"
            )
          end

          instructions = poll_snapshot_guards("before_request")
          lowered_response_identifier_types = response_identifier_types(operation, lowered_response_paths)
          instructions << instruction("%provider_id", :load, { path: "operation.provider_operation_id" }, Domain::Types::Identifier.new(domain: :provider))
          request_fields = status_request_fields
          unless request_fields.empty?
            instructions << instruction(
              "%status_payload", :object,
              { fields: request_fields },
              Domain::Types::Object.new(name: "ProviderStatusRequest", fields: request_fields)
            )
          end
          instructions << instruction(
            "%response", :http_request,
            {
              operation_id: operation.id,
              role: operation.role,
              method: operation.method,
              path: operation.path,
              path_parameters: path_parameters(operation),
              query_parameters: query_parameters(operation),
              headers: request_headers(operation),
              authorization: operation_auth_plan(operation),
              response_statuses: operation.responses.keys.map(&:to_s),
              success_statuses: success_statuses(operation),
              response_actions: response_actions(operation),
              response_paths: lowered_response_paths,
              response_identifier_types: lowered_response_identifier_types,
              body: request_fields.empty? ? nil : "%status_payload"
            }.compact,
            Domain::Types::RESPONSE,
            effects: %i[io raises],
            provenance: operation.provenance.first
          )
          instructions.concat(poll_snapshot_guards("before_result"))
          instructions << instruction(
            "%provider_status", :extract,
            { input: "%response", path: lowered_response_paths.fetch(:status) },
            Domain::Types::Status.new(vocabulary: hir.provider_name, values: status_map.keys)
          )
          instructions << instruction(
            "%platform_status", :map_status,
            { input: "%provider_status", table: status_map },
            Domain::Types::Status.new(vocabulary: "space", values: %w[in_progress approved rejected])
          )

          Procedure.new(
            name: :fetch_status,
            parameters: { operation: "Operation" },
            return_type: Domain::Types::RESULT,
            instructions: instructions,
            terminator: response_switch(operation)
          )
        end

        # Nothing to guard, and nothing to claim, unless the target profile
        # both binds the operation's status field and declares which platform
        # statuses are terminal.
        def poll_snapshot_guards(phase)
          path = support.status_path
          final_statuses = support.final_statuses
          return [] if path.nil? || final_statuses.empty?

          [instruction(
            nil, :guard_final_snapshot,
            { path: path, final_statuses: final_statuses, phase: phase },
            Domain::Types::RESULT, effects: [:control]
          )]
        end

        def unsupported_procedure(name, reason)
          Procedure.new(
            name: name,
            parameters: default_parameters(name),
            return_type: Domain::Types::RESULT,
            instructions: [instruction(nil, :unsupported, { reason: reason }, Domain::Types::RESULT, effects: [:control])],
            terminator: Terminator.new(opcode: :return, arguments: { value: "unsupported" })
          )
        end

        def default_parameters(name)
          case name
          when :process_callback then { payload: "CallbackEnvelope" }
          when :fetch_status then { operation: "Operation" }
          else { operation: "Operation", request_method: "RequestMethod" }
          end
        end

        def response_switch(operation, response_ref: "%response")
          targets = response_actions(operation).dup
          targets["_"] = "unknown"
          Terminator.new(
            opcode: :switch,
            arguments: { value: "#{response_ref}.status", status: "%platform_status" },
            targets: targets,
            provenance: operation.provenance.first
          )
        end

        def idempotency_namespace(operation)
          "#{hir.provider_name}:#{operation.id}"
        end
      end
    end
  end
end
