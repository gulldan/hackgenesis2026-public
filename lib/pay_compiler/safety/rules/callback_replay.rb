# frozen_string_literal: true

require_relative "../rule"

module PayCompiler
  module Safety
    module Rules
      # A valid signature proves authorship, not freshness.
      #
      # If the signed material is only the body, then a notification captured
      # once stays valid forever: an attacker (or a buggy provider retry queue)
      # can replay `payout.failed` after the payout has been approved, or
      # replay `completed` for an operation that was later returned.
      #
      # Two defences exist and the rule looks for either:
      #   * the signature itself binds a timestamp or nonce, and the verifier
      #     enforces an acceptance window;
      #   * the payload carries a unique notification id the handler stores and
      #     refuses to process twice.
      class CallbackReplay < Rule
        TIMESTAMP_SCHEME = /\bt=|timestamp|\bts\b|\bnonce\b|\biat\b|replay/i
        WINDOW = /(?:older than|within|no more than)\s+(\d+)\s*(second|minute|hour)|(\d+)[\s-]*(second|minute|hour)s?\s*(?:window|tolerance|skew)/i
        WINDOW_ARGUMENTS = %i[window tolerance max_age timestamp nonce freshness skew].freeze
        NONCE_FIELDS = /\A(?:id|event_id|notification_id|delivery_id|message_id|sequence|nonce)\z/

        def code
          "PAY-REPLAY-001"
        end

        def title
          "Callback replay protection"
        end

        def call(compilation)
          operation = callback_operation(compilation)
          return no_callback unless operation

          scheme = signature_scheme_text(operation)
          window = acceptance_window(scheme)
          verification = find_instruction(compilation, :process_callback, :verify_signature)
          enforced = window_enforced?(verification)
          nonce = nonce_fields(compilation, operation)
          deduplicated = delivery_deduplicated?(compilation)
          evidence = collect_evidence(compilation, operation, scheme, window, enforced, nonce, deduplicated)
          pointer = pointer_of(operation)

          if timestamped?(scheme)
            return enforced_window(evidence, pointer) if enforced
            return deduplicated_delivery(evidence, pointer) if deduplicated

            return ignored_window(evidence, pointer, window)
          end

          return deduplicated_delivery(evidence, pointer) if deduplicated

          replayable(evidence, pointer, nonce)
        end

        private

        def no_callback
          verdict(
            :not_applicable,
            "The provider declares no inbound callback, so there is no notification to replay.",
            evidence: [fact("no operation is classified with direction=inbound")]
          )
        end

        def enforced_window(evidence, pointer)
          verdict(
            :pass,
            "The signature binds a timestamp and the compiled verifier enforces the acceptance window.",
            evidence: evidence,
            pointer: pointer
          )
        end

        def deduplicated_delivery(evidence, pointer)
          verdict(
            :pass,
            "The callback transition atomically deduplicates every signed delivery before changing payment state.",
            evidence: evidence,
            pointer: pointer
          )
        end

        def ignored_window(evidence, pointer, window)
          verdict(
            :fail,
            "The provider signs a timestamp#{window ? " with a #{window} acceptance window" : ''}, but the compiled verifier ignores it: a captured notification stays valid forever.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Parse the timestamp out of the signature header, include it in the signed material exactly as the provider specifies, and reject anything outside the declared window. Compare the HMAC in constant time."
          )
        end

        def replayable(evidence, pointer, nonce)
          available = nonce.empty? ? "and the payload carries no notification id to deduplicate on" : "and the notification id #{quote_list(nonce)} is not used for deduplication"
          verdict(
            :warn,
            "The signature covers only the body, so a previously delivered notification can be replayed verbatim #{available}.",
            evidence: evidence,
            pointer: pointer,
            remediation: nonce.empty? ? "Deduplicate on the provider operation id plus the target status, and combine with the terminal-state latch from PAY-FINAL-001: a replayed message must be acknowledged and dropped, never re-applied." : "Persist #{quote_list(nonce)} per delivery and drop a repeat before applying any transition."
          )
        end

        # "Reject notifications whose timestamp is older than 5 minutes." -> "5-minute"
        def acceptance_window(scheme)
          match = scheme.match(WINDOW)
          return nil unless match

          amount = match[1] || match[3]
          unit = match[2] || match[4]
          "#{amount}-#{unit.downcase}"
        end

        def timestamped?(scheme)
          scheme.match?(TIMESTAMP_SCHEME)
        end

        def window_enforced?(verification)
          return false unless verification
          return false unless verification.arguments[:algorithm].to_s == "hmac-sha256"
          return false unless verification.arguments[:material].to_s == "timestamp.raw_body"

          verification.arguments.keys.map(&:to_sym).any? { |key| WINDOW_ARGUMENTS.include?(key) }
        end

        def signature_scheme_text(operation)
          parameter = header_parameters(operation).find do |item|
            [item["name"], item["description"]].compact.join(" ").match?(/signature|hmac|подпис/i)
          end
          [parameter && parameter["description"], operation.summary].compact.join(" ")
        end

        def nonce_fields(compilation, operation)
          required = Array(resolve_schema(compilation, operation.request_schema)["required"]).map(&:to_s)
          fields = []
          each_property(compilation, operation.request_schema) do |path, schema|
            name = path.last.to_s
            next unless name.match?(NONCE_FIELDS)
            next unless path.length == 1 && required.include?(name)
            next unless %w[string integer].include?(Array(schema["type"]).first.to_s)

            fields << name
          end
          fields.uniq.sort
        end

        def collect_evidence(compilation, operation, scheme, window, enforced, nonce, deduplicated)
          entries = []
          entries << fact(
            "signed material is #{signed_material(compilation)}",
            mir_ref(:process_callback)
          )
          entries << if timestamped?(scheme)
                       fact(
                         "the provider documents a freshness element in the signature scheme#{window ? " (#{window} acceptance window)" : ''}: #{excerpt(scheme)}",
                         pointer_of(operation)
                       )
                     else
                       fact("the provider documents no timestamp or nonce in the signature scheme", pointer_of(operation))
                     end
          entries << fact(
            enforced ? "verify_signature carries a freshness argument" : "verify_signature takes only algorithm, header and body: no timestamp, window or nonce is checked",
            mir_ref(:process_callback)
          )
          entries << if nonce.empty?
                       fact("the callback payload declares no required unique notification id", "#{pointer_of(operation)}/requestBody")
                     else
                       fact("the callback payload declares required unique field(s) #{quote_list(nonce)}", "#{pointer_of(operation)}/requestBody")
                     end
          entries << fact(
            deduplicated ? "atomic_transition guarantees deduplicate_delivery" : "no persistent delivery deduplication is present",
            mir_ref(:process_callback)
          )
          entries << replay_impact(compilation)
          entries.compact
        end

        def delivery_deduplicated?(compilation)
          transition = find_instruction(compilation, :process_callback, :atomic_transition)
          Array(transition&.arguments&.dig(:guarantees)).map(&:to_s).include?("deduplicate_delivery")
        end

        # Replay only matters because of what a replayed message can do. Naming
        # the reachable transition is what makes this actionable.
        def replay_impact(compilation)
          instruction = find_instruction(compilation, :process_callback, :map_status)
          table = instruction ? (instruction.arguments[:table] || {}) : {}
          reachable = table.select { |_provider, platform| %w[approved rejected].include?(platform.to_s) }.keys.map(&:to_s).sort
          return nil if reachable.empty?

          fact(
            "a replayed message carrying #{quote_list(reachable)} is applied as a final transition",
            mir_ref(:process_callback)
          )
        end

        def signed_material(compilation)
          verification = find_instruction(compilation, :process_callback, :verify_signature)
          return "not established: process_callback verifies nothing" unless verification

          "#{verification.arguments[:body]} under #{verification.arguments[:algorithm].inspect}"
        end

        def excerpt(text)
          collapsed = text.to_s.gsub(/\s+/, " ").strip
          collapsed.length > 160 ? "#{collapsed[0, 157]}..." : collapsed
        end
      end
    end
  end
end
