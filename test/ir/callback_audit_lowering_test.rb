# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module IR
    class CallbackAuditLoweringTest < Minitest::Test
      include IRTestSupport

      def test_documented_callback_money_and_audit_evidence_reach_atomic_transition
        callback = lowered(:fintrail).procedure(:process_callback)
        instructions = callback.instructions.to_h { |instruction| [instruction.result, instruction] }
        transition = callback.instructions.find { |instruction| instruction.opcode == :atomic_transition }

        assert_equal "data.attributes.amount", instructions.fetch("%callback_amount").arguments.fetch(:path)
        assert_equal "data.attributes.currency", instructions.fetch("%callback_currency").arguments.fetch(:path)
        assert_equal "occurred_at", instructions.fetch("%callback_event_timestamp").arguments.fetch(:path)
        assert_equal "%callback_amount", transition.arguments.fetch(:provider_amount)
        assert_equal "%callback_currency", transition.arguments.fetch(:provider_currency)
        body_size = instructions.fetch("%callback_body_bytes")
        assert_equal :byte_size, body_size.opcode
        assert_equal({ input: "payload.raw_body" }, body_size.arguments)
        assert_equal Domain::Types::INTEGER, body_size.type
        agreement = callback.instructions.find { |instruction| instruction.opcode == :assert_event_status_agreement }
        assert_equal agreement.arguments.fetch(:allowed_events).sort, agreement.arguments.fetch(:table).keys.sort
        assert_equal(
          {
            delivery_id: "%delivery_id",
            event_id: "%callback_event_id",
            event: "%provider_event",
            event_timestamp: "%callback_event_timestamp",
            body_bytes: "%callback_body_bytes",
            body_sha256: "%callback_body_sha256",
            signature: {
              header: "Fintrail-Signature",
              algorithm: "jws-rs256",
              encoding: "jws_compact"
            }
          },
          transition.arguments.fetch(:audit)
        )
      end

      def test_undocumented_callback_money_is_absent_from_mir_transition
        callback = lowered(:novapay).procedure(:process_callback)
        transition = callback.instructions.find { |instruction| instruction.opcode == :atomic_transition }

        refute callback.instructions.any? { |instruction| instruction.result == "%callback_amount" }
        refute callback.instructions.any? { |instruction| instruction.result == "%callback_currency" }
        refute transition.arguments.key?(:provider_amount)
        refute transition.arguments.key?(:provider_currency)
        assert_nil transition.arguments.dig(:audit, :event_id),
          "a body digest used for deduplication must not be labelled as a provider event id"
        refute transition.arguments.fetch(:audit).key?(:raw_body)
        assert_equal "%callback_body_bytes", transition.arguments.dig(:audit, :body_bytes)
        assert_equal "%delivery_id", transition.arguments.dig(:audit, :body_sha256)
      end
    end
  end
end
