# frozen_string_literal: true

require_relative "../rule"

module PayCompiler
  module Safety
    module Rules
      # Webhooks that carry both an `event` and a `status` carry two
      # descriptions of the same fact. Nothing in the schema forces them to
      # agree, and providers do send `event: payout.failed` alongside
      # `status: completed` during incident recovery. Whichever field the
      # handler happens to read decides whether the merchant is paid.
      #
      # The rule reports the asymmetry between the two vocabularies and, more
      # importantly, which one the compiled program actually believes.
      class EventStatusAgreement < Rule
        EVENT_NAMES = /\A(?:event|event_type|type)\z/
        STATUS_NAMES = /\A(?:status|state)\z/

        def code
          "PAY-EVENT-001"
        end

        def title
          "Event and status agreement in callbacks"
        end

        def call(compilation)
          operation = callback_operation(compilation)
          return no_callback unless operation

          events = enum_values(compilation, operation, EVENT_NAMES)
          statuses = enum_values(compilation, operation, STATUS_NAMES)
          return single_vocabulary(compilation, operation, statuses) if events.empty?
          return no_status_field(compilation, operation, events) if statuses.empty?

          decision = decision_field(compilation)
          missing_events = statuses - events.map { |event| event.split(".").last }
          orphan_events = events.reject { |event| statuses.include?(event.split(".").last) }
          evidence = collect_evidence(compilation, operation, events, statuses, decision, missing_events, orphan_events)

          if agreement_enforced?(compilation)
            evidence << fact("process_callback rejects a delivery unless its event suffix agrees with its explicit status", mir_ref(:process_callback))
            return verdict(
              :pass,
              "The callback enforces event/status agreement before applying a transition.",
              evidence: evidence,
              pointer: pointer_of(operation)
            )
          end

          verdict(
            :warn,
            asymmetry_message(decision, missing_events, orphan_events),
            evidence: evidence,
            pointer: pointer_of(operation),
            remediation: "Treat one field as authoritative - the status - and reject the notification when the event's own state does not agree with it, instead of silently preferring one. Keep fetch_status as the reconciliation path for the states that have no event."
          )
        end

        private

        def no_callback
          verdict(
            :not_applicable,
            "The provider declares no inbound callback, so there is no second status vocabulary to disagree with.",
            evidence: [fact("no operation is classified with direction=inbound")]
          )
        end

        def single_vocabulary(compilation, operation, statuses)
          verdict(
            :pass,
            "The notification carries a single state vocabulary, so event and status cannot contradict each other.",
            evidence: [
              fact("the callback payload declares no event/type enum", "#{pointer_of(operation)}/requestBody"),
              fact("the callback state vocabulary is #{quote_list(statuses)}", "#{pointer_of(operation)}/requestBody"),
              fact("process_callback decides on `#{decision_field(compilation) || 'no field'}`", mir_ref(:process_callback))
            ]
          )
        end

        def no_status_field(compilation, operation, events)
          verdict(
            :warn,
            "The notification carries an event but no explicit status, so the platform state is inferred from the event name alone.",
            evidence: [
              fact("event vocabulary #{quote_list(events)}", "#{pointer_of(operation)}/requestBody"),
              fact("the callback payload declares no status/state enum", "#{pointer_of(operation)}/requestBody"),
              fact("process_callback decides on `#{decision_field(compilation) || 'no field'}`", mir_ref(:process_callback))
            ],
            pointer: pointer_of(operation),
            remediation: "Pin the event-to-status table explicitly and reconcile through fetch_status before applying a final transition."
          )
        end

        def asymmetry_message(decision, missing_events, orphan_events)
          parts = []
          parts << "no state is announced for #{quote_list(missing_events)}" unless missing_events.empty?
          parts << "events #{quote_list(orphan_events)} have no matching state" unless orphan_events.empty?
          detail = parts.empty? ? "the two vocabularies line up but nothing enforces it per message" : parts.join(" and ")
          "The callback carries two vocabularies for one fact: #{detail}, and the compiled handler decides on `#{decision || 'no field'}` alone."
        end

        def decision_field(compilation)
          instruction = procedure_instructions(compilation, :process_callback).find do |item|
            item.opcode == :extract && item.arguments[:path].to_s.split(".").last.to_s.match?(STATUS_NAMES)
          end
          return instruction.arguments[:path].to_s if instruction

          fallback = procedure_instructions(compilation, :process_callback).find { |item| item.opcode == :extract }
          fallback&.arguments&.dig(:path)&.to_s
        end

        def agreement_enforced?(compilation)
          procedure_instructions(compilation, :process_callback).any? do |item|
            item.opcode == :assert_event_status_agreement && item.effects.include?(:raises)
          end
        end

        def enum_values(compilation, operation, pattern)
          values = []
          each_property(compilation, operation.request_schema) do |path, schema|
            next unless path.last.to_s.match?(pattern)

            # A single-valued const is a discriminator tag, not a vocabulary.
            enum = Array(schema["enum"]).map(&:to_s)
            values.concat(enum) if enum.length > 1
          end
          values.uniq.sort
        end

        def collect_evidence(compilation, operation, events, statuses, decision, missing_events, orphan_events)
          entries = []
          entries << fact("event vocabulary #{quote_list(events)}", "#{pointer_of(operation)}/requestBody")
          entries << fact("status vocabulary #{quote_list(statuses)}", "#{pointer_of(operation)}/requestBody")
          entries << fact("states announced by no event: #{missing_events.empty? ? 'none' : quote_list(missing_events)}")
          entries << fact("events with no matching state: #{orphan_events.empty? ? 'none' : quote_list(orphan_events)}")
          entries << fact(
            decision ? "process_callback extracts `#{decision}` and never reads the event into the decision" : "process_callback extracts no status field",
            mir_ref(:process_callback)
          )
          entries.concat(asymmetry_diagnostics(compilation))
          entries.compact
        end

        def asymmetry_diagnostics(compilation)
          diagnostics_with(compilation, "STATUS-ASYM-001").map do |diagnostic|
            fact("compiler diagnostic STATUS-ASYM-001: #{diagnostic.message}", diagnostic.pointer)
          end
        end
      end
    end
  end
end
