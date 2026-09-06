# frozen_string_literal: true

require "open3"
require "psych"
require "rbconfig"
require "tmpdir"
require_relative "../conformance/test_helper"

module PayCompiler
  module Emission
    class MultistepFlowTest < Minitest::Test
      def test_steppepay_create_executes_confirm_and_leaves_the_provider_in_flight
        context = steppepay_context
        source = RubyServiceRenderer.new(context).render.content

        assert_match(/"path"\s*=>\s*"\/transfers\/\{transfer_id\}\/confirm"/, source)
        assert_includes source, 'auth_role: step.fetch("operation_id")'
        refute_match(/FOLLOW_UP_STEPS\.each.*with_reauthentication/m, source)
        assert_nil context.idempotency_header
        refute_includes source, '"false" => deterministic_idempotency_key'
        refute_includes source, '"Idempotency-Key"'
        assert_includes source, "max_retries: 0"

        Dir.mktmpdir("paycompiler-steppe-flow") do |directory|
          conformance = File.join(directory, "conformance")
          Dir.mkdir(conformance)
          File.write(File.join(directory, context.service_filename), source)
          File.write(File.join(conformance, "platform_contract.rb"), Conformance::HarnessRenderer.new(context).render)
          File.write(File.join(conformance, "mock_provider.rb"), Conformance::MockServerRenderer.new(context).render)
          File.write(File.join(conformance, "run.rb"), Conformance::RunnerRenderer.new(context).render)

          stdout, stderr, status = Open3.capture3(
            { "STEPPEPAY_ALLOW_INSECURE_LOOPBACK" => "1" },
            RbConfig.ruby, "run.rb", chdir: conformance
          )

          assert status.success?, "run.rb exited #{status.exitstatus}\n#{stdout}\n#{stderr}"
          assert_includes stdout, "create_request performs the ordered POST /transfers/{transfer_id}/confirm follow-up"
          assert_match(/\d+ checks, 0 failures/, stdout)
        end
      end

      def test_follow_up_timeout_is_not_retried_and_preserves_reconciliation_metadata
        context = steppepay_context
        source = RubyServiceRenderer.new(context).render.content

        Dir.mktmpdir("paycompiler-steppe-timeout") do |directory|
          conformance = File.join(directory, "conformance")
          Dir.mkdir(conformance)
          File.write(File.join(directory, context.service_filename), source)
          File.write(File.join(conformance, "platform_contract.rb"), Conformance::HarnessRenderer.new(context).render)
          File.write(File.join(directory, "timeout_check.rb"), timeout_driver(context))

          stdout, stderr, status = Open3.capture3(RbConfig.ruby, "timeout_check.rb", chdir: directory)

          assert status.success?, "timeout_check.rb exited #{status.exitstatus}\n#{stdout}\n#{stderr}"
          assert_includes stdout, "unknown outcome preserved without retry"
          assert_includes stdout, "provider pacing metadata preserved"
        end
      end

      def test_accepted_but_uninterpretable_multistep_responses_never_look_definitive
        context = steppepay_context
        source = RubyServiceRenderer.new(context).render.content

        Dir.mktmpdir("paycompiler-steppe-responses") do |directory|
          conformance = File.join(directory, "conformance")
          Dir.mkdir(conformance)
          File.write(File.join(directory, context.service_filename), source)
          File.write(File.join(conformance, "platform_contract.rb"), Conformance::HarnessRenderer.new(context).render)
          File.write(File.join(directory, "response_contract_check.rb"), response_contract_driver(context))

          stdout, stderr, status = Open3.capture3(RbConfig.ruby, "response_contract_check.rb", chdir: directory)

          assert status.success?, "response_contract_check.rb exited #{status.exitstatus}\n#{stdout}\n#{stderr}"
          assert_includes stdout, "create response validated before confirm"
          assert_includes stdout, "follow-up ambiguity preserved"
          assert_includes stdout, "explicit follow-up rejection stayed definitive"
        end
      end

      # D4 on the multi-step create path. POST /transfers 200 declares no
      # required properties, so a body that names only the transfer and its
      # state is legal and must still be confirmed.
      def test_optional_create_response_fields_do_not_block_the_confirm
        assert_short_create_bodies_reach_the_confirm(steppepay_context)
      end

      # The same rule for the echoed platform reference: a create response that
      # merely *may* carry order_id must not be treated as one that must.
      def test_an_optional_echoed_platform_reference_does_not_block_the_confirm
        document = steppepay_document
        document.dig(
          "paths", "/transfers", "post", "responses", "200", "content", "application/json", "schema", "properties"
        )["order_id"] = { "type" => "string" }

        with_steppepay_context_for(document) do |context|
          source = RubyServiceRenderer.new(context).render.content

          assert_includes source, 'CREATE_PLATFORM_ID_PATH = "order_id"'
          assert_includes source, "CREATE_REQUIRE_PLATFORM_ID = false"
          assert_short_create_bodies_reach_the_confirm(context)
        end
      end

      def test_multistep_idempotency_keys_are_stable_and_scoped_to_each_operation
        with_steppepay_idempotency_context do |context|
          source = RubyServiceRenderer.new(context).render.content
          Dir.mktmpdir("paycompiler-steppe-idempotency") do |directory|
            conformance = File.join(directory, "conformance")
            Dir.mkdir(conformance)
            File.write(File.join(directory, context.service_filename), source)
            File.write(File.join(conformance, "platform_contract.rb"), Conformance::HarnessRenderer.new(context).render)
            File.write(File.join(directory, "idempotency_check.rb"), idempotency_driver(context))

            stdout, stderr, status = Open3.capture3(RbConfig.ruby, "idempotency_check.rb", chdir: directory)

            assert status.success?, "idempotency_check.rb exited #{status.exitstatus}\n#{stdout}\n#{stderr}"
            assert_includes stdout, "operation-scoped idempotency keys are stable"
          end
        end
      end

      private

      def steppepay_context(source_path = File.join(ConformanceFixture::ROOT, "docs/specs/steppepay.yaml"))
        ingestion = Ingestion::Loader.call(source_path)
        hir = Analysis::Analyzer.new(
          document: ingestion.document, source_path: source_path, provider_name: "steppepay"
        ).call
        profile = ConformanceFixture.profile_for("steppepay")
        mir = IR::Lowerer.new(hir, profile: profile).call
        compilation = Compilation.new(
          provider_name: "steppepay", source_path: source_path, spec_digest: ingestion.source_digest,
          profile: profile, hir: hir, mir: mir, operations: hir.operations, mappings: hir.mappings,
          diagnostics: hir.diagnostics, provenance: hir.provenance
        )
        Context.new(compilation)
      end

      def steppepay_document
        Psych.safe_load(File.binread(File.join(ConformanceFixture::ROOT, "docs/specs/steppepay.yaml")), aliases: false)
      end

      def with_steppepay_context_for(document)
        Dir.mktmpdir("paycompiler-steppe-spec") do |directory|
          synthetic_path = File.join(directory, "steppepay.yaml")
          File.binwrite(synthetic_path, Psych.dump(document))
          yield steppepay_context(synthetic_path)
        end
      end

      def with_steppepay_idempotency_context(&block)
        document = steppepay_document
        [
          document.dig("paths", "/transfers", "post"),
          document.dig("paths", "/transfers/{transfer_id}/confirm", "post")
        ].each do |operation|
          operation.fetch("parameters") << {
            "name" => "Idempotency-Key", "in" => "header", "required" => true,
            "schema" => { "type" => "string" }
          }
        end

        with_steppepay_context_for(document, &block)
      end

      def assert_short_create_bodies_reach_the_confirm(context)
        source = RubyServiceRenderer.new(context).render.content

        Dir.mktmpdir("paycompiler-steppe-optional") do |directory|
          conformance = File.join(directory, "conformance")
          Dir.mkdir(conformance)
          File.write(File.join(directory, context.service_filename), source)
          File.write(File.join(conformance, "platform_contract.rb"), Conformance::HarnessRenderer.new(context).render)
          File.write(File.join(directory, "optional_fields_check.rb"), optional_fields_driver(context))

          stdout, stderr, status = Open3.capture3(RbConfig.ruby, "optional_fields_check.rb", chdir: directory)

          assert status.success?, "optional_fields_check.rb exited #{status.exitstatus}\n#{stdout}\n#{stderr}"
          assert_includes stdout, "optional create fields did not block the confirm"
        end
      end

      def optional_fields_driver(context)
        <<~RUBY
          require_relative "conformance/platform_contract"
          require_relative #{context.service_filename.inspect}

          class OptionalFieldsSteppeService < Provider::#{context.provider_class}Service
            Response = Struct.new(:code, :body, :headers)
            attr_reader :calls

            def initialize(responses)
              @responses = responses
              @calls = []
            end

            def perform_request(method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil)
              @calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
              @responses.fetch(@calls.length - 1)
            end
          end

          response = OptionalFieldsSteppeService::Response
          confirm = response.new("200", JSON.generate(transfer_id: "TR-1", state: 1), {})
          short_creates = [
            { transfer_id: "TR-1", state: 0 },
            { transfer_id: "TR-1", state: 0, amount: 25000 },
            { transfer_id: "TR-1", state: 0, currency: "KZT" }
          ]
          short_creates.each do |body|
            service = OptionalFieldsSteppeService.new([
              response.new("200", JSON.generate(body), {}), confirm
            ])
            result = service.create_request(Provider::Operation.new)
            raise [body, result].inspect unless result[:ok]
            raise [body, service.calls].inspect unless service.calls.length == 2
            raise [body, service.calls].inspect unless service.calls.last.fetch(:path) == "/transfers/TR-1/confirm"
            # The multistep create owes the platform the same payload the
            # single-step one does: provider_operation_key = payload.dig(:result, :id).
            raise [body, result].inspect unless result[:data].dig(:result, :id) == "TR-1"
          end
          puts "optional create fields did not block the confirm"
        RUBY
      end

      def timeout_driver(context)
        <<~RUBY
          require "timeout"
          require_relative "conformance/platform_contract"
          require_relative #{context.service_filename.inspect}

          class TimeoutSteppeService < Provider::#{context.provider_class}Service
            Response = Struct.new(:code, :body, :headers)
            attr_reader :calls

            def initialize
              @calls = []
            end

            def emit_failure(category, message, details = {})
              { ok: false, error: category.to_s, message: message, details: details }
            end

            def perform_request(method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil)
              @calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
              return Response.new("200", JSON.generate(transfer_id: "TR-1", state: 0, amount: 25000, currency: "KZT"), {}) if @calls.one?

              raise Timeout::Error, "provider answer was lost"
            end
          end

          steps = Provider::#{context.provider_class}Service::FOLLOW_UP_STEPS
          raise "mutable follow-up constants" unless steps.frozen? && steps.first.frozen? && steps.first.fetch("path_bindings").frozen?

          service = TimeoutSteppeService.new
          result = service.create_request(Provider::Operation.new)
          raise result.inspect unless result[:message] == "provider.unknown_outcome"
          raise service.calls.inspect unless service.calls.length == 2
          raise result.inspect unless result.dig(:details, :retry_policy) == "never"
          raise result.inspect unless result.dig(:details, :reconciliation) == "reconcile"
          raise result.inspect unless result.dig(:details, :provider_operation_id) == "TR-1"
          puts "unknown outcome preserved without retry"

          response = TimeoutSteppeService::Response.new(
            "429", "not-json", { "rEtRy-AfTeR" => "7", "x-RATELIMIT-reset" => "42" }
          )
          paced = service.send(
            :provider_http_failure, response, [200],
            response_actions: { "429" => "backoff" }, operation_id: "confirm_transfer"
          )
          raise paced.inspect unless paced[:message] == "provider.backoff"
          raise paced.inspect unless paced.dig(:details, :retry_after) == "7"
          raise paced.inspect unless paced.dig(:details, :rate_limit_reset) == "42"
          puts "provider pacing metadata preserved"
        RUBY
      end

      def response_contract_driver(context)
        <<~RUBY
          require_relative "conformance/platform_contract"
          require_relative #{context.service_filename.inspect}

          class ResponseContractSteppeService < Provider::#{context.provider_class}Service
            Response = Struct.new(:code, :body, :headers)
            attr_reader :calls

            def initialize(responses)
              @responses = responses
              @calls = []
            end

            def emit_failure(category, message, details = {})
              { ok: false, error: category.to_s, message: message, details: details }
            end

            def perform_request(method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil)
              @calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
              @responses.fetch(@calls.length - 1)
            end
          end

          response = ResponseContractSteppeService::Response
          valid_create = response.new(
            "200", JSON.generate(transfer_id: "TR-1", state: 0, amount: 25000, currency: "KZT"), {}
          )
          valid_confirm = response.new("200", JSON.generate(transfer_id: "TR-1", state: 1), {})
          invalid_creates = [
            { state: 0, amount: 25000, currency: "KZT" },
            { transfer_id: "TR-1", state: 0, amount: 25001, currency: "KZT" },
            { transfer_id: "TR-1", state: 0, amount: 25000, currency: "UZS" }
          ]
          invalid_creates.each do |body|
            service = ResponseContractSteppeService.new([
              response.new("200", JSON.generate(body), {}), valid_confirm
            ])
            result = service.create_request(Provider::Operation.new)
            raise result.inspect unless result[:message] == "provider.unknown_outcome"
            raise service.calls.inspect unless service.calls.length == 1
            raise result.inspect unless result.dig(:details, :retry_policy) == "never"
            raise result.inspect unless result.dig(:details, :reconciliation) == "reconcile"
          end
          puts "create response validated before confirm"

          ambiguous_follow_ups = [
            response.new("200", "{", {}),
            response.new("200", JSON.generate(transfer_id: "TR-1", state: 99), {})
          ]
          ambiguous_follow_ups.each do |follow_up|
            service = ResponseContractSteppeService.new([valid_create, follow_up])
            result = service.create_request(Provider::Operation.new)
            raise result.inspect unless result[:message] == "provider.unknown_outcome"
            raise service.calls.inspect unless service.calls.length == 2
            raise result.inspect unless result.dig(:details, :operation_id) ==
              Provider::#{context.provider_class}Service::FOLLOW_UP_STEPS.first.fetch("operation_id")
            raise result.inspect unless result.dig(:details, :provider_operation_id) == "TR-1"
          end
          puts "follow-up ambiguity preserved"

          rejected = response.new("409", JSON.generate(code: 1001, text: "wrong state"), {})
          service = ResponseContractSteppeService.new([valid_create, rejected])
          result = service.create_request(Provider::Operation.new)
          raise result.inspect if result[:message] == "provider.unknown_outcome"
          raise result.inspect unless result[:message] == "provider.conflict"
          raise service.calls.inspect unless service.calls.length == 2
          puts "explicit follow-up rejection stayed definitive"
        RUBY
      end

      def idempotency_driver(context)
        <<~RUBY
          require_relative "conformance/platform_contract"
          require_relative #{context.service_filename.inspect}

          class IdempotencySteppeService < Provider::#{context.provider_class}Service
            Response = Struct.new(:code, :body, :headers)
            attr_reader :calls

            def initialize
              @calls = []
            end

            def perform_request(method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil)
              @calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
              body = if @calls.length.odd?
                       { transfer_id: "TR-1", state: 0, amount: 25000, currency: "KZT" }
                     else
                       { transfer_id: "TR-1", state: 1 }
                     end
              Response.new("200", JSON.generate(body), {})
            end
          end

          service = IdempotencySteppeService.new
          operation = Provider::Operation.new
          2.times do
            result = service.create_request(operation)
            raise result.inspect unless result[:ok]
          end
          keys = service.calls.map { |call| call.fetch(:headers).fetch("Idempotency-Key") }
          raise keys.inspect unless keys[0] == keys[2]
          raise keys.inspect unless keys[1] == keys[3]
          raise keys.inspect if keys[0] == keys[1]
          puts "operation-scoped idempotency keys are stable"
        RUBY
      end
    end
  end
end
