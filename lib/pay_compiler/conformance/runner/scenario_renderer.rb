# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Runner
      class ScenarioRenderer
        def initialize(document, lifecycle_checks:, seeded_checks:)
          @document = document
          @lifecycle_checks = lifecycle_checks
          @seeded_checks = seeded_checks
        end

        def render
          emit(<<~RUBY)
            report = Report.new
            mock = #{document.mock_module}::Server.new(host: "127.0.0.1", port: 0, api_key: API_KEY, callback_secret: CALLBACK_SECRET).start
            sink = WebhookSink.new
            Provider.configure(base_url: mock.base_url, api_key: API_KEY, callback_secret: CALLBACK_SECRET)
            ENV[#{ruby("#{context.env_prefix}_CALLBACK_PUBLIC_KEY")}] = mock.callback_public_key if mock.callback_public_key
            control = Provider::HttpClient.new
            service = #{document.service_class}.new

            puts("PayCompiler generated self-consistency regression: #{context.provider_name}")
            puts("  independent provider certification: not_run")
            puts("  provider mock : \#{mock.base_url}")
            puts("  platform sink : \#{sink.url}")
            puts

            begin
          RUBY

          emit_checks
          emit(<<~'RUBY')
            ensure
              sink.stop
              mock.stop
            end

            exit(report.summary ? 0 : 1)
          RUBY
        end

        private

        attr_reader :document, :lifecycle_checks, :seeded_checks

        def context
          document.context
        end

        def registry
          document.registry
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

        def emit_checks
          emit_scope_notes
          if create_operation
            lifecycle_checks.emit_condition_checks
            lifecycle_checks.emit_create_checks
            lifecycle_checks.emit_follow_up_check
            lifecycle_checks.emit_negative_create_checks
            lifecycle_checks.emit_status_checks
            lifecycle_checks.emit_advance_to_success
            lifecycle_checks.emit_callback_checks
            lifecycle_checks.emit_final_status_check
          else
            seeded_checks.render
            lifecycle_checks.emit_invalid_request_check
          end
        end

        def emit_scope_notes
          return if scope_notes.empty?

          scope_notes.each { |text| emit("report.note(#{ruby(text)})", indent: 1) }
          emit("", indent: 1)
        end

        def scope_notes
          @scope_notes ||= create_notes + unsatisfiable_create_notes + status_notes + callback_notes
        end

        def unsatisfiable_create_notes
          fields = unsatisfiable_required_fields
          return [] if fields.empty?

          [
            "create_request cannot satisfy the provider: #{fields.join(', ')} #{fields.one? ? 'is' : 'are'} required by the request schema " \
              "and no platform field maps onto #{fields.one? ? 'it' : 'them'}",
            "see diagnostics.json for FIELD-UNMAPPED-001",
          ]
        end

        def unsatisfiable_required_fields
          return [] unless create_operation

          schema = SpecTools.media_schema(SpecTools.resolve(create_operation.request_schema, registry))
          targets = context.field_mappings.map { |mapping| mapping.target.to_s.split(".").first }
          Array(schema["required"]).map(&:to_s).reject { |name| targets.include?(name) }.sort
        end

        def create_notes
          return [] if create_operation

          [
            "no create operation resolved; lifecycle scenarios not applicable",
            "see diagnostics.json for ROLE-UNRESOLVED-001 (role=create)",
            "check_conditions is compiled from the create request schema, so it has nothing to assert here",
            document.seeded_scenarios? ? "the resource under test is seeded into the provider store instead of created" : unseedable_note,
          ]
        end

        def unseedable_note
          if document.seed_state.nil?
            return "the provider maps no status onto the platform vocabulary, so there is no state to seed a resource in"
          end

          "there is no status route to read a seeded resource back and no callback to deliver one"
        end

        def status_notes
          return [] if status_operation

          [
            "no status operation resolved; polling scenarios not applicable",
            "see diagnostics.json for ROLE-UNRESOLVED-001 (role=status)",
          ]
        end

        def callback_notes
          return [] if context.callback?

          ["the specification declares no inbound callback; process_callback is not exercised"]
        end
      end
    end
  end
end
