# frozen_string_literal: true

require_relative "../rule"

module PayCompiler
  module Safety
    module Rules
      # Can a retried create charge the customer twice?
      #
      # Three separate questions, all of which must hold:
      #   1. does the provider accept an idempotency key on the money-moving
      #      request at all, and is it mandatory?
      #   2. does the compiled integration actually send one?
      #   3. is the key *stable* across retries? A freshly generated random key
      #      per attempt is worse than no key: it looks safe and deduplicates
      #      nothing. The lowered program must derive it from the platform
      #      operation id (uuid5), not from a random source.
      class IdempotencyKey < Rule
        UNSTABLE_OPCODES = %i[random uuid4 secure_random timestamp now].freeze

        def code
          "PAY-IDEMP-001"
        end

        def title
          "Idempotency on money-moving requests"
        end

        def call(compilation)
          operation = create_operation(compilation)
          return no_create_operation unless operation

          parameter = idempotency_parameter(operation)
          key = key_derivation(compilation)
          evidence = collect_evidence(compilation, operation, parameter, key)
          pointer = parameter ? parameter_pointer(operation, parameter) : pointer_of(operation)

          # Order matters: when the provider offers no key at all, the absence
          # of a derivation in the lowered program is a consequence of that,
          # not a second, independent defect.
          unless parameter
            return persistent_dispatch(evidence, pointer) if persistent_dispatch_guarantee?(compilation)
            return unknown_outcome_only(operation, evidence, pointer) if no_automatic_retry?(compilation)

            return undeclared(operation, evidence, pointer)
          end
          return unstable_key(evidence, pointer) unless stable_key?(compilation, key)
          return optional(operation, evidence, pointer) unless parameter["required"] == true

          verdict(
            :pass,
            "Every money-moving request carries a mandatory idempotency key that is stable across retries.",
            evidence: evidence,
            pointer: pointer
          )
        end

        private

        def no_create_operation
          verdict(
            :warn,
            "No money-moving create operation was identified, so double-payment exposure cannot be audited.",
            evidence: [fact("no operation was classified with role=create")],
            remediation: "Bind the money-moving operation explicitly in the target profile or decisions lock, then re-run the audit."
          )
        end

        def unstable_key(evidence, pointer)
          verdict(
            :fail,
            "The idempotency key is not derived from the platform operation id, so a retry is a new payment.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Derive the key deterministically from the platform operation id (uuid5) and reuse it for every attempt of the same operation, including attempts after a timeout."
          )
        end

        def undeclared(operation, evidence, pointer)
          verdict(
            :fail,
            "The provider declares no idempotency key on #{operation.method} #{operation.path}: a retried create can pay twice.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Ask the provider for an idempotency header. Until it exists, treat every timeout as an unknown outcome: never retry blind, reconcile through the status endpoint first."
          )
        end

        def persistent_dispatch(evidence, pointer)
          verdict(
            :pass,
            "The provider has no idempotency key, but the compiled contract declares a persistent dispatch claim with an at-most-once dispatch guarantee.",
            evidence: evidence,
            pointer: pointer
          )
        end

        def unknown_outcome_only(operation, evidence, pointer)
          verdict(
            :warn,
            "#{operation.method} #{operation.path} is never retried automatically and transport ambiguity is returned for reconciliation, but no provider idempotency key or persistent at-most-once dispatch claim exists.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Residual risk: the provider may accept the request before the connection fails, and a later manual resend can duplicate it. Require explicit risk acceptance in strict mode; for production, add a provider idempotency contract or a durable platform dispatch claim and reconcile unknown outcomes before any resend."
          )
        end

        def optional(operation, evidence, pointer)
          verdict(
            :warn,
            "The idempotency key is optional in the provider contract; deduplication is a courtesy, not a guarantee.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Confirm in writing that #{operation.id} deduplicates on the key, and keep the stable uuid5 derivation. Optional keys are frequently ignored by provider rate-limit or failover paths."
          )
        end

        def collect_evidence(compilation, operation, parameter, key)
          entries = []
          entries << fact(
            "#{operation.id} #{operation.method} #{operation.path} moves money (role=create)",
            pointer_of(operation)
          )
          entries << if parameter
                       fact(
                         "provider declares header `#{parameter['name']}` with required: #{parameter['required'] == true}",
                         parameter_pointer(operation, parameter)
                       )
                     else
                       fact(
                         "no header parameter matching /idempotency/i is declared on the request",
                         "#{pointer_of(operation)}/parameters"
                       )
                     end
          entries << key_evidence(compilation, key)
          entries << sent_evidence(compilation)
          entries << transport_policy_evidence(compilation)
          duplicate = duplicate_response(compilation, operation)
          if duplicate
            entries << fact(
              "response #{duplicate} is compiled to `idempotent_success`, so a deduplicated replay is treated as success instead of as a failure",
              "#{pointer_of(operation)}/responses/#{duplicate}"
            )
          end
          entries.concat(idempotency_diagnostics(compilation))
          entries.compact
        end

        def key_evidence(compilation, key)
          return fact("create_request builds no idempotency key", mir_ref(:create_request)) unless key

          if key.opcode == :uuid5
            fact(
              "create_request derives #{key.result} = uuid5(namespace: #{key.arguments[:namespace].inspect}, name: #{key.arguments[:name]}) from #{platform_id_path(compilation) || 'an unknown source'}",
              mir_ref(:create_request)
            )
          else
            fact("create_request builds the key with `#{key.opcode}`, which is not reproducible across attempts", mir_ref(:create_request))
          end
        end

        def sent_evidence(compilation)
          request = find_instruction(compilation, :create_request, :http_request)
          headers = request ? (request.arguments[:headers] || {}) : {}
          header = headers.keys.find { |name| name.to_s.match?(/idempot/i) }
          return fact("the create request sends no idempotency header", mir_ref(:create_request)) unless header

          fact("create_request sends `#{header}: #{headers[header]}` on every attempt", mir_ref(:create_request))
        end

        def idempotency_diagnostics(compilation)
          diagnostics_with(compilation, "IDEMP-001").map do |diagnostic|
            fact("compiler diagnostic IDEMP-001: #{diagnostic.message}", diagnostic.pointer)
          end
        end

        def transport_policy_evidence(compilation)
          contract = transport_contract(compilation)
          fact(
            "retry_policy=#{contract[:retry_policy].inspect}; unknown_outcome=#{contract[:action].inspect}; status_operation_id=#{contract[:status_operation_id].inspect}; persistent_dispatch_claim=#{contract[:persistent_dispatch_claim]}; at_most_once_guarantee=#{contract[:at_most_once_guarantee]}",
            mir_ref(:create_request)
          )
        end

        def no_automatic_retry?(compilation)
          contract = transport_contract(compilation)
          contract[:retry_policy] == "never" && %w[reconcile manual_review].include?(contract[:action])
        end

        def persistent_dispatch_guarantee?(compilation)
          contract = transport_contract(compilation)
          contract[:persistent_dispatch_claim] == true && contract[:at_most_once_guarantee] == true
        end

        def transport_contract(compilation)
          request = find_instruction(compilation, :create_request, :http_request)
          arguments = request&.arguments || {}
          outcome = arguments[:unknown_outcome]
          outcome = {} unless outcome.is_a?(Hash)
          {
            retry_policy: arguments[:retry_policy].to_s,
            action: outcome[:action].to_s,
            status_operation_id: outcome[:status_operation_id],
            persistent_dispatch_claim: outcome[:persistent_dispatch_claim],
            at_most_once_guarantee: outcome[:at_most_once_guarantee]
          }
        end

        def idempotency_parameter(operation)
          header_parameters(operation).find { |item| item["name"].to_s.match?(/idempot/i) }
        end

        def key_derivation(compilation)
          procedure_instructions(compilation, :create_request).find do |item|
            item.opcode == :uuid5 || UNSTABLE_OPCODES.include?(item.opcode)
          end
        end

        def stable_key?(compilation, key)
          return false unless key&.opcode == :uuid5

          source = key.arguments[:name].to_s
          return true unless source.start_with?("%")

          platform_id_path(compilation).to_s.start_with?("operation.")
        end

        def platform_id_path(compilation)
          key = procedure_instructions(compilation, :create_request).find { |item| item.opcode == :uuid5 }
          return nil unless key

          reference = key.arguments[:name].to_s
          return reference unless reference.start_with?("%")

          definition = procedure_instructions(compilation, :create_request).find do |item|
            item.result == reference && item.opcode == :load
          end
          definition&.arguments&.dig(:path)
        end

        # A replay response is a property of this operation's own action table.
        # The cross-operation table deliberately does not carry the create-only
        # `idempotent_success`, so asking it would find nothing.
        def duplicate_response(compilation, operation)
          scoped = mappings(compilation)[:operation_errors]
          actions = (scoped.is_a?(Hash) && (scoped[operation.id] || scoped[operation.id.to_sym])) || {}
          Array(operation.responses.keys).map(&:to_s).sort.find do |status|
            (actions[status] || actions[status.to_sym]).to_s == "idempotent_success"
          end
        end
      end
    end
  end
end
