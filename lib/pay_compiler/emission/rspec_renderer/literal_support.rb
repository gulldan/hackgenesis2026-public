# frozen_string_literal: true

module PayCompiler
  module Emission
    class RSpecLiteralSupport
      HMAC_SHA256 = RSpecRenderer::HMAC_SHA256
      LINE_BUDGET = RSpecRenderer::LINE_BUDGET

      def initialize(context)
        @context = context
      end

      def prefix
        context.provider_class
      end

      def constant(suffix)
        "#{context.env_prefix}_#{suffix}"
      end

      def service_filename
        context.service_filename
      end

      def service_require
        service_filename.delete_suffix(".rb")
      end

      def callback_secret_env
        "#{context.env_prefix}_CALLBACK_SECRET"
      end

      def callback_public_key_env
        "#{context.env_prefix}_CALLBACK_PUBLIC_KEY"
      end

      def signature_header
        @signature_header ||= context.callback? ? context.signature_header : nil
      end

      def signature_algorithm
        context.signature_algorithm
      end

      def hmac_sha256?
        signature_algorithm.to_s.downcase.match?(HMAC_SHA256)
      end

      def jws_rs256?
        signature_algorithm.to_s.downcase == "jws-rs256"
      end

      def spec_env
        env = { "#{context.env_prefix}_BASE_URL" => "https://#{context.provider_slug}.invalid" }
        context.operation_auth_plans.each_value do |authorization|
          authorization.fetch("credentials").each do |credential|
            env[credential.fetch("env")] = "test-#{context.provider_slug}-credential"
          end
        end
        env[callback_secret_env] = "test-#{context.provider_slug}-callback-secret" if context.callback?
        context.callback_inbound_auth.each do |credential|
          credential.fetch("env").each { |role, name| env[name] = "test-#{context.provider_slug}-callback-#{role}" }
        end
        env[callback_public_key_env] = nil if jws_rs256?
        env.merge(context.configuration_values)
      end

      def rb(value)
        value.nil? ? "nil" : Support.ruby_string(value)
      end

      # Ruby literal for fixture data, wrapped when a single line would run long.
      def literal(value, indent = 0)
        return "BigDecimal(#{rb(value.to_s('F'))})" if value.is_a?(BigDecimal)

        canonical = canonical_literal(value)
        inline = inline_literal(canonical)
        return inline if inline.length + indent <= LINE_BUDGET

        case canonical
        when Hash
          pad = " " * (indent + 2)
          body = canonical.map { |key, item| "#{pad}#{inline_literal(key)} => #{literal(item, indent + 2)}" }
          "{\n#{body.join(",\n")}\n#{' ' * indent}}"
        when Array
          pad = " " * (indent + 2)
          body = canonical.map { |item| "#{pad}#{literal(item, indent + 2)}" }
          "[\n#{body.join(",\n")}\n#{' ' * indent}]"
        else
          inline
        end
      end

      # Sorts hash keys for byte-for-byte determinism while keeping BigDecimal
      # amounts intact, since they render as `BigDecimal("...")`, not as strings.
      def canonical_literal(value)
        case value
        when Hash
          value.keys.sort_by(&:to_s).to_h { |key| [key.to_s, canonical_literal(value[key])] }
        when Array then value.map { |item| canonical_literal(item) }
        when BigDecimal, String, Integer, Float, NilClass, TrueClass, FalseClass then value
        when Symbol then value.to_s
        else canonical_literal(Support.plain(value))
        end
      end

      def inline_literal(value)
        case value
        when Hash
          return "{}" if value.empty?

          "{ #{value.map { |key, item| "#{inline_literal(key)} => #{inline_literal(item)}" }.join(', ')} }"
        when Array
          "[#{value.map { |item| inline_literal(item) }.join(', ')}]"
        when BigDecimal then "BigDecimal(#{rb(value.to_s('F'))})"
        else value.inspect
        end
      end

      private

      attr_reader :context
    end
  end
end
