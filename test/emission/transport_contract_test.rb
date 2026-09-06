# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Emission
    class TransportContractTest < Minitest::Test
      Response = Struct.new(:code, :body, :headers)

      class StreamingResponse
        attr_reader :code, :read_count

        def initialize(code:, chunks:, headers: {})
          @code = code
          @chunks = chunks
          @headers = headers
          @read_count = 0
        end

        def [](name)
          @headers.find { |key, _value| key.to_s.casecmp?(name.to_s) }&.last
        end

        def each_header(&block)
          return @headers.each unless block

          @headers.each(&block)
        end

        def read_body
          @read_count += 1
          @chunks.each { |chunk| yield chunk }
        end
      end

      def test_net_http_uses_all_timeouts_and_disables_automatic_retries
        with_generated_service do |service, context|
          captured = nil
          captured_deadline = nil
          replacement = lambda do |*arguments, **options, &request|
            captured = { arguments: arguments, options: options, request: request }
            :transport_result
          end
          timeout_replacement = lambda do |seconds, exception_class = nil, message = nil, &request|
            captured_deadline = { seconds: seconds, exception_class: exception_class, message: message }
            request.call
          end
          env = {
            "#{context.env_prefix}_OPEN_TIMEOUT" => "7",
            "#{context.env_prefix}_READ_TIMEOUT" => "19",
            "#{context.env_prefix}_WRITE_TIMEOUT" => "11",
            "#{context.env_prefix}_REQUEST_DEADLINE" => "23"
          }

          with_env(env) do
            result = with_timeout(timeout_replacement) do
              with_http_start(replacement) do
                service.send(:start_http, URI("https://api.novapay.example/resource"), auth_role: :create) { :request }
              end
            end

            assert_equal :transport_result, result
            assert_equal ["api.novapay.example", 443], captured.fetch(:arguments)
            assert captured.dig(:options, :use_ssl)
            assert_equal 7, captured.dig(:options, :open_timeout)
            assert_equal 19, captured.dig(:options, :read_timeout)
            assert_equal 11, captured.dig(:options, :write_timeout)
            assert_equal 0, captured.dig(:options, :max_retries)
            refute_nil captured.fetch(:request)
            assert_equal 23, captured_deadline.fetch(:seconds)
            assert_equal service.class.const_get(:TransportError), captured_deadline.fetch(:exception_class)
            assert_equal "provider request deadline exceeded", captured_deadline.fetch(:message)
          end
        end
      end

      def test_invalid_write_timeout_fails_as_configuration_before_network
        with_generated_service do |service, context|
          with_env("#{context.env_prefix}_WRITE_TIMEOUT" => "0") do
            called = false
            replacement = lambda do |*|
              called = true
              raise "network must not be reached"
            end

            error = with_http_start(replacement) do
              assert_raises(service.class.const_get(:ConfigurationError)) do
                service.send(:start_http, URI("https://api.novapay.example/resource"), auth_role: :create) { :request }
              end
            end

            assert_includes error.message, "outside the allowed range"
            refute called
          end
        end
      end

      def test_provider_response_is_streamed_into_a_bounded_immutable_value
        with_generated_service do |service, _context|
          response = StreamingResponse.new(
            code: "201",
            chunks: ["{\"status\":", "\"pending\"}"],
            headers: {
              "Content-Length" => "20",
              "X-Request-ID" => "request-7",
              "X-Correlation-ID" => "x" * 4_097,
              "Set-Cookie" => "session=must-not-be-retained"
            }
          )
          request = Net::HTTP::Get.new(URI("https://api.novapay.example/resource"))
          http = Object.new
          http.define_singleton_method(:request) do |_request, &block|
            block.call(response)
            response
          end

          bounded = service.send(:perform_bounded_http_request, http, request)

          assert_equal "identity", request["Accept-Encoding"]
          assert_equal "201", bounded.code
          assert_equal '{"status":"pending"}', bounded.body
          assert_equal "request-7", bounded["x-request-id"]
          assert_nil bounded["x-correlation-id"]
          assert_nil bounded["set-cookie"]
          assert_equal 1, response.read_count
          assert bounded.frozen?
          assert bounded.body.frozen?
          assert bounded.headers.frozen?
        end
      end

      def test_declared_oversized_provider_response_is_rejected_before_body_read
        with_generated_service do |service, _context|
          limit = service.class.const_get(:MAX_PROVIDER_RESPONSE_BODY_BYTES)
          response = StreamingResponse.new(
            code: "200", chunks: ["ignored"], headers: { "Content-Length" => (limit + 1).to_s }
          )

          error = assert_raises(service.class.const_get(:TransportError)) do
            service.send(:read_bounded_response, response)
          end

          assert_includes error.message, "exceeds"
          assert_equal 0, response.read_count
        end
      end

      def test_streamed_provider_response_cannot_exceed_limit_without_content_length
        with_generated_service do |service, _context|
          limit = service.class.const_get(:MAX_PROVIDER_RESPONSE_BODY_BYTES)
          response = StreamingResponse.new(code: "200", chunks: ["a" * limit, "b"])

          error = assert_raises(service.class.const_get(:TransportError)) do
            service.send(:read_bounded_response, response)
          end

          assert_includes error.message, "exceeds"
          assert_equal 1, response.read_count
        end
      end

      def test_malformed_content_length_fails_closed
        with_generated_service do |service, _context|
          response = StreamingResponse.new(code: "200", chunks: [], headers: { "Content-Length" => "1, 2" })

          error = assert_raises(service.class.const_get(:TransportError)) do
            service.send(:read_bounded_response, response)
          end

          assert_includes error.message, "Content-Length is invalid"
          assert_equal 0, response.read_count
        end
      end

      def test_provider_request_and_correlation_ids_reach_success_result
        with_generated_service do |service, _context|
          service.define_singleton_method(:perform_request) do |*args, **options|
            Response.new(
              "201",
              JSON.generate(
                id: "np-1", external_id: "op_transport", status: "pending",
                amount: 150_000, currency: "RUB"
              ),
              { "x-ReQuEsT-iD" => "req-provider-17", "Correlation-ID" => "corr-provider-4" }
            )
          end

          result = service.create_request(valid_operation)

          assert result.ok?, result.inspect
          assert_equal "req-provider-17", result.data.fetch(:provider_request_id)
          assert_equal "corr-provider-4", result.data.fetch(:provider_correlation_id)
        end
      end

      def test_unknown_outcome_exposes_reconciliation_and_correlation_without_claiming_durability
        with_generated_service do |service, _context|
          calls = 0
          service.define_singleton_method(:perform_request) do |*args, **options|
            calls += 1
            Response.new(
              "500", JSON.generate(error: { code: "internal_error" }),
              { "X-Request-ID" => "x" * 300, "X-Correlation-ID" => "corr-provider-5" }
            )
          end

          result = service.create_request(valid_operation)
          details = result.data

          assert result.failed?
          assert_equal 1, calls
          assert_equal "provider.unknown_outcome", result.message
          assert_equal "op_transport", details.fetch(:platform_operation_id)
          assert_equal "corr-provider-5", details.fetch(:provider_correlation_id)
          assert_equal "string", details.dig(:provider_request_id, :type)
          assert_equal 300, details.dig(:provider_request_id, :bytes)
          refute_includes result.inspect, "x" * 300
          assert_equal "never", details.fetch(:retry_policy)
          assert_equal "reconcile", details.fetch(:reconciliation)
          assert_equal "getPayoutStatus", details.fetch(:reconciliation_operation_id)
          refute details.fetch(:persistent_dispatch_claim)
          refute details.fetch(:at_most_once_guarantee)
          assert_match(/provider may have accepted/, details.fetch(:residual_risk))
        end
      end

      def test_transport_timeout_is_not_retried_and_keeps_platform_correlation
        with_generated_service do |service, _context|
          calls = 0
          service.define_singleton_method(:perform_request) do |*args, **options|
            calls += 1
            raise Timeout::Error, "ambiguous provider outcome"
          end

          result = service.create_request(valid_operation)
          details = result.data

          assert result.failed?
          assert_equal 1, calls
          assert_equal "provider.unknown_outcome", result.message
          assert_equal "op_transport", details.fetch(:platform_operation_id)
          assert_equal "never", details.fetch(:retry_policy)
          refute details.fetch(:persistent_dispatch_claim)
          refute details.fetch(:at_most_once_guarantee)
        end
      end

      def test_pacing_metadata_never_echoes_an_unbounded_provider_header
        with_generated_service do |service, _context|
          assert_equal "120", service.send(:safe_pacing_value, "120")
          assert_equal "Sun, 06 Nov 1994 08:49:37 GMT",
            service.send(:safe_pacing_value, "Sun, 06 Nov 1994 08:49:37 GMT")

          canary = "9" * 129
          sanitized = service.send(:safe_pacing_value, canary)
          assert_equal({ type: "string", bytes: 129, sha256: Digest::SHA256.hexdigest(canary) }, sanitized)
          refute_includes sanitized.inspect, canary
        end
      end

      def test_base_url_origin_is_checked_before_credentials_or_network
        with_generated_service do |service, context|
          called = false
          replacement = lambda do |*|
            called = true
            raise "network must not be reached"
          end
          credential_envs = context.operation_auth_plans.values.flat_map do |authorization|
            authorization.fetch("credentials").map { |credential| credential.fetch("env") }
          end
          credential_envs.each { |name| ENV.delete(name) }

          with_env("#{context.env_prefix}_BASE_URL" => "https://attacker.example") do
            error = with_http_start(replacement) do
              assert_raises(service.class.const_get(:ConfigurationError)) do
                service.send(:perform_request, "GET", "/payouts", auth_role: :create)
              end
            end

            assert_includes error.message, "compiled allowlist"
            refute called
          end
        end
      end

      def test_origin_comparison_uses_effective_port_and_rejects_ambiguous_authorities
        with_generated_service do |service, context|
          accepted = service.send(:build_uri, "/payouts", auth_role: :create)
          assert_equal "https://api.novapay.example/v1/payouts", accepted.to_s

          invalid = [
            "https://api.novapay.example:8443/v1",
            "https://user:password@api.novapay.example/v1",
            "https://api.novapay.example./v1",
            "https://2130706433/v1",
            "https://api.novapay.example/v1#attacker"
          ]
          invalid.each do |base_url|
            with_env("#{context.env_prefix}_BASE_URL" => base_url) do
              assert_raises(service.class.const_get(:ConfigurationError), base_url) do
                service.send(:build_uri, "/payouts", auth_role: :create)
              end
            end
          end

          with_env("#{context.env_prefix}_BASE_URL" => "https://API.NOVAPAY.EXAMPLE:443/v1") do
            assert_equal "api.novapay.example", service.send(:build_uri, "/payouts").host.downcase
          end
        end
      end

      private

      def valid_operation
        {
          amount: BigDecimal("1500"), currency: "RUB", id: "op_transport",
          payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
        }
      end

      def with_generated_service
        context = Context.new(EmissionFixture.production_compilation)
        Dir.mktmpdir("paycompiler-transport") do |directory|
          service_path = File.join(directory, context.service_filename)
          File.write(service_path, RubyServiceRenderer.new(context).render.content)
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
          Object.const_set(:Provider, Module.new)
          Provider.const_set(:BaseService, Class.new(EmissionContractBaseService))
          load service_path
          with_env(runtime_environment(context)) do
            yield Provider.const_get("#{context.provider_class}Service").new, context
          end
        ensure
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
        end
      end

      def runtime_environment(context)
        values = { "#{context.env_prefix}_BASE_URL" => "https://api.novapay.example/v1" }
        context.operation_auth_plans.each_value do |authorization|
          authorization.fetch("credentials").each do |credential|
            values[credential.fetch("env")] = "test-provider-credential"
          end
        end
        values
      end

      def with_env(values)
        saved = values.keys.to_h { |name| [name, ENV.fetch(name, nil)] }
        values.each { |name, value| ENV[name] = value }
        yield
      ensure
        saved.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
      end

      def with_http_start(replacement)
        with_replaced_singleton_method(Net::HTTP, :start, replacement) { yield }
      end

      def with_timeout(replacement)
        with_replaced_singleton_method(Timeout, :timeout, replacement) { yield }
      end

      def with_replaced_singleton_method(owner, name, replacement)
        singleton = owner.singleton_class
        original = owner.method(name)
        singleton.send(:remove_method, name)
        owner.define_singleton_method(name, replacement)
        yield
      ensure
        if singleton
          singleton.send(:remove_method, name) if singleton.public_method_defined?(name, false)
          owner.define_singleton_method(name, original)
        end
      end
    end
  end
end
