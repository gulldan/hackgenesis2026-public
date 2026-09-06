# frozen_string_literal: true

module PayCompiler
  module Emission
    class RSpecCallbackExampleBuilder
      Example = RSpecRenderer::Example
      PROCESS_CALLBACK = RSpecRenderer::PROCESS_CALLBACK
      SIGNATURE = RSpecRenderer::SIGNATURE
      VOCABULARY = RSpecRenderer::VOCABULARY
      ORDERING = RSpecRenderer::ORDERING
      UNMAPPED_PROVIDER_STATUS = RSpecRenderer::UNMAPPED_PROVIDER_STATUS
      FINAL_STATUSES = RSpecRenderer::FINAL_STATUSES
      NON_FINAL_STATUS = RSpecRenderer::NON_FINAL_STATUS

      def initialize(context, fixtures:, origins:, literals:)
        @context = context
        @fixtures = fixtures
        @origins = origins
        @literals = literals
      end

      def callback_examples
        unless context.callback?
          return [
            Example.new(
              group: PROCESS_CALLBACK,
              description: "reports process_callback as not implemented because the specification declares no inbound webhook",
              origin: [
                "MIR process_callback: unsupported reason=\"Provider specification has no inbound webhook\"",
                "DIR-INBOUND-001 at #/paths - no operation was classified as inbound"
              ],
              body: [
                "result = build_service.process_callback({})",
                "",
                "expect_failure(result, \"provider.callback_not_supported\")"
              ],
              fact: { kind: :unsupported, procedure: "process_callback", failure: "provider.callback_not_supported" }
            )
          ]
        end

        callback_targets.map { |target, provider_status| callback_example(target, provider_status) }
      end

      # `switch %platform_status [approved -> approve, rejected -> reject,
      # in_progress -> ack, _ -> unknown]`, exactly as the lowerer emits it.
      def callback_targets
        [
          ["approved", provider_status_for("approved")],
          ["rejected", provider_status_for("rejected")],
          [NON_FINAL_STATUS, provider_status_for(NON_FINAL_STATUS)],
          ["_", nil]
        ].reject { |target, provider_status| target != "_" && provider_status.nil? }
      end

      def callback_example(target, provider_status)
        status = provider_status || UNMAPPED_PROVIDER_STATUS
        body = callback_body(status)
        provider_id = callback_provider_id
        reason = nil
        unreachable = target != "_" && !context.callback_events.empty? && callback_event_matching(status).nil?
        lines = [
          "service = build_service(accept_signature: true)",
          "",
          "result = service.process_callback(callback_envelope(#{literal(body, 6)}))",
          ""
        ]
        case
        when unreachable
          lines << "expect_failure(result, \"provider.callback_event_status_mismatch\")"
          lines << "expect(service.transitions).to be_empty"
        when target == "approved"
          lines << "expect(service.transitions).to eq([[:approve_operation, #{rb(provider_id)}]])"
          lines << "expect(failed_result?(result)).to be(false)"
        when target == "rejected"
          reason = rejection_reason(body, status)
          lines << "expect(service.transitions).to eq([[:reject_operation, #{rb(provider_id)}, #{rb(reason)}]])"
        when target == "_"
          failure = context.callback_events.empty? ? "provider.unknown_status" : "provider.callback_event_status_mismatch"
          lines << "expect_failure(result, #{rb(failure)})"
          lines << "expect(service.transitions).to be_empty"
        else
          lines << "expect(failed_result?(result)).to be(false)"
          lines << "expect(result_status(result)).to eq(#{rb(target)})"
          lines << "expect(service.transitions).to be_empty"
        end

        Example.new(
          group: PROCESS_CALLBACK,
          description: callback_description(target, status),
          origin: origin_lines(
            "process_callback", "switch %platform_status [#{target} -> #{callback_action(target)}]",
            *callback_origin
          ),
          body: lines,
          fact: {
            kind: :switch, procedure: "process_callback", target: target,
            provider_status: status, platform_status: target == "_" ? nil : target, body: body,
            provider_id: provider_id, reason: reason,
            failure: (unreachable ? "provider.callback_event_status_mismatch" : (failure if target == "_"))
          }
        )
      end

      def callback_description(target, provider_status)
        case target
        when "approved" then "approves the operation when the callback carries provider status #{provider_status.inspect}"
        when "rejected" then "rejects the operation when the callback carries provider status #{provider_status.inspect}"
        when "_" then "refuses a callback whose provider status is outside the compiled vocabulary"
        else "acknowledges without a platform transition on provider status #{provider_status.inspect}"
        end
      end

      def callback_action(target)
        { "approved" => "approve", "rejected" => "reject", NON_FINAL_STATUS => "ack", "_" => "unknown" }.fetch(target, "ack")
      end

      # --- verify_signature --------------------------------------------------

      def signature_examples
        return [] unless context.callback? && signature_header

        body = callback_body(provider_status_for("approved") || context.status_map.keys.first)
        origin = origin_lines(
          "process_callback",
          "verify_signature algorithm=#{(signature_algorithm || 'unresolved').inspect} header=#{signature_header.inspect}",
          *signature_origin
        )
        [
          signature_accept_example(body, origin),
          *parsed_delivery_examples(body, origin),
          helper_transition_example(body, origin),
          Example.new(
            group: SIGNATURE,
            description: "rejects an unsigned callback",
            origin: origin,
            body: [
              "result = build_service.process_callback(callback_envelope(#{literal(body, 6)}, signature: :missing))",
              "",
              "expect_failure(result, \"provider.callback_signature_missing\")"
            ],
            fact: { kind: :signature, mode: :missing, body: body, failure: "provider.callback_signature_missing" }
          ),
          Example.new(
            group: SIGNATURE,
            description: "rejects a callback whose signature does not match the raw body",
            origin: origin,
            body: [
              "result = build_service.process_callback(callback_envelope(#{literal(body, 6)}, signature: :invalid))",
              "",
              "expect_failure(result, \"provider.callback_signature_invalid\")"
            ],
            fact: { kind: :signature, mode: :invalid, body: body, failure: "provider.callback_signature_invalid" }
          )
        ]
      end

      # The target platform hands process_callback the parsed body. The
      # examples exist only for a compilation that accepts that delivery; a
      # `reject` decision keeps the refusal example below.
      def parsed_delivery_examples(body, origin)
        return [] unless context.callback_unverified_policy == "accept"

        [
          Example.new(
            group: SIGNATURE,
            description: "processes a callback delivered as parsed JSON, the platform's own envelope, through the approve helper",
            origin: origin,
            body: [
              "service = build_service",
              "",
              "result = service.process_callback(#{literal(body, 6)})",
              "",
              "expect(failed_result?(result)).to be(false)",
              "expect(service.transitions).to eq([[:approve_operation, #{rb(callback_provider_id)}]])"
            ],
            fact: { kind: :signature, mode: :parsed, body: body, provider_id: callback_provider_id, failure: nil }
          ),
          Example.new(
            group: SIGNATURE,
            description: "rejects a parsed callback whose #{signature_header} does not match the canonical body",
            origin: origin,
            body: [
              "result = build_service.process_callback(\"body\" => #{literal(body, 6)}, \"headers\" => { #{rb(signature_header)} => \"0\" * 64 })",
              "",
              "expect_failure(result, \"provider.callback_signature_invalid\")"
            ],
            fact: { kind: :signature, mode: :reserialized_invalid, body: body, failure: "provider.callback_signature_invalid" }
          )
        ]
      end

      # Without the atomic hook the platform's own helpers apply the status.
      def helper_transition_example(body, origin)
        hook = context.callback_transition_method
        Example.new(
          group: SIGNATURE,
          description: "applies the transition through the platform's approve helper when no #{hook} hook is defined",
          origin: origin,
          body: [
            "service = build_service(accept_signature: true)",
            "service.singleton_class.send(:remove_method, #{hook.to_sym.inspect})",
            "",
            "result = service.process_callback(callback_envelope(#{literal(body, 6)}))",
            "",
            "expect(failed_result?(result)).to be(false)",
            "expect(service.transitions).to eq([[:approve_operation, #{rb(callback_provider_id)}]])"
          ],
          fact: { kind: :signature, mode: :helpers, body: body, provider_id: callback_provider_id, failure: nil }
        )
      end

      def signature_accept_example(body, origin)
        if hmac_sha256? || jws_rs256?
          Example.new(
            group: SIGNATURE,
            description: "accepts a callback signed with #{signature_algorithm} over the raw request bytes",
            origin: origin,
            body: [
              "result = build_service.process_callback(callback_envelope(#{literal(body, 6)}, signature: :valid))",
              "",
              "expect(failed_result?(result)).to be(false)"
            ],
            fact: { kind: :signature, mode: :valid, body: body, failure: nil }
          )
        else
          Example.new(
            group: SIGNATURE,
            description: "refuses every callback because the compiled algorithm #{(signature_algorithm || 'unresolved').inspect} is not verifiable",
            origin: origin,
            body: [
              "# SEC-WEBHOOK-001: the compiler could not resolve a verifiable scheme, so",
              "# the generated service fails closed instead of trusting the payload.",
              "result = build_service.process_callback(callback_envelope(#{literal(body, 6)}, signature: :valid))",
              "",
              "expect_failure(result, \"provider.callback_signature_invalid\")"
            ],
            fact: { kind: :signature, mode: :valid, body: body, failure: "provider.callback_signature_invalid" }
          )
        end
      end

      # --- money conversion --------------------------------------------------

      def status_examples
        context.status_map.map do |provider_status, platform_status|
          code = platform_status == "unresolved" ? "STATUS-UNMAPPED-001" : "STATUS-MAP-001"
          Example.new(
            group: VOCABULARY,
            description: "maps provider status #{provider_status.inspect} to platform status #{platform_status.inspect}",
            origin: origin_lines(
              "create_request", "map_status table entry #{provider_status.inspect} -> #{platform_status.inspect}",
              code, status_pointer(code)
            ),
            body: ["expect(build_service.send(:map_status, #{rb(provider_status)})).to eq(#{rb(platform_status)})"],
            fact: { kind: :map_status, provider_status: provider_status, platform_status: platform_status }
          )
        end
      end

      # --- callback ordering -------------------------------------------------

      def ordering_examples
        return [] unless context.callback?

        final = FINAL_STATUSES.filter_map { |platform| provider_status_for(platform)&.then { |value| [platform, value] } }.first
        return [] if final.nil?

        platform, final_status = final
        later = later_callback_status(platform)
        return [] unless later

        later_platform, later_status = later
        action = platform == "approved" ? :approve_operation : :reject_operation
        [
          Example.new(
            group: ORDERING,
            description: "keeps the #{platform} decision when a later #{later_platform} callback arrives",
            origin: origin_lines(
              "process_callback",
              "switch %platform_status [#{platform} -> #{callback_action(platform)}] before [#{later_platform} -> #{callback_action(later_platform)}]",
              "STATUS-MONOTONIC-001", callback_pointer
            ),
            body: [
              "service = build_service(accept_signature: true)",
              "",
              "service.process_callback(callback_envelope(#{literal(callback_body(final_status), 6)}))",
              "expect(service.transitions.map(&:first)).to eq([#{action.inspect}])",
              "",
              "# A late non-final callback must not issue a second transition, so the",
              "# recorded final platform status cannot be walked back.",
              "later = service.process_callback(callback_envelope(#{literal(callback_body(later_status), 6)}))",
              "expect(service.transitions.map(&:first)).to eq([#{action.inspect}])",
              "expect(result_status(later)).to eq(#{rb(platform)})"
            ],
            fact: {
              kind: :ordering, platform_status: platform, final_provider_status: final_status,
              later_provider_status: later_status, later_platform_status: later_platform,
              later_body: callback_body(later_status), action: action
            }
          )
        ]
      end

      private

      attr_reader :context, :fixtures, :origins, :literals

      def rb(value)
        literals.rb(value)
      end

      def literal(value, indent = 0)
        literals.literal(value, indent)
      end

      def signature_header
        literals.signature_header
      end

      def signature_algorithm
        literals.signature_algorithm
      end

      def hmac_sha256?
        literals.hmac_sha256?
      end

      def jws_rs256?
        literals.jws_rs256?
      end

      def origin_lines(*arguments)
        origins.origin_lines(*arguments)
      end

      def callback_origin
        origins.callback_origin
      end

      def signature_origin
        origins.signature_origin
      end

      def status_pointer(code)
        origins.status_pointer(code)
      end

      def callback_pointer
        origins.callback_pointer
      end

      def callback_body(status)
        fixtures.callback_body(status)
      end

      def provider_status_for(platform)
        fixtures.provider_status_for(platform)
      end

      def callback_event_matching(status)
        fixtures.callback_event_matching(status)
      end

      def callback_provider_id
        fixtures.callback_provider_id
      end

      def extract_provider_error(body)
        fixtures.extract_provider_error(body)
      end

      def map_error(status, code)
        fixtures.map_error(status, code)
      end

      # Mirrors the generated callback_rejection_reason: the provider's own
      # code when it is a short identifier, else the platform action, else the
      # provider status.
      def rejection_reason(body, status)
        code = extract_provider_error(body)
        return code if code.is_a?(String) && code.match?(/\A[\w.:-]{1,64}\z/)
        return map_error(nil, code) unless code.nil? || code.to_s.empty?

        status.to_s
      end

      def later_callback_status(platform)
        fixtures.later_callback_status(platform)
      end
    end
  end
end
