# frozen_string_literal: true

module PayCompiler
  module Decisions
    class Resolver
      Resolution = Data.define(
        :questions, :applied, :stale, :unanswered, :orphans, :provider_name, :assumed, :conditional_requirements
      ) do
        def initialize(
          questions:, applied:, stale:, unanswered:, orphans:, provider_name:,
          assumed: [], conditional_requirements: []
        )
          super
        end

        # The recorded subject is a convenience for a human reading the lock
        # file; the identifier is what binds an answer to a question. A
        # hand-written entry that carries only the id still has to reach the
        # axis that applies it, or the finding would be cleared as answered
        # while nothing in the program changed.
        def decisions
          applied.to_h do |answer|
            subject = answer.subject || question_for(answer.question_id)&.subject
            [subject.to_s, answer.value]
          end
        end

        # Best-effort values the compiler took by itself. Kept apart from
        # +decisions+ so that a reader can always tell an operator's answer from
        # the compiler's own reading of the specification.
        def assumptions
          assumed.to_h { |question| [question.subject, question.assumption.value] }
        end

        # The minor-unit exponents an operator settled, currency to exponent.
        # They are read as a set rather than applied one subject at a time: the
        # amount factor is computed from them in the same pass, and which of
        # the two answers the loop happened to reach first must not decide how
        # much money moves.
        def recorded_exponents
          assumptions.merge(decisions).filter_map do |subject, value|
            next unless subject.start_with?("money.exponent.")
            next if value == "unresolved"

            [subject.delete_prefix("money.exponent."), Integer(value, exception: false)]
          end.reject { |_currency, exponent| exponent.nil? }.to_h.freeze
        end

        def value_for(question_id)
          applied.find { |answer| answer.question_id == question_id.to_s }&.value ||
            assumed.find { |question| question.id == question_id.to_s }&.assumption&.value
        end

        def complete?
          unanswered.empty? && stale.empty? && open.empty?
        end

        # Answers that deliberately keep a decision open. They are recorded, but
        # they do not unblock strict compilation.
        def open
          applied.select { |answer| answer.value == "unresolved" }
        end

        # The questions that still keep `compile` from clearing the integration:
        # blocking questions nobody answered, or answered with "unresolved". The
        # rest of the queue is recorded and no longer in the way, which is the
        # difference between "28 waiting" and "28 to read through".
        def blocking
          left_open = open.map(&:question_id) + unanswered.map(&:id)
          questions.select { |question| question.blocking? && left_open.include?(question.id) }
        end

        def question_for(question_id)
          questions.find { |question| question.id == question_id.to_s }
        end

        # The conditional-requirement rules as the generated service will
        # enforce them: the reconstructed rule plus the verdict the overrides
        # file or the recorded assumption put on it.
        def resolved_conditional_requirements
          conditional_requirements.map do |requirement|
            value = decisions[requirement["subject"]] || assumptions[requirement["subject"]] || "unresolved"
            requirement.merge(
              "rule" => value,
              "decision" => if decisions.key?(requirement["subject"])
                              "recorded"
                            elsif assumptions.key?(requirement["subject"])
                              "assumed"
                            else
                              "unresolved"
                            end
            ).freeze
          end.freeze
        end

        def to_h
          {
            "questions" => questions.length,
            "applied" => applied.length,
            "assumed" => assumed.length,
            "stale" => stale.length,
            "unanswered" => unanswered.length,
            "orphans" => orphans.length,
            "assumptions" => assumed.map do |question|
              {
                "axis" => question.axis,
                "subject" => question.subject,
                "value" => question.assumption.value,
                "rationale" => question.assumption.rationale,
                "pointer" => question.pointer,
                "question_id" => question.id
              }
            end,
            "conditional_requirements" => resolved_conditional_requirements
          }
        end

        # Reports the state of the decision lock through the same channel as
        # every other compiler finding, in a deterministic order.
        def diagnostics
          entries = []
          # An answer of "unresolved" is not an answer. It is the same state as
          # a missing one - the compiler still emits no rule - so it is reported
          # the same way. Recording a deferral must not buy a release that not
          # recording it would refuse.
          missing = (unanswered + open.filter_map { |answer| question_for(answer.question_id) })
          missing.uniq.sort_by(&:id).each do |question|
            entries << Diagnostics::Diagnostic.new(
              code: "DECISION-REQUIRED-001",
              severity: question.blocking? ? :error : :warning,
              message: "#{question.subject} is not answered in the decisions lock (#{question.code})",
              pointer: question.pointer,
              details: {
                question_id: question.id,
                origin: question.code,
                subject: question.subject,
                blocking: question.blocking?,
                options: question.values,
                default: question.default
              }
            )
          end
          stale.sort_by(&:question_id).each do |answer|
            entries << Diagnostics::Diagnostic.new(
              code: "DECISION-STALE-001",
              severity: :warning,
              message: "recorded answer #{answer.value.inspect} for #{answer.subject || answer.question_id} was given for a different specification",
              pointer: answer.pointer,
              details: { question_id: answer.question_id, recorded_value: answer.value, recorded_digest: answer.spec_digest }
            )
          end
          orphans.sort_by(&:question_id).each do |answer|
            entries << Diagnostics::Diagnostic.new(
              code: "DECISION-ORPHAN-001",
              severity: :info,
              message: "recorded answer #{answer.question_id} no longer matches any question and can be removed",
              pointer: answer.pointer,
              details: { question_id: answer.question_id, recorded_value: answer.value }
            )
          end
          applied.sort_by(&:question_id).each do |answer|
            entries << Diagnostics::Diagnostic.new(
              code: "DECISION-APPLIED-001",
              severity: :info,
              message: "#{answer.subject || answer.question_id} = #{answer.value} (from the decisions lock)",
              pointer: answer.pointer,
              details: { question_id: answer.question_id, origin: answer.code, value: answer.value }
            )
          end
          assumed.sort_by(&:id).each do |question|
            entries << Diagnostics::Diagnostic.new(
              code: "DECISION-ASSUMED-001",
              severity: :info,
              message: "#{question.subject} = #{question.assumption.value} (assumed: #{question.assumption.rationale})",
              pointer: question.pointer,
              details: {
                question_id: question.id,
                origin: question.code,
                axis: question.axis,
                subject: question.subject,
                value: question.assumption.value,
                rationale: question.assumption.rationale,
                options: question.values,
                override: "record #{question.subject} in decisions.lock.yml (axis #{question.axis})"
              }
            )
          end
          entries.freeze
        end

        # Rewrites the compilation mappings with the answers that were applied.
        # Returns a new hash; the input is not modified.
        #
        # Assumptions are written first so that a recorded answer for the same
        # subject always overwrites the compiler's own reading.
        def apply_to_mappings(mappings)
          result = symbolize(mappings)
          assumptions.merge(decisions).each do |subject, value|
            next if value == "unresolved"

            case subject
            when /\Astatus\./ then apply_status(result, subject.split(".", 2).last, value)
            when /\Amoney\.unit\./ then apply_money(result, value)
            when /\Afield\.source\./ then apply_field_source(result, subject.delete_prefix("field.source."), value)
            when /\Awebhook\.signature_algorithm\./ then apply_webhook_algorithm(result, value)
            when /\Awebhook\.signature_encoding\./ then apply_webhook(result, :signature_encoding, value)
            when /\Awebhook\.signature_material\./ then apply_webhook(result, :signature_material, value)
            when /\Awebhook\.unverified_callback\./ then apply_webhook(result, :unverified_callback, value)
            end
          end
          exponents = recorded_exponents
          result[:money] = (result[:money] || {}).merge(recorded_exponents: exponents).freeze unless exponents.empty?
          result[:decisions] = decisions.reject { |_subject, value| value == "unresolved" }.freeze
          result[:assumptions] = assumptions.freeze
          result[:conditional_requirements] = resolved_conditional_requirements
          result.freeze
        end

        private

        def symbolize(mappings)
          (mappings || {}).each_with_object({}) do |(key, value), output|
            output[key.to_sym] = value.is_a?(Hash) ? value.dup : value
          end
        end

        # One answer settles every spelling of the same status. The provider
        # declares `SUCCESSFUL` and `successful` as two enum members, the map
        # keeps both rows because the wire carries whichever it likes, and the
        # operator was asked once - so the answer lands on both.
        def apply_status(result, provider_status, value)
          statuses = (result[:statuses] || {}).dup
          canonical = Analysis::StatusVocabulary.canonical(provider_status)
          matching = statuses.keys.select { |key| Analysis::StatusVocabulary.canonical(key) == canonical }
          matching = [provider_status] if matching.empty?
          matching.each { |key| statuses[key] = value }
          result[:statuses] = statuses.freeze
        end

        # `field.source.merchantAccount` names a request body field;
        # `field.source.query.locale` names the query parameter `locale`. Both
        # answers put the same "$configuration.<VAR>" source on the mapping the
        # lowerer reads, one under :fields and one under :parameters.
        def apply_field_source(result, field, value)
          return unless value == "configuration"

          location, name = field.split(".", 2)
          unless PARAMETER_LOCATIONS.include?(location) && name
            location = nil
            name = field
          end
          source = Domain::SemanticFieldClassifier.configuration_source(provider_name, name)
          location ? apply_parameter_source(result, location, name, source) : apply_body_source(result, name, source)
        end

        def apply_body_source(result, field, source)
          fields = (result[:fields] || {}).dup
          fields[field] = source
          result[:fields] = fields.freeze
        end

        def apply_parameter_source(result, location, name, source)
          parameters = (result[:parameters] || {}).dup
          scoped = (parameters[location] || {}).dup
          scoped[name] = source
          parameters[location] = scoped.freeze
          result[:parameters] = parameters.freeze
        end

        def apply_money(result, value)
          money = (result[:money] || {}).dup
          case value
          when "minor"
            money[:provider_representation] = :integer
            currency = resolved_currency(money)
            exponent = Money::CurrencyRegistry.new.exponent(currency, overrides: recorded_exponents)
            if exponent
              money[:provider_scale] = :minor
              money[:factor] = 10**exponent
              money[:dynamic] = false
            else
              money[:provider_scale] = :dynamic
              money[:factor] = nil
              money[:platform_minimum] = nil
              money[:dynamic] = true
            end
          when "major"
            money[:provider_scale] = :major
            money[:factor] = 1
            money[:dynamic] = false
          end
          minimum = money[:provider_minimum]
          money[:platform_minimum] = (BigDecimal(minimum.to_s) / money[:factor]).to_s("F") if minimum && money[:factor]
          result[:money] = money.freeze
        rescue ArgumentError, TypeError
          result[:money] = money.freeze
        end

        def resolved_currency(money)
          allowed = Array(money[:allowed_currencies]).map { |value| value.to_s.upcase }.uniq
          return allowed.first if allowed.one?

          value = money[:currency].to_s.upcase
          value if value.match?(/\A[A-Z]{3}\z/)
        end

        def apply_webhook(result, key, value)
          webhook = (result[:webhook] || {}).dup
          webhook[key] = value
          result[:webhook] = webhook.freeze
        end

        def apply_webhook_algorithm(result, value)
          webhook = (result[:webhook] || {}).dup
          webhook[:signature_algorithm] = value
          webhook[:signature_encoding] = "jws_compact" if value == "jws-rs256"
          result[:webhook] = webhook.freeze
        end
      end
    end
  end
end
