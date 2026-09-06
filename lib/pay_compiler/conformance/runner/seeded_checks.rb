# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Runner
      class SeededChecks
        def initialize(document, lifecycle_checks:)
          @document = document
          @lifecycle_checks = lifecycle_checks
        end

        def render
          return unless document.seeded_scenarios?

          emit_seed
          emit_seeded_status_checks
          emit_seeded_negative_checks
          lifecycle_checks.emit_advance_to_success(identifier: "SEEDED_OPERATION_ID", subject: "seeded resource")
          lifecycle_checks.emit_callback_checks
          lifecycle_checks.emit_final_status_check(subject: "seeded resource")
        end

        private

        attr_reader :document, :lifecycle_checks

        def context
          document.context
        end

        def writer
          document.writer
        end

        def machine
          document.machine
        end

        def status_operation
          document.status_operation
        end

        def ruby(value)
          document.ruby(value)
        end

        def emit(text, indent: 0)
          document.emit(text, indent: indent)
        end

        def emit_seed
          writer << "  operation = Provider::Operation.new(provider_operation_id: SEEDED_OPERATION_ID)"
          writer << "  seed_payload = { \"id\" => SEEDED_OPERATION_ID, \"state\" => #{ruby(document.seed_state)} }"
          if context.response_amount_path(status_operation)
            writer << "  seed_amount = service.send(:encode_money, operation.amount, operation)"
            unless document.response_amount_is_object?
              value_field = context.money_object_fields.fetch("value")
              writer << "  seed_amount = seed_amount[#{ruby(value_field)}] if seed_amount.is_a?(Hash)"
            end
            writer << "  seed_payload[\"amount\"] = seed_amount"
          end
          if context.response_currency_path(status_operation)
            writer << "  seed_payload[\"currency\"] = operation.currency"
          end
          if context.response_platform_id_path(status_operation)
            writer << "  seed_payload[\"platform_operation_id\"] = operation.id"
          end
          emit(<<~RUBY, indent: 1)
            seeded = control.post(
              "\#{mock.base_url}\#{#{document.mock_module}::SEED_PATH}",
              json: seed_payload
            )
            report.check("the provider is seeded with a resource in state #{document.seed_state} without any create call") do
              seeded.body["id"] == SEEDED_OPERATION_ID && seeded.body["state"] == #{ruby(document.seed_state)} ? true : seeded.body.inspect
            end
          RUBY
        end

        def emit_seeded_status_checks
          return unless status_operation

          emit(<<~RUBY, indent: 1)

            report.check("fetch_status polls #{status_operation.path} and decodes the seeded resource") do
              result = service.fetch_status(operation)
              result.ok? ? true : result.to_s
            end
            report.check("the provider state #{document.seed_state} is mapped onto the platform status #{document.seed_platform_status}") do
              records = control.get("\#{mock.base_url}\#{#{document.mock_module}::RECORDS_PATH}").body["records"]
              state = records.to_a.find { |record| record["id"] == SEEDED_OPERATION_ID }.to_h["state"]
              result = service.fetch_status(operation)
              state == #{ruby(document.seed_state)} && result.data[:status] == #{ruby(document.seed_platform_status)} ? true : "provider \#{state.inspect} became \#{result.data[:status].inspect}"
            end
          RUBY
        end

        def emit_seeded_negative_checks
          return unless status_operation

          if context.auth["header"]
            emit(<<~RUBY, indent: 1)

              report.check("an invalid #{context.auth["header"]} is answered with HTTP 401 and mapped to :unauthorized") do
                denied = Provider.with_api_key("not-the-configured-key") { service.fetch_status(operation) }
                denied.failed? && denied.status.to_s == "unauthorized" ? true : denied.to_s
              end
            RUBY
          end

          emit(<<~RUBY, indent: 1)

            report.check("fetch_status for an identifier the provider never issued is refused, not reported as a payment") do
              missing = service.fetch_status(Provider::Operation.new(provider_operation_id: UNKNOWN_OPERATION_ID))
              missing.failed? ? true : missing.to_s
            end
          RUBY
        end
      end
    end
  end
end
