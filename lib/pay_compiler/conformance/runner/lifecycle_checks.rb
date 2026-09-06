# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Runner
      class LifecycleChecks
        def initialize(document)
          @document = document
        end

        def emit_condition_checks
          emit(<<~'RUBY', indent: 1)
            operation = Provider::Operation.new
            report.check("check_conditions accepts an operation built from the provider's own example") do
              result = service.check_conditions(operation)
              result.ok? || result.to_s
            end
          RUBY

          return unless context.minimum_amount

          emit(<<~RUBY, indent: 1)

            report.check("check_conditions rejects an amount below the compiled minimum of #{context.minimum_amount}") do
              below = Provider::Operation.new(id: "op_below_minimum", amount: Provider::BELOW_MINIMUM_AMOUNT)
              result = service.check_conditions(below)
              result.failed? && result.message.to_s.include?("amount_too_low") ? true : result.to_s
            end
          RUBY
        end

        def emit_create_checks
          emit(<<~RUBY, indent: 1)

            created = service.create_request(operation)
            report.check("create_request reaches #{create_operation.method} #{create_operation.path} and succeeds") do
              created.ok? || created.to_s
            end
            report.check("the provider state is mapped onto the platform status vocabulary") do
              created.data[:status] == "in_progress" ? true : created.data.inspect
            end
            report.check("create_request captures the provider operation id") do
              created.data[:provider_operation_id].to_s.empty? ? created.data.inspect : true
            end
            operation.provider_operation_id = created.data[:provider_operation_id]
          RUBY

          return unless context.response_amount_path(create_operation)

          emit(<<~'RUBY', indent: 1)
            report.check("the echoed provider amount decodes back to the platform amount") do
              created.data[:amount].to_s == Provider::SAMPLE_AMOUNT.to_s("F") ? true : created.data[:amount].inspect
            end
          RUBY
        end

        def emit_negative_create_checks
          if document.idempotency_supported?
            emit(<<~RUBY, indent: 1)

              report.check("replaying create_request returns the original resource#{document.replay_code ? " (HTTP #{document.replay_code})" : ""} as success") do
                replay = service.create_request(operation)
                replay.ok? && replay.data[:provider_operation_id] == operation.provider_operation_id ? true : replay.to_s
              end
            RUBY
          end

          if context.auth["header"]
            emit(<<~RUBY, indent: 1)

              report.check("an invalid #{context.auth["header"]} is answered with HTTP 401 and mapped to :unauthorized") do
                denied = Provider.with_api_key("not-the-configured-key") do
                  service.create_request(Provider::Operation.new(id: "op_unauthorized"))
                end
                denied.failed? && denied.status.to_s == "unauthorized" ? true : denied.to_s
              end
            RUBY
          end

          emit_invalid_request_check
        end

        def emit_follow_up_check
          return if context.follow_up_steps.empty?

          step = context.follow_up_steps.last
          expected = machine["sequence"][[context.follow_up_steps.length, machine["sequence"].length - 1].min]
          return unless expected

          emit(<<~RUBY, indent: 1)

            report.check("create_request performs the ordered #{step.fetch("method")} #{step.fetch("path")} follow-up") do
              records = control.get("\#{mock.base_url}\#{#{document.mock_module}::RECORDS_PATH}").body["records"]
              state = records.to_a.find { |record| record["id"] == operation.provider_operation_id }.to_h["state"]
              state == #{ruby(expected)} ? true : "provider state is \#{state.inspect}, expected #{expected} after follow-up"
            end
          RUBY
        end

        def emit_invalid_request_check
          operation = document.invalid_request_operation
          return unless operation

          emit(<<~RUBY, indent: 1)

            report.check("#{document.invalid_request_description} is answered with a real HTTP \#{#{document.mock_module}::VALIDATION_CODE}") do
              response = control.#{operation.method.to_s.downcase}("\#{mock.base_url}#{operation.path}", json: INVALID_REQUEST, headers: PROVIDER_HEADERS)
              response.status == #{document.mock_module}::VALIDATION_CODE ? true : "got \#{response.status} \#{response.body.inspect}"
            end
          RUBY
        end

        def emit_status_checks
          return unless status_operation

          emit(<<~RUBY, indent: 1)

            report.check("fetch_status polls #{status_operation.path} and reports the operation as in progress") do
              result = service.fetch_status(operation)
              result.ok? && result.data[:status] == "in_progress" ? true : result.to_s
            end
          RUBY

          intermediate = machine["sequence"][1]
          return unless context.follow_up_steps.empty?
          return if intermediate.nil? || intermediate == machine["success"]

          emit(<<~RUBY, indent: 1)

            report.check("the provider advances #{machine["initial"]} -> #{intermediate} without any sleep") do
              control.post("\#{mock.base_url}\#{#{document.mock_module}::CONTROL_PATH}", json: { "id" => operation.provider_operation_id })
              records = control.get("\#{mock.base_url}\#{#{document.mock_module}::RECORDS_PATH}").body["records"]
              state = records.to_a.find { |record| record["id"] == operation.provider_operation_id }.to_h["state"]
              state == #{ruby(intermediate)} ? true : "provider state is \#{state.inspect}"
            end
            report.check("fetch_status still reports the operation as in progress") do
              result = service.fetch_status(operation)
              result.ok? && result.data[:status] == "in_progress" ? true : result.to_s
            end
          RUBY
        end

        def emit_advance_to_success(identifier: "operation.provider_operation_id", subject: "provider")
          return unless machine["success"]

          notify = context.callback? ? ", \"notify\" => sink.url" : ""
          emit(<<~RUBY, indent: 1)

            advanced = control.post(
              "\#{mock.base_url}\#{#{document.mock_module}::CONTROL_PATH}",
              json: { "id" => #{identifier}, "status" => #{ruby(machine["success"])}#{notify} }
            )
            report.check("the control endpoint moves the #{subject} to its terminal state #{machine["success"]}") do
              advanced.body["state"] == #{ruby(machine["success"])} ? true : advanced.body.inspect
            end
          RUBY
        end

        def emit_callback_checks
          return unless context.callback? && machine["success"]

          emit_delivery_checks

          unless document.callback_drivable?
            emit(<<~RUBY, indent: 1)
              report.check("#{document.callback_drive_blocker}, so process_callback is not exercised here") do
                true
              end
            RUBY
            return
          end

          emit_process_callback_checks
        end

        def emit_final_status_check(subject: "operation")
          return unless status_operation && machine["success"]

          emit(<<~RUBY, indent: 1)

            report.check("fetch_status reconciles the #{subject} to its final approved state") do
              result = service.fetch_status(operation)
              result.ok? && result.data[:status] == "approved" ? true : result.to_s
            end
          RUBY
        end

        private

        attr_reader :document

        def context
          document.context
        end

        def machine
          document.machine
        end

        def create_operation
          document.create_operation
        end

        def status_operation
          document.status_operation
        end

        def emit(text, indent: 0)
          document.emit(text, indent: indent)
        end

        def ruby(value)
          document.ruby(value)
        end

        def emit_delivery_checks
          emit(<<~RUBY, indent: 1)
            delivery = sink.take
            report.check("advancing the provider to #{machine["success"]} delivers a webhook to the platform endpoint") do
              delivery.nil? ? advanced.body.inspect : true
            end
          RUBY

          return unless document.signed_callbacks?

          emit(<<~RUBY, indent: 1)
            report.check("the delivered webhook carries the #{context.signature_header} header") do
              delivery && !delivery.header(#{ruby(context.signature_header)}).to_s.empty? ? true : delivery&.headers.inspect
            end
          RUBY
        end

        def emit_process_callback_checks
          emit(<<~RUBY, indent: 1)
            envelope = delivery && { raw_body: delivery.raw_body, body: JSON.parse(delivery.raw_body), headers: delivery.headers }
            report.check("process_callback #{callback_verification_phrase} and approves the operation") do
              result = service.process_callback(envelope)
              result.ok? && result.data[:status] == "approved" ? true : result.to_s
            end
          RUBY
          emit_inbound_auth_checks

          return unless document.signed_callbacks?

          emit(<<~RUBY, indent: 1)
            report.check("a webhook without a signature header is refused") do
              result = service.process_callback(raw_body: delivery.raw_body, body: JSON.parse(delivery.raw_body), headers: {})
              result.failed? && result.status.to_s == "unauthorized" ? true : result.to_s
            end
            report.check("a webhook with a forged signature is refused") do
              forged = delivery.headers.each_with_object({}) do |(name, value), output|
                output[name] = name.casecmp?(#{ruby(context.signature_header)}) ? "0" * 64 : value
              end
              result = service.process_callback(raw_body: delivery.raw_body, body: JSON.parse(delivery.raw_body), headers: forged)
              result.failed? && result.status.to_s == "unauthorized" ? true : result.to_s
            end
            report.check("a webhook whose body was tampered with after signing is refused") do
              tampered = JSON.generate(JSON.parse(delivery.raw_body).merge("tampered" => true))
              result = service.process_callback(raw_body: tampered, body: JSON.parse(tampered), headers: delivery.headers)
              result.failed? && result.status.to_s == "unauthorized" ? true : result.to_s
            end
          RUBY
        end

        # A credential the handler accepts without checking is the same hole as
        # no credential at all, so the wrong one has to come back unauthorized.
        def emit_inbound_auth_checks
          context.callback_inbound_auth.each do |credential|
            header = credential.fetch("header")
            emit(<<~RUBY, indent: 1)
              report.check("the delivered webhook carries the #{credential.fetch('scheme')} credential in #{header}") do
                delivery && !delivery.header(#{ruby(header)}).to_s.empty? ? true : delivery&.headers.inspect
              end
              report.check("a webhook carrying the wrong #{credential.fetch('scheme')} credential is refused") do
                forged = delivery.headers.each_with_object({}) do |(name, value), output|
                  output[name] = name.casecmp?(#{ruby(header)}) ? #{ruby(wrong_credential(credential))} : value
                end
                result = service.process_callback(raw_body: delivery.raw_body, body: JSON.parse(delivery.raw_body), headers: forged)
                result.failed? && result.status.to_s == "unauthorized" ? true : result.to_s
              end
            RUBY
          end
        end

        def wrong_credential(credential)
          case credential.fetch("scheme")
          when "basic" then "Basic #{['wrong:credential'].pack('m0')}"
          when "bearer" then "Bearer wrong-credential"
          else "wrong-credential"
          end
        end

        def callback_verification_phrase
          if document.signed_callbacks?
            return "verifies the #{context.signature_algorithm} signature over the raw body"
          end

          "reads a delivery the provider declares unsigned"
        end
      end
    end
  end
end
