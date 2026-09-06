# frozen_string_literal: true

require "psych"
require_relative "test_helper"
require_relative "../support/target_profile_fixture"

module PayCompiler
  module Emission
    # Transport credentials on an inbound callback are a security boundary, so
    # the check that matters is not "did the emitter write the branch" but "does
    # the generated service accept the right credential and refuse the wrong
    # one". The service is loaded and called, exactly as a platform would.
    class CallbackInboundAuthTest < Minitest::Test
      ROOT = File.expand_path("../..", __dir__)
      SPEC = File.join(ROOT, "docs/specs/tollgate.yaml")
      PROFILE = TargetProfileFixture.for_currency("EUR")
      SIGNATURE_HEADER = "X-Tollgate-Signature"
      SECRET_ENV = "TOLLGATE_CALLBACK_SECRET"

      SCHEMES = {
        "basic" => {
          definition: { "type" => "http", "scheme" => "basic" },
          header: "Authorization",
          environment: {
            "TOLLGATE_CALLBACK_BASIC_USERNAME" => "onboarded-user",
            "TOLLGATE_CALLBACK_BASIC_PASSWORD" => "onboarded-password"
          },
          correct: "Basic #{["onboarded-user:onboarded-password"].pack('m0')}",
          wrong: "Basic #{['onboarded-user:guessed'].pack('m0')}"
        },
        "bearer" => {
          definition: { "type" => "http", "scheme" => "bearer" },
          header: "Authorization",
          environment: { "TOLLGATE_CALLBACK_BEARER_TOKEN" => "onboarded-token" },
          correct: "Bearer onboarded-token",
          wrong: "Bearer guessed-token"
        },
        "api_key" => {
          definition: { "type" => "apiKey", "in" => "header", "name" => "X-Tollgate-Callback-Key" },
          header: "X-Tollgate-Callback-Key",
          environment: { "TOLLGATE_CALLBACK_API_KEY" => "onboarded-key" },
          correct: "onboarded-key",
          wrong: "guessed-key"
        }
      }.freeze

      def test_each_declared_inbound_scheme_is_verified_by_the_generated_service
        SCHEMES.each do |scheme, contract|
          with_generated_service(scheme) do |service|
            with_environment(contract.fetch(:environment).merge(SECRET_ENV => "callback-secret")) do
              body = { "notification_id" => "ntf_1", "id" => "dsb_1", "state" => "settled" }

              accepted = service.process_callback(envelope(body, contract.fetch(:header), contract.fetch(:correct)))
              refute_predicate accepted, :failed?, "#{scheme}: #{accepted}"
              assert_equal "approved", accepted.data[:status]

              refused = service.process_callback(envelope(body, contract.fetch(:header), contract.fetch(:wrong)))
              assert_predicate refused, :failed?
              assert_equal "unauthorized", refused.status.to_s
              assert_equal "provider.callback_credential_invalid", refused.message

              absent = service.process_callback(envelope(body, contract.fetch(:header), nil))
              assert_predicate absent, :failed?
              assert_equal "unauthorized", absent.status.to_s
              assert_equal "provider.callback_credential_missing", absent.message
            end
          end
        end
      end

      # An operator who never set the variable has made a configuration mistake.
      # Reporting that as `unauthorized` would send them hunting a forged
      # notification that does not exist.
      def test_an_unset_credential_variable_is_a_platform_fault_not_a_rejection
        with_generated_service("basic") do |service|
          with_environment(SECRET_ENV => "callback-secret") do
            body = { "notification_id" => "ntf_1", "id" => "dsb_1", "state" => "settled" }
            result = service.process_callback(envelope(body, "Authorization", "Basic anything"))

            assert_predicate result, :failed?
            assert_equal "internal_server_error", result.status.to_s
            assert_includes result.data[:detail].to_s, "TOLLGATE_CALLBACK_BASIC_USERNAME"
          end
        end
      end

      private

      def envelope(body, header, credential)
        raw_body = JSON.generate(body)
        digest = OpenSSL::HMAC.hexdigest("SHA256", ENV.fetch(SECRET_ENV), raw_body)
        headers = { SIGNATURE_HEADER => digest }
        headers[header] = credential if credential
        { raw_body: raw_body, body: body, headers: headers }
      end

      def with_environment(values)
        previous = values.keys.to_h { |name| [name, ENV[name]] }
        values.each { |name, value| ENV[name] = value }
        yield
      ensure
        previous.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
      end

      def with_generated_service(scheme)
        document = Psych.safe_load_file(SPEC, aliases: false)
        document.dig("components", "securitySchemes")["CallbackBasic"] = SCHEMES.fetch(scheme).fetch(:definition)
        Dir.mktmpdir("paycompiler-inbound-auth") do |directory|
          spec_path = File.join(directory, "provider.yaml")
          File.binwrite(spec_path, Psych.dump(document))
          result = Application::CompileSpecification.new.call(
            spec_path: spec_path, provider_name: "tollgate", profile: PROFILE
          )
          raise "#{scheme} failed to compile: #{result.diagnostics.join("\n")}" unless result.compilation

          context = Context.new(result.compilation, strict_mir: true)
          service_path = File.join(directory, context.service_filename)
          File.write(service_path, RubyServiceRenderer.new(context).render.content)
          File.write(File.join(directory, "platform_contract.rb"), Conformance::HarnessRenderer.new(context).render)
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
          load File.join(directory, "platform_contract.rb")
          load service_path
          yield Provider.const_get("#{context.provider_class}Service").new
        ensure
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
        end
      end
    end
  end
end
