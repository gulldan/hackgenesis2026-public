# frozen_string_literal: true

module PayCompiler
  module Drift
    module ComparatorSupport
      class MoneyComparator
        ISO_CURRENCY = /\A[A-Z]{3}\z/

        def initialize(model:, decimal_comparator:)
          @model = model
          @decimal_comparator = decimal_comparator
        end

        def call(baseline:, candidate:)
          before = model.money(baseline)
          after = model.money(candidate)
          changes = []

          if unit_signature(before) != unit_signature(after)
            changes << Change.new(
              kind: :money_unit_changed,
              severity: :breaking,
              subject: "money representation",
              before: unit_description(before),
              after: unit_description(after),
              pointer: after[:source_pointer] || before[:source_pointer],
              remediation: "The amount the provider expects is no longer the same number. Re-compile: every generated conversion, threshold and fixture changes with it, and a stale build under- or over-pays by the ratio of the two scales."
            )
          end

          changes.concat(threshold_change(before, after, :platform_minimum, "minimum operation amount", raised_is_breaking: true))
          changes.concat(threshold_change(before, after, :platform_maximum, "maximum operation amount", raised_is_breaking: false))
          changes
        end

        private

        attr_reader :model, :decimal_comparator

        def threshold_change(before, after, key, subject, raised_is_breaking:)
          previous = before[key]
          current = after[key]
          return [] if previous.to_s == current.to_s

          direction = decimal_comparator.call(previous, current)
          return [] if direction.zero? && !previous.nil? && !current.nil?

          tighter = raised_is_breaking ? direction.positive? : direction.negative?
          currency = after[:currency] || before[:currency]
          [Change.new(
            kind: :money_threshold_changed,
            severity: tighter ? :breaking : :compatible,
            subject: subject,
            before: format_amount(previous, currency),
            after: format_amount(current, currency),
            pointer: after[:source_pointer] || before[:source_pointer],
            remediation: threshold_remediation(before, after, key, tighter)
          )]
        end

        def threshold_remediation(before, after, key, tighter)
          provider_key = key == :platform_minimum ? :provider_minimum : :provider_maximum
          provider_note = "The provider expresses this as #{before[provider_key].inspect} -> #{after[provider_key].inspect} in #{after[:provider_scale] || before[:provider_scale]} units."
          return "#{provider_note} The limit is looser than before; existing traffic stays valid." unless tighter

          "#{provider_note} Operations that used to pass now fail at the provider. Re-compile so check_conditions rejects them in platform units before the request is built, and decide what happens to operations already queued between the old and the new limit - they must be re-routed or cancelled, not silently retried."
        end

        def format_amount(value, currency)
          return nil if value.nil?

          code = currency.to_s
          return "#{value} #{code}" if code.match?(ISO_CURRENCY)

          "#{value} (platform major units)"
        end

        def unit_signature(model)
          [model[:currency], model[:provider_scale], model[:provider_representation], model[:factor], model[:dynamic]].map(&:to_s)
        end

        def unit_description(model)
          base = "#{model[:currency]} #{model[:provider_scale]} #{model[:provider_representation]}"
          return "#{base}, runtime exponent" if model[:dynamic]

          model[:factor] ? "#{base}, x#{model[:factor]}" : base
        end
      end
    end
  end
end
