# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Harness
      class ConfigurationEmitter
        def initialize(context:, data:, output:)
          @context = context
          @data = data
          @output = output
        end

        def emit
          emit_constants
          output.block(<<~'RUBY')
            module_function

            # Points the generated service at a provider instance. The variable
            # names are the ones the emitted service reads through ENV.fetch.
            def configure(base_url:, api_key: DEFAULT_API_KEY, callback_secret: DEFAULT_CALLBACK_SECRET)
              ENV[ENV_BASE_URL] = base_url.to_s
              host = URI.parse(base_url.to_s).host
              if ["localhost", "127.0.0.1", "::1"].include?(host)
                ENV[ENV_ALLOW_INSECURE_LOOPBACK] = "1"
              else
                ENV.delete(ENV_ALLOW_INSECURE_LOOPBACK)
              end
              ENV_AUTH_VALUES.each { |name| ENV[name] = api_key.to_s }
              ENV[ENV_CALLBACK_SECRET] = callback_secret.to_s
              ENV_CALLBACK_INBOUND_AUTH.each { |name, value| ENV[name] = value }
              ENV_CONFIGURATION_VALUES.each { |name, value| ENV[name] = value }
              base_url
            end

            def with_api_key(value)
              return yield if ENV_AUTH_VALUES.empty?

              previous = ENV_AUTH_VALUES.to_h { |name| [name, ENV[name]] }
              ENV_AUTH_VALUES.each { |name| ENV[name] = value.to_s }
              begin
                yield
              ensure
                previous.each do |name, configured|
                  configured.nil? ? ENV.delete(name) : ENV[name] = configured
                end
              end
            end

            def deep_dup(value)
              case value
              when Hash then value.each_with_object({}) { |(key, item), output| output[key] = deep_dup(item) }
              when Array then value.map { |item| deep_dup(item) }
              when String then value.dup
              else value
              end
            end
          RUBY
        end

        private

        attr_reader :context, :data, :output

        # Same derivation the mock uses to send the credential, so configuring
        # the service and delivering to it cannot drift apart.
        def inbound_auth_environment
          SpecTools.inbound_auth_samples(context).each_with_object({}) do |credential, result|
            credential.fetch("env").each { |role, name| result[name] = credential.fetch("values").fetch(role) }
          end
        end

        def emit_constants
          auth = context.auth
          auth_envs = context.operation_auth_plans.values.flat_map do |authorization|
            authorization.fetch("credentials").map { |credential| credential.fetch("env") }
          end.uniq.sort
          output << "  ENV_BASE_URL = #{output.ruby("#{context.env_prefix}_BASE_URL")}"
          output << "  ENV_ALLOW_INSECURE_LOOPBACK = #{output.ruby("#{context.env_prefix}_ALLOW_INSECURE_LOOPBACK")}"
          output << "  ENV_AUTH_VALUE = #{output.ruby_or_nil(auth["env"])}"
          output << "  ENV_AUTH_VALUES = #{auth_envs.inspect}.freeze"
          output << "  ENV_CALLBACK_SECRET = #{output.ruby("#{context.env_prefix}_CALLBACK_SECRET")}"
          output << "  ENV_CALLBACK_INBOUND_AUTH = #{inbound_auth_environment.inspect}.freeze"
          output << "  DEFAULT_API_KEY = #{output.ruby(SpecTools.default_api_key(context))}"
          output << "  DEFAULT_CALLBACK_SECRET = #{output.ruby(SpecTools.default_callback_secret(context))}"
          # ponytail: a string sample for every configured field; add a schema-derived
          # sample when a provider makes an integer or enum account constant required.
          output << "  ENV_CONFIGURATION_VALUES = #{context.configuration_values.inspect}.freeze"
          output << ""
        end
      end
    end
  end
end
