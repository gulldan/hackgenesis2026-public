# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Harness
      class BaseServiceEmitter
        def initialize(output, helpers:)
          @output = output
          @helpers = helpers
        end

        # The platform as the case owner describes it: the four-method contract
        # plus the approve/reject helpers that change an operation's status. The
        # helper names come from the target profile, so the harness defines
        # exactly what the generated service calls. No atomic hook is defined
        # here on purpose: the harness exercises the canonical path.
        def emit
          source = <<~'RUBY'
            # The four-method integration contract. Subclasses override any of
            # them; the defaults keep an un-overridden method honest instead of
            # silently succeeding.
            class BaseService
              attr_reader :journal

              def initialize
                @journal = []
                @operation_states = {}
              end

              def check_conditions(operation, request_method = "create")
                return failure(:unprocessable_entity, "operation_missing") if operation.nil?

                success
              end

              def create_request(operation, request_method = "create")
                failure(:not_implemented, "create_request is not implemented for #{self.class}")
              end

              def fetch_status(operation)
                failure(:not_implemented, "fetch_status is not implemented for #{self.class}")
              end

              def process_callback(payload)
                failure(:not_implemented, "process_callback is not implemented for #{self.class}")
              end

              private

              def success(payload = nil)
                Result.succeeded(payload)
              end

              def failure(status, message, details = {})
                Result.failed(status, message, details)
              end

              # The platform's terminal transitions. The generated service calls
              # these when a callback maps onto a final status; the journal
              # records every transition that took effect.
              def approve_operation(provider_operation_id)
                transition(provider_operation_id, "approved")
              end

              def reject_operation(provider_operation_id, reason = nil)
                transition(provider_operation_id, "rejected", reason)
              end

              # A platform helper is idempotent on a terminal state: a repeated or
              # late transition is ignored, never applied a second time.
              def transition(provider_operation_id, status, reason = nil)
                provider_id = provider_operation_id.to_s
                current = @operation_states[provider_id]
                if %w[approved rejected].include?(current)
                  return success(status: current, ignored: "terminal", provider_operation_id: provider_id)
                end

                @operation_states[provider_id] = status
                journal << { event: status, provider_operation_id: provider_id, reason: reason }.compact
                success(status: status, provider_operation_id: provider_id, reason: reason)
              end

              def client
                @client ||= HttpClient.new
              end
            end

          RUBY
          output.block(source.gsub("approve_operation", helpers.fetch("approve")).gsub("reject_operation", helpers.fetch("reject")))
        end

        private

        attr_reader :output, :helpers
      end
    end
  end
end
