# frozen_string_literal: true

module PayCompiler
  module Drift
    module ComparatorSupport
      class CallbackComparator
        def initialize(model:)
          @model = model
        end

        def call(baseline:, candidate:)
          before = model.webhook(baseline)
          after = model.webhook(candidate)
          changes = []
          pointer = model.callback_pointer(candidate) || model.callback_pointer(baseline)

          if before[:supported] != after[:supported]
            changes << Change.new(
              kind: :callback_support_changed,
              severity: after[:supported] ? :risky : :breaking,
              subject: "callback surface",
              before: before[:supported] ? "declared" : nil,
              after: after[:supported] ? "declared" : nil,
              pointer: pointer,
              remediation: after[:supported] ? "A new inbound surface appears. Audit it before exposing the endpoint: an unsigned or unlatched callback is the fastest way to lose money." : "The provider stops pushing state. Status must now come from polling alone; confirm the poll interval is short enough for the platform's settlement expectations."
            )
          end

          if signature(before) != signature(after) && before[:supported] && after[:supported]
            changes << Change.new(
              kind: :callback_signature_changed,
              severity: :breaking,
              subject: "callback signature",
              before: signature(before),
              after: signature(after),
              pointer: pointer,
              remediation: "Verification changes. Deploy support for both schemes, switch the provider over, then retire the old one; a single-step switch drops every notification in the gap."
            )
          end

          if before[:supported] && after[:supported] && before[:provider_correlation_key].to_s != after[:provider_correlation_key].to_s
            changes << Change.new(
              kind: :callback_correlation_changed,
              severity: :breaking,
              subject: "callback correlation key",
              before: before[:provider_correlation_key],
              after: after[:provider_correlation_key],
              pointer: pointer,
              remediation: "Notifications now identify the operation by a different field. Persist the new key from the create response before the switch, or callbacks will not match any operation."
            )
          end

          changes
        end

        private

        attr_reader :model

        def signature(mapping)
          [mapping[:signature_header], mapping[:signature_algorithm]].compact.join(" / ")
        end
      end
    end
  end
end
