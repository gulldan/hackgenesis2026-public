# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Harness
      class SampleData
        def initialize(context:, registry:)
          @context = context
          @registry = registry
        end

        def sample_identifier
          value = example_at(target_for("id"))
          return value.to_s unless value.nil? || value.to_s.empty?

          "op_conformance_1"
        end

        # A provider that publishes no currency enum left SAMPLE_CURRENCY nil,
        # and every scenario then failed with currency_required before it
        # reached the provider — a run that proves nothing about the
        # integration. The money contract answers instead, down to the
        # reviewed ISO 4217 registry.
        #
        # A synthesized placeholder is not a currency either: Stripe declares
        # `currency` as a bare string with no example, and the schema example
        # for that is the word "example". Only a three-letter code from the
        # document is taken over the money contract's answer, upcased because
        # the platform side validates ISO codes in upper case.
        def sample_currency
          value = example_at(target_for("currency")).to_s
          return value.upcase if value.match?(/\A[A-Za-z]{3}\z/)

          context.fixture_currency
        end

        # The provider example is in provider units; divide by the compiled money
        # scale to land back on the platform's major-unit decimal.
        def sample_amount
          candidate = BigDecimal(decoded_example_amount || "100.0")
          minimum = context.minimum_amount && BigDecimal(context.minimum_amount)
          minimum = nil unless minimum&.finite? && minimum.positive?
          candidate = BigDecimal("100.0") unless candidate.finite? && candidate.positive?
          candidate = minimum if minimum && candidate < minimum
          candidate.to_s("F")
        rescue ArgumentError, TypeError
          "100.0"
        end

        def below_minimum_amount
          minimum = context.minimum_amount
          return nil unless minimum

          value = BigDecimal(minimum) / 2
          value.finite? && value.positive? ? value.to_s("F") : nil
        rescue ArgumentError, TypeError
          nil
        end

        # Inverse of the generated `normalize_recipient` transform: the provider
        # sends a flat object tagged by `type`, and the platform stores it
        # nested under that tag for the methods the target profile says it
        # nests. For every other method the platform's own shape is already the
        # flat one, so the example travels unchanged.
        def sample_requisite
          target = target_for("payout_requisite")
          value = example_at(target)
          return {} unless value.is_a?(Hash)

          return Emission::Support.plain(value) unless target.to_s.split(".").last == "recipient"

          plain = Emission::Support.plain(value)
          tag = plain["type"].to_s
          return plain if tag.empty? || !context.nests_requisite?(tag)

          { tag => plain.reject { |key, _value| key == "type" } }
        end

        private

        attr_reader :context, :registry

        def request_example
          @request_example ||= begin
            create = context.create_operation
            example = create && Emission::SchemaExamples.all(SpecTools.resolve(create.request_schema, registry)).first
            example.is_a?(Hash) ? example : {}
          end
        end

        def target_for(source)
          context.field_mappings.find { |field| field.source == source }&.target
        end

        def example_at(path)
          return nil if path.nil? || path.to_s.empty?

          path.to_s.split(".").reduce(request_example) do |current, segment|
            current.is_a?(Hash) ? current[segment] : nil
          end
        end

        def decoded_example_amount
          value = example_at(target_for("amount"))
          return nil unless value.is_a?(Numeric) || (value.is_a?(String) && value.match?(/\A-?\d+(?:\.\d+)?\z/))

          scale = BigDecimal(context.money_scale)
          return nil unless scale.finite? && !scale.zero?

          decoded = BigDecimal(value.to_s) / scale
          decoded.finite? ? decoded.to_s("F") : nil
        rescue ArgumentError, TypeError
          nil
        end
      end
    end
  end
end
