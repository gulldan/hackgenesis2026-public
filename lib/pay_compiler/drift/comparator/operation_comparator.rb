# frozen_string_literal: true

module PayCompiler
  module Drift
    module ComparatorSupport
      class OperationComparator
        def initialize(model:)
          @model = model
        end

        def call(baseline:, candidate:)
          before = model.operations(baseline)
          after = model.operations(candidate)
          changes = []

          (before.keys - after.keys).sort.each do |id|
            operation = before[id]
            changes << Change.new(
              kind: :operation_removed,
              severity: :breaking,
              subject: "operation #{id}",
              before: "#{operation.method} #{operation.path}",
              after: nil,
              pointer: model.pointer_of(operation),
              remediation: "The compiled procedure that used #{id} loses its endpoint. Re-map the affected contract method before upgrading, or pin the previous provider version."
            )
          end

          (after.keys - before.keys).sort.each do |id|
            operation = after[id]
            changes << Change.new(
              kind: :operation_added,
              severity: :compatible,
              subject: "operation #{id}",
              before: nil,
              after: "#{operation.method} #{operation.path} (role=#{operation.role})",
              pointer: model.pointer_of(operation),
              remediation: "No action required. Review whether the new operation should be bound to a contract method."
            )
          end

          (before.keys & after.keys).sort.each do |id|
            old = before[id]
            new = after[id]
            if "#{old.method} #{old.path}" != "#{new.method} #{new.path}"
              changes << Change.new(
                kind: :operation_moved,
                severity: :breaking,
                subject: "operation #{id}",
                before: "#{old.method} #{old.path}",
                after: "#{new.method} #{new.path}",
                pointer: model.pointer_of(new),
                remediation: "The request line changed. Re-compile and redeploy; the old route will start returning 404 or 405."
              )
            end
            next if old.role == new.role && old.direction == new.direction

            changes << Change.new(
              kind: :operation_role_changed,
              severity: :risky,
              subject: "operation #{id}",
              before: "#{old.direction}/#{old.role}",
              after: "#{new.direction}/#{new.role}",
              pointer: model.pointer_of(new),
              remediation: "The operation now plays a different part in the flow. Confirm which contract method it lowers into before upgrading."
            )
          end

          changes
        end

        private

        attr_reader :model
      end
    end
  end
end
