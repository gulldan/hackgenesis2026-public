# frozen_string_literal: true

module PayCompiler
  module Drift
    module ComparatorSupport
      class PropertyComparator
        CONSTRAINTS = {
          "maxLength" => :upper,
          "minLength" => :lower,
          "maximum" => :upper,
          "minimum" => :lower,
          "maxItems" => :upper,
          "minItems" => :lower,
          "multipleOf" => :exact,
          "pattern" => :exact,
          "format" => :exact
        }.freeze

        def initialize(model:, decimal_comparator:)
          @model = model
          @decimal_comparator = decimal_comparator
        end

        def call(baseline:, candidate:)
          before = model.properties(baseline)
          after = model.properties(candidate)
          changes = []

          (before.keys & after.keys).sort.each do |key|
            old = before[key]
            new = after[key]
            changes.concat(required_change(old, new))
            changes.concat(constraint_change(old, new, candidate))
            changes.concat(enum_change(old, new))
          end

          (after.keys - before.keys).sort.each do |key|
            new = after[key]
            next unless new[:required]

            changes << Change.new(
              kind: :field_required_added,
              severity: :breaking,
              subject: new[:subject],
              before: nil,
              after: "required",
              pointer: "#{new[:container]}/required",
              remediation: "A new mandatory field. Populate #{new[:subject]} in the request the platform builds; the provider rejects the call without it."
            )
          end

          changes
        end

        private

        attr_reader :model, :decimal_comparator

        def required_change(old, new)
          return [] if old[:required] == new[:required]

          if new[:required]
            [Change.new(
              kind: :field_required_added,
              severity: :breaking,
              subject: new[:subject],
              before: "optional",
              after: "required",
              pointer: "#{new[:container]}/required",
              remediation: "Every request must now carry #{new[:subject]}. Confirm the platform can always supply it - operations created before the upgrade may not have a value - and add a check_conditions guard so a missing value fails before the money moves, not at the provider."
            )]
          else
            [Change.new(
              kind: :field_required_removed,
              severity: :compatible,
              subject: new[:subject],
              before: "required",
              after: "optional",
              pointer: "#{new[:container]}/required",
              remediation: "No action required for requests. If #{new[:subject]} appears in a response the integration reads, extraction must now tolerate its absence."
            )]
          end
        end

        def constraint_change(old, new, candidate)
          CONSTRAINTS.filter_map do |keyword, direction|
            next if skip_constraint?(keyword, new, candidate)

            previous = old[:schema].is_a?(Hash) ? old[:schema][keyword] : nil
            current = new[:schema].is_a?(Hash) ? new[:schema][keyword] : nil
            next if previous.to_s == current.to_s

            tightened = tightened?(direction, previous, current)
            Change.new(
              kind: tightened ? :constraint_tightened : :constraint_relaxed,
              severity: tightened ? :breaking : :compatible,
              subject: "#{new[:subject]} #{keyword}",
              before: previous,
              after: current,
              pointer: new[:pointer],
              remediation: tightened ? "Values the platform used to send are now rejected. Validate #{new[:subject]} against the new constraint in check_conditions before the request leaves." : "The constraint is looser than before; existing values remain valid."
            )
          end
        end

        def enum_change(old, new)
          return [] if model.status_field?(new)

          previous = model.enum_values(old)
          current = model.enum_values(new)
          return [] if previous == current

          changes = []
          removed = previous - current
          added = current - previous
          unless removed.empty?
            changes << Change.new(
              kind: :enum_value_removed,
              severity: :breaking,
              subject: "#{new[:subject]} vocabulary",
              before: removed.join(", "),
              after: nil,
              pointer: "#{new[:pointer]}/enum",
              remediation: "Values #{removed.join(', ')} are no longer accepted or produced. Stop sending them, and map them defensively if in-flight operations can still return them."
            )
          end
          unless added.empty?
            changes << Change.new(
              kind: :enum_value_added,
              severity: :risky,
              subject: "#{new[:subject]} vocabulary",
              before: nil,
              after: added.join(", "),
              pointer: "#{new[:pointer]}/enum",
              remediation: "New values #{added.join(', ')}. Harmless for a request vocabulary; if this field appears in a response, the integration must keep its unknown-value fallback."
            )
          end
          changes
        end

        def skip_constraint?(keyword, entry, candidate)
          return false unless %w[minimum maximum].include?(keyword)

          field = model.money(candidate)[:request_field].to_s
          !field.empty? && entry[:subject].to_s.split(".").last == field
        end

        def tightened?(direction, previous, current)
          case direction
          when :upper then decimal_comparator.call(previous, current).positive?
          when :lower then decimal_comparator.call(previous, current).negative?
          else true
          end
        end
      end
    end
  end
end
