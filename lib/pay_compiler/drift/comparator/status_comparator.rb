# frozen_string_literal: true

module PayCompiler
  module Drift
    module ComparatorSupport
      class StatusComparator
        def initialize(model:)
          @model = model
        end

        def call(baseline:, candidate:)
          before = model.statuses(baseline)
          after = model.statuses(candidate)
          changes = []

          (after.keys - before.keys).sort.each do |status|
            target = after[status].to_s
            unresolved = unresolved_status?(target)
            changes << Change.new(
              kind: :provider_status_added,
              severity: unresolved ? :breaking : :compatible,
              subject: "provider status #{status}",
              before: nil,
              after: "#{status} -> #{target}",
              pointer: model.status_pointer(candidate, status),
              remediation: unresolved ? "The new status has no Space Payments meaning, so the compiled map_status returns `unresolved` and the operation stops rather than guessing. Decide whether #{status} is non-final, a success or a failure and record it before upgrading." : "The new status already maps onto #{target}. Confirm the mapping matches the provider's description."
            )
          end

          (before.keys - after.keys).sort.each do |status|
            changes << Change.new(
              kind: :provider_status_removed,
              severity: :compatible,
              subject: "provider status #{status}",
              before: "#{status} -> #{before[status]}",
              after: nil,
              pointer: model.status_pointer(baseline, status),
              remediation: "Keep the retired mapping: operations created before the upgrade can still report #{status} until they finish."
            )
          end

          (before.keys & after.keys).sort.each do |status|
            next if before[status].to_s == after[status].to_s

            changes << Change.new(
              kind: :provider_status_remapped,
              severity: :breaking,
              subject: "provider status #{status}",
              before: "#{status} -> #{before[status]}",
              after: "#{status} -> #{after[status]}",
              pointer: model.status_pointer(candidate, status),
              remediation: "The same provider status now means something else to the platform. Reconcile in-flight operations before deploying."
            )
          end

          changes
        end

        private

        attr_reader :model

        def unresolved_status?(target)
          target.empty? || target == "unresolved"
        end
      end
    end
  end
end
