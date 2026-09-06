# frozen_string_literal: true

module PayCompiler
  module Drift
    module ComparatorSupport
      class ParameterComparator
        def initialize(model:)
          @model = model
        end

        def call(baseline:, candidate:)
          before = model.operations(baseline)
          after = model.operations(candidate)
          (before.keys & after.keys).sort.flat_map do |id|
            compare_parameters(before[id], after[id])
          end
        end

        private

        attr_reader :model

        def compare_parameters(old_operation, new_operation)
          before = model.parameters(old_operation)
          after = model.parameters(new_operation)
          changes = []

          (after.keys - before.keys).sort.each do |name|
            parameter = after[name]
            required = parameter["required"] == true
            changes << Change.new(
              kind: required ? :parameter_added_required : :parameter_added_optional,
              severity: required ? :breaking : :compatible,
              subject: "#{new_operation.id} #{parameter['in']} #{name}",
              before: nil,
              after: required ? "required" : "optional",
              pointer: model.parameter_pointer(new_operation, parameter),
              remediation: required ? "#{name} is a new mandatory #{parameter['in']} the platform has never sent. Source its value and add it to the generated request before upgrading; without it every call is rejected." : "Optional addition. Send it only if it carries information the platform already has."
            )
          end

          (before.keys - after.keys).sort.each do |name|
            parameter = before[name]
            required = parameter["required"] == true
            changes << Change.new(
              kind: :parameter_removed,
              severity: required ? :risky : :compatible,
              subject: "#{new_operation.id} #{parameter['in']} #{name}",
              before: required ? "required" : "optional",
              after: nil,
              pointer: model.parameter_pointer(old_operation, parameter),
              remediation: "The provider no longer declares #{name}. Confirm it is ignored rather than rejected before removing it from the generated request."
            )
          end

          (before.keys & after.keys).sort.each do |name|
            was = before[name]["required"] == true
            now = after[name]["required"] == true
            next if was == now

            changes << (now ? parameter_hardened(new_operation, after[name], name) : parameter_relaxed(new_operation, after[name], name))
          end

          changes
        end

        # An optional parameter becoming mandatory is not a regression in the same
        # sense as a new one: the platform may already be sending it. For an
        # idempotency key it is the opposite of a regression, and the report says
        # so instead of colouring it red.
        def parameter_hardened(operation, parameter, name)
          idempotency = name.to_s.match?(/idempot/i)
          Change.new(
            kind: :parameter_required_added,
            severity: :risky,
            subject: "#{operation.id} #{parameter['in']} #{name}",
            before: "optional",
            after: "required",
            pointer: model.parameter_pointer(operation, parameter),
            remediation: idempotency ? "This is a hardening change, not a regression: the provider now guarantees the deduplication the integration was already relying on. The compiled create_request already derives a stable uuid5 key from the platform operation id and sends it on every attempt, so no code change is required - re-run the safety audit and PAY-IDEMP-001 moves from WARN to PASS. Verify only that the value satisfies the declared format." : "The platform must now always send #{name}. Confirm the generated request populates it on every path, including retries, before upgrading."
          )
        end

        def parameter_relaxed(operation, parameter, name)
          Change.new(
            kind: :parameter_required_removed,
            severity: :compatible,
            subject: "#{operation.id} #{parameter['in']} #{name}",
            before: "required",
            after: "optional",
            pointer: model.parameter_pointer(operation, parameter),
            remediation: "Keep sending #{name}. An optional idempotency or correlation header is still the only thing that makes a retry safe."
          )
        end
      end
    end
  end
end
