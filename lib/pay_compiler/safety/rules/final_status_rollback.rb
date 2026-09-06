# frozen_string_literal: true

require_relative "../rule"

module PayCompiler
  module Safety
    module Rules
      # Can an operation that is already approved or rejected be moved back to
      # a non-final state?
      #
      # This is the single most expensive webhook bug in payouts. Providers do
      # not guarantee delivery order, and they re-deliver on timeouts. A
      # `processing` notification that arrives after `completed` will, in a
      # naive handler, reopen a settled payout: the platform then re-checks,
      # re-notifies the merchant, and in the worst case re-pays.
      #
      # The rule reads the target profile for the finality of each platform
      # status and then asks whether any status-writing surface in the lowered
      # program can emit a non-final status without the platform's atomic
      # terminal-state latch behind it. Inspecting the operation first is not
      # that latch, and the evidence says so in as many words.
      class FinalStatusRollback < Rule
        SURFACES = { process_callback: "callback", fetch_status: "status poll" }.freeze

        def code
          "PAY-FINAL-001"
        end

        def title
          "Final state rollback"
        end

        def call(compilation)
          final = final_platform_statuses(compilation)
          non_final = non_final_platform_statuses(compilation)
          return no_finality_contract if final.empty?

          exposed = SURFACES.keys.select { |name| regressive_surface?(compilation, name, non_final) }
          evidence = collect_evidence(compilation, final, non_final, exposed)

          return no_status_surface(evidence, final) if writable_surfaces(compilation).empty?
          return safe(evidence, final) if exposed.empty?
          return callback_rollback(compilation, evidence, non_final) if exposed.include?(:process_callback)

          poll_rollback(evidence, non_final)
        end

        private

        def no_finality_contract
          verdict(
            :warn,
            "The target profile declares no final statuses, so rollback of a settled operation cannot be audited.",
            evidence: [fact("profile `statuses` map is empty or has no final_success/final_failure entry")],
            remediation: "Declare which platform statuses are terminal in the target profile before compiling for production."
          )
        end

        # Neither surface is compiled, so this build cannot roll an operation
        # back for the same reason it cannot move one forward. That is a rule
        # never reached, not a rule satisfied.
        def no_status_surface(evidence, final)
          verdict(
            :not_applicable,
            "This build has no compiled surface that writes a platform status, so nothing in it can move #{quote_list(final)} back to a non-final status.",
            evidence: evidence,
            remediation: "Reconcile these operations outside the generated service; it observes no status at all."
          )
        end

        def writable_surfaces(compilation)
          SURFACES.keys.select do |name|
            procedure(compilation, name) && !unsupported_procedure?(compilation, name)
          end
        end

        def safe(evidence, final)
          verdict(
            :pass,
            "No compiled surface can move #{quote_list(final)} back to a non-final status.",
            evidence: evidence
          )
        end

        def callback_rollback(compilation, evidence, non_final)
          operation = callback_operation(compilation)
          verdict(
            :fail,
            "A late or re-delivered callback can move a finalised operation back to #{quote_list(non_final)}.",
            evidence: evidence,
            pointer: pointer_of(operation),
            remediation: "Latch the terminal state: before applying a callback transition, load the operation's current status and drop the message when it is already final. Acknowledge with 200 so the provider stops re-delivering, but do not write."
          )
        end

        def poll_rollback(evidence, non_final)
          verdict(
            :warn,
            "A status poll can race a concurrent final transition in platform storage; the caller snapshot alone cannot protect persistence.",
            evidence: evidence,
            remediation: "Stop polling once an operation reaches a terminal status, and ignore a non-final poll result for an operation the platform has already finalised."
          )
        end

        def regressive_surface?(compilation, name, non_final)
          return false if unsupported_procedure?(compilation, name)
          return false unless procedure(compilation, name)
          return false if regressive_statuses(compilation, name, non_final).empty?

          !latched?(compilation, name)
        end

        # Provider statuses this surface can observe that map onto a non-final
        # platform status.
        def regressive_statuses(compilation, name, non_final)
          table = status_table(compilation, name)
          table.select { |_provider, platform| non_final.include?(platform.to_s) }.keys.map(&:to_s).sort
        end

        def status_table(compilation, name)
          instruction = find_instruction(compilation, name, :map_status)
          instruction ? (instruction.arguments[:table] || {}) : status_map(compilation)
        end

        # Reading the operation's status is not a latch: the read and the write
        # are separate, and anything can settle the operation in between. The
        # only latch this rule accepts is the platform's atomic transition
        # carrying the `terminal_state_latch` guarantee it was lowered with.
        #
        # ponytail: the guarantee is a declaration the target profile makes and
        # the lowerer records; the compiler cannot execute the platform code
        # that has to honour it. Verifying that needs a platform-side
        # conformance test, which is outside a compiler's reach.
        def latched?(compilation, name)
          transition = find_instruction(compilation, name, :atomic_transition)
          Array(transition&.arguments&.dig(:guarantees)).map(&:to_s).include?("terminal_state_latch")
        end

        def collect_evidence(compilation, final, non_final, exposed)
          entries = []
          entries << fact(
            "target profile #{profile_id(compilation)} declares #{finality_summary(compilation)}",
            profile_pointer(compilation)
          )
          SURFACES.each do |name, label|
            entries.concat(surface_evidence(compilation, name, label, non_final, exposed))
          end
          entries.concat(provider_event_evidence(compilation))
          entries << fact("terminal statuses under audit: #{quote_list(final)}")
          entries.compact
        end

        def surface_evidence(compilation, name, label, non_final, exposed)
          if unsupported_procedure?(compilation, name)
            return [fact("#{name} is lowered to `unsupported`, so the #{label} cannot write a status", mir_ref(name))]
          end
          return [] unless procedure(compilation, name)

          entries = []
          guard = find_instruction(compilation, name, :guard_final_snapshot)
          if guard
            entries << fact("#{name} reads the profile-bound `#{guard.arguments[:path]}` before transport and again before returning, and refuses a snapshot already in #{quote_list(guard.arguments[:final_statuses])}", mir_ref(name))
          end
          regressive = regressive_statuses(compilation, name, non_final)
          if regressive.empty?
            entries << fact("#{name} maps no provider status onto a non-final platform status", mir_ref(name))
          else
            entries << fact(
              "#{name} maps #{quote_list(regressive)} onto #{quote_list(non_final)}",
              mir_ref(name)
            )
          end
          terminator = procedure_terminator(compilation, name)
          if terminator && exposed.include?(name)
            entries << fact(
              "#{name} dispatches on #{terminator.arguments[:value]} with arms [#{terminator.targets.map { |condition, target| "#{condition} -> #{target}" }.join(', ')}]; the platform status it reports is decided by the provider's answer",
              mir_ref(name)
            )
            # Two different residuals, and the evidence must not confuse them:
            # a guarded surface still cannot bind the platform's write, an
            # unguarded one never looked at the operation at all.
            entries << if guard
                         fact("#{name} is not an atomic transition, so the check it does perform cannot bind a concurrent write in platform storage", mir_ref(name))
                       else
                         fact("#{name} never reads the operation's current status before the transition", mir_ref(name))
                       end
          elsif find_instruction(compilation, name, :atomic_transition)
            entries << fact(
              "#{name} delegates to the profile's atomic transition, which is lowered with the declared `terminal_state_latch` guarantee; honouring it is the platform's side of the contract",
              mir_ref(name)
            )
          end
          entries
        end

        # The provider telling us, in its own specification, that it emits
        # non-final notifications is what turns this from theory into practice.
        def provider_event_evidence(compilation)
          operation = callback_operation(compilation)
          return [] unless operation

          events = non_final_values(compilation, operation, /\A(?:event|event_type|type)\z/)
          kind = "notification event"
          if events.empty?
            events = non_final_values(compilation, operation, /\A(?:status|state)\z/)
            kind = "notification state"
          end
          return [] if events.empty?

          [fact(
            "the provider declares the non-final #{kind}#{events.one? ? '' : 's'} #{quote_list(events)}, so out-of-order delivery is expected traffic, not an edge case",
            "#{pointer_of(operation)}/requestBody"
          )]
        end

        # Values this callback can carry that the compiled table maps onto a
        # non-final platform status.
        def non_final_values(compilation, operation, pattern)
          non_final = non_final_platform_statuses(compilation)
          table = status_table(compilation, :process_callback)
          values = []
          each_property(compilation, operation.request_schema) do |path, schema|
            next unless path.last.to_s.match?(pattern)

            enum = Array(schema["enum"])
            next if enum.length < 2

            enum.each do |value|
              tail = value.to_s.split(".").last
              values << value.to_s if non_final.include?(table[tail].to_s)
            end
          end
          values.uniq.sort
        end

        def profile_id(compilation)
          compilation&.profile.respond_to?(:id) ? compilation.profile.id : "target profile"
        end

        def profile_pointer(compilation)
          "profile:#{profile_id(compilation)}/statuses"
        end

        def finality_summary(compilation)
          profile_statuses(compilation).sort.map { |name, kind| "#{name}=#{kind}" }.join(", ")
        end
      end
    end
  end
end
