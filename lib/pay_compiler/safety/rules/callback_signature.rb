# frozen_string_literal: true

require_relative "../rule"

module PayCompiler
  module Safety
    module Rules
      # Can an unauthenticated caller move money by POSTing to the callback URL?
      #
      # A payout webhook is an unauthenticated public endpoint that approves
      # payments. The signature is the only thing standing between it and the
      # internet. The rule requires, in the lowered program:
      #   * a `verify_signature` instruction carrying the !crypto effect,
      #   * placed before any instruction that reads or maps a status,
      #   * that is fail-closed (!raises rather than a boolean nobody checks),
      #   * with a signature algorithm the compiler could actually resolve.
      class CallbackSignature < Rule
        STATUS_OPCODES = %i[extract map_status].freeze
        SUPPORTED_ENCODINGS = {
          "hmac-sha256" => %w[hex_lower hex_upper base64 base64url],
          "jws-rs256" => %w[jws_compact]
        }.freeze

        def code
          "PAY-SIGN-001"
        end

        def title
          "Unsigned callback acceptance"
        end

        def call(compilation)
          operation = callback_operation(compilation)
          return no_callback(compilation) unless operation

          verification = find_instruction(compilation, :process_callback, :verify_signature)
          credentials = inbound_credentials(compilation)
          evidence = collect_evidence(compilation, operation, verification, credentials)
          pointer = signature_pointer(compilation, operation)

          if verification.nil? || !verification.effects.include?(:crypto)
            return transport_only(evidence, pointer, credentials) if credentials.any?

            return unverified(operation, evidence, pointer)
          end
          return ordering_violation(evidence, pointer) unless verified_first?(compilation)
          return fail_open(evidence, pointer) unless verification.effects.include?(:raises)
          return unresolved_algorithm(evidence, pointer) if unresolved?(verification)
          return parsed_delivery(evidence, pointer, verification) if verification.arguments[:unverified].to_s == "accept"

          verdict(
            :pass,
            "The callback is rejected before any status is read unless its `#{verification.arguments[:algorithm]}` / `#{verification.arguments[:encoding]}` signature verifies.",
            evidence: evidence,
            pointer: pointer
          )
        end

        private

        def no_callback(compilation)
          verdict(
            :not_applicable,
            "The provider declares no inbound callback, so there is no unauthenticated entry point that can change an operation.",
            evidence: [
              fact("no operation is classified with direction=inbound"),
              fact(
                unsupported_procedure?(compilation, :process_callback) ? "process_callback is lowered to `unsupported` and returns a typed not_implemented failure" : "process_callback was not lowered",
                mir_ref(:process_callback)
              ),
              fact(
                procedure(compilation, :fetch_status) && !unsupported_procedure?(compilation, :fetch_status) ? "status changes are observed only through the authenticated fetch_status poll" : "no status surface was lowered at all",
                mir_ref(:fetch_status)
              )
            ],
            remediation: "None required for signature verification. Confirm that the platform actually polls fetch_status, because it is the only status source this provider offers."
          )
        end

        # A shared credential in a request header proves the sender knows a
        # secret; it says nothing about these bytes. Anyone who ever saw one
        # delivery - a log line, a proxy, a retry queue - can send any body they
        # like under the same credential, and the handler will accept it.
        def transport_only(evidence, pointer, credentials)
          verdict(
            :warn,
            "The callback is authenticated by transport credentials (#{credentials.map { |item| "#{item.arguments[:scheme]} in #{item.arguments[:header_name]}" }.join(', ')}) and by nothing else: the sender proves it holds a shared secret, but no signature binds that secret to the body, so a captured credential replays any payload.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Accept the residual risk explicitly, or obtain the provider's body-signing scheme and verify the raw request bytes as well. Until then treat every notification as unauthenticated data and reconcile through fetch_status before releasing money."
          )
        end

        # The platform hands process_callback the parsed body, so the bytes the
        # signature covers are not there to check. The service verifies them
        # whenever they are supplied; a bare parsed delivery reaches the
        # platform transition on the platform's word alone.
        def parsed_delivery(evidence, pointer, verification)
          header = verification.arguments[:header_name]
          verdict(
            :warn,
            "The `#{verification.arguments[:algorithm]}` signature in `#{header}` is verified only when the delivery carries the raw request bytes; a callback handed over as parsed JSON, which is how the target platform delivers it, reaches the platform transition unverified.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Verify #{header} over the raw request bytes in the webhook controller before calling process_callback, or pass them along as raw_body with the headers so the service verifies them itself. The recorded unverified_callback decision is the residual a human accepts."
          )
        end

        def unverified(operation, evidence, pointer)
          verdict(
            :fail,
            "The callback endpoint accepts unsigned notifications: anyone who learns the URL can approve or reject a payment.",
            evidence: evidence,
            pointer: pointer || pointer_of(operation),
            remediation: "Do not enable the callback. Obtain the provider's signing scheme, then verify the raw request bytes before reading any field of the body."
          )
        end

        def ordering_violation(evidence, pointer)
          verdict(
            :fail,
            "The callback body is read before its signature is verified.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Move verify_signature to the first instruction of process_callback; parsing attacker-controlled JSON before authentication is itself the attack surface."
          )
        end

        def fail_open(evidence, pointer)
          verdict(
            :fail,
            "Signature verification is not fail-closed: a verification error does not stop the transition.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Verification must abort the procedure. A boolean result that nobody inspects is equivalent to no verification at all."
          )
        end

        def unresolved_algorithm(evidence, pointer)
          verdict(
            :fail,
            "The callback signature algorithm or encoding could not be resolved to a supported verifier.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Pin the algorithm and encoding (digest, hex or base64, and exactly which bytes are signed) from the provider's integration guide, then re-compile. Guessing here fails open or rejects every legitimate notification."
          )
        end

        def verified_first?(compilation)
          verification = instruction_index(compilation, :process_callback, :verify_signature)
          first_read = instruction_index(compilation, :process_callback, *STATUS_OPCODES)
          return false if verification.nil?
          return true if first_read.nil?

          verification < first_read
        end

        def unresolved?(verification)
          algorithm = verification.arguments[:algorithm].to_s.strip.downcase
          encoding = verification.arguments[:encoding].to_s.strip.downcase
          material = verification.arguments[:material].to_s
          supported_material = if algorithm == "hmac-sha256"
                                 if material == "timestamp.raw_body"
                                   verification.arguments[:tolerance].is_a?(Integer) &&
                                     verification.arguments[:tolerance].positive?
                                 else
                                   material == "raw_body" && verification.arguments[:tolerance].nil?
                                 end
                               else
                                 algorithm == "jws-rs256" && material == "raw_body" &&
                                   verification.arguments[:tolerance].nil?
                               end
          !SUPPORTED_ENCODINGS.fetch(algorithm, []).include?(encoding) || !supported_material
        end

        def inbound_credentials(compilation)
          procedure_instructions(compilation, :process_callback)
            .select { |instruction| instruction.opcode == :verify_inbound_auth }
        end

        def collect_evidence(compilation, operation, verification, credentials)
          entries = []
          entries << fact(
            "#{operation.id} #{operation.method} #{operation.path} is inbound: the provider calls the platform",
            pointer_of(operation)
          )
          parameter = signature_parameter(operation)
          entries << if parameter
                       fact(
                         "signature header `#{parameter['name']}` is declared with required: #{parameter['required'] == true}",
                         parameter_pointer(operation, parameter)
                       )
                     else
                       fact("no signature header is declared on the callback", "#{pointer_of(operation)}/parameters")
                     end
          entries << anonymity_evidence(operation)
          entries << if verification
                       fact(
                         "process_callback runs verify_signature(algorithm: #{verification.arguments[:algorithm].inspect}, header: #{verification.arguments[:header]}, body: #{verification.arguments[:body]}) with effects #{effect_list(verification)} at instruction #{instruction_index(compilation, :process_callback, :verify_signature)}; a delivery carrying no raw body is #{verification.arguments[:unverified].to_s == 'accept' ? 'processed unverified (recorded unverified_callback decision)' : 'refused'}",
                         mir_ref(:process_callback)
                       )
                     else
                       fact("process_callback contains no verify_signature instruction", mir_ref(:process_callback))
                     end
          credentials.each do |credential|
            entries << fact(
              "process_callback runs verify_inbound_auth(scheme: #{credential.arguments[:scheme].inspect}, header: #{credential.arguments[:header]}) with effects #{effect_list(credential)}",
              mir_ref(:process_callback)
            )
          end
          entries << ordering_evidence(compilation)
          entries.concat(raw_body_diagnostics(compilation))
          entries.compact
        end

        def ordering_evidence(compilation)
          first_read = instruction_index(compilation, :process_callback, *STATUS_OPCODES)
          return fact("process_callback reads no field of the callback body", mir_ref(:process_callback)) if first_read.nil?

          instruction = procedure_instructions(compilation, :process_callback)[first_read]
          fact(
            "the first body read is `#{instruction.opcode}` at instruction #{first_read}",
            mir_ref(:process_callback)
          )
        end

        def raw_body_diagnostics(compilation)
          diagnostics_with(compilation, "SEC-WEBHOOK-001").map do |diagnostic|
            fact("compiler diagnostic SEC-WEBHOOK-001: #{diagnostic.message}", diagnostic.pointer)
          end
        end

        def anonymity_evidence(operation)
          return fact("the callback declares an authentication scheme in addition to the signature", pointer_of(operation)) unless Array(operation.auth).empty?

          fact(
            "the callback declares no authentication scheme, so the signature is the only credential protecting it",
            pointer_of(operation)
          )
        end

        def signature_parameter(operation)
          header_parameters(operation).find do |item|
            [item["name"], item["description"]].compact.join(" ").match?(/signature|hmac|подпис/i)
          end
        end

        def signature_pointer(_compilation, operation)
          parameter = signature_parameter(operation)
          parameter ? parameter_pointer(operation, parameter) : pointer_of(operation)
        end

        def effect_list(instruction)
          instruction.effects.map { |effect| "!#{effect}" }.join(" ")
        end
      end
    end
  end
end
