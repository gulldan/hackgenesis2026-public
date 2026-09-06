# frozen_string_literal: true

require_relative "../media_types"
require_relative "support"

module PayCompiler
  module Emission
    # Turns a schema, a media type object or a parameter into the example
    # payload the fixtures, the generated specs, the mock provider and the
    # conformance runner all show.
    #
    # Every one of those artifacts is written to disk and read by people, so
    # this is also the one place where a credential the provider wrote into its
    # own specification can be stopped. A provider that documents
    # `"api_secret": "sk_live_..."` in an example is not describing a shape,
    # it is publishing a key, and copying it into four artifacts republishes
    # it. The redaction happens here rather than in each renderer so that a new
    # consumer of examples cannot forget it.
    module SchemaExamples
      class InvalidNumericExample < StandardError; end

      module_function

      def all(value)
        plain = Support.plain(value)
        examples = explicit_examples(plain)
        schema = example_schema(plain)
        return examples.map { |example| sanitize_for_schema(example, schema) } unless examples.empty?

        example = build(plain)
        example.nil? ? [] : [sanitize_for_schema(example, schema)]
      end

      # Replaces the value of every credential-named field with a marker, at
      # any depth. `Support.sensitive_name?` decides what counts as one; it is
      # the same vocabulary that redacts metadata and provenance, so an example
      # and a receipt never disagree about what a secret is.
      def redact(value)
        Support.sanitize_example(value)
      end

      def sanitize_for_schema(value, schema, name = nil, path = [])
        current_path = name ? path + [name] : path
        return Support::REDACTED if credential_schema?(schema) || (name && Support.sensitive_name?(name))
        schema_private = Support.personal_data_schema?(schema)
        if schema_private || Support.personal_data_path?(current_path) || Support.pan_candidate?(value, current_path)
          synthetic_path = schema_private ? current_path + [Support.read(schema, :format)] : current_path
          return Support.synthetic_private_value(synthetic_path, value)
        end

        case value
        when Hash
          properties = Support.read(schema, :properties, default: {})
          value.each_with_object({}) do |(key, item), output|
            property_schema = properties.is_a?(Hash) ? Support.read(properties, key, default: {}) : {}
            output[key] = sanitize_for_schema(item, property_schema, key, current_path)
          end
        when Array
          item_schema = Support.read(schema, :items, default: {})
          value.map { |item| sanitize_for_schema(item, item_schema, nil, current_path) }
        else
          # JSON refuses NaN and infinities. Psych accepts `.nan` and `.inf`,
          # while JSON can overflow an exponent such as `1e999` into Infinity,
          # so these values can arrive from otherwise parseable specifications.
          # Replace them from the declared schema before any renderer copies the
          # example into fixtures, generated specs or conformance artifacts.
          if non_finite_number?(value)
            return finite_numeric_example(schema)
          end

          redact(value)
        end
      end

      # `name` is the property name this example was produced for, when there
      # is one. A scalar carries no key of its own, so the caller's name is the
      # only thing that can say whether the value is a credential.
      def build(value, name = nil, path = [])
        current_path = name ? path + [name] : path
        return Support::REDACTED if credential_schema?(value)

        example = build_value(value, current_path)
        if !example.nil? && name
          return Support::REDACTED if Support.sensitive_name?(name)
          schema_private = Support.personal_data_schema?(value)
          if schema_private || Support.personal_data_path?(current_path) || Support.pan_candidate?(example, current_path)
            synthetic_path = schema_private ? current_path + [Support.read(value, :format)] : current_path
            return Support.synthetic_private_value(synthetic_path, example)
          end
        end

        Support.sanitize_example(example, current_path)
      end

      def credential_schema?(value)
        value.is_a?(Hash) && Support.read(value, :format).to_s.casecmp?("password")
      end

      def build_value(value, path = [])
        return nil if value.nil?
        return value unless value.is_a?(Hash)

        example = Support.read(value, :example, default: nil)
        return Support.plain(example) unless example.nil?

        examples = explicit_examples(value)
        return examples.first unless examples.empty?

        content = Support.read(value, :content, default: nil)
        if content.is_a?(Hash) && !content.empty?
          media_type = MediaTypes.preferred(content)
          return build_value(Support.read(content, media_type), path)
        end

        schema = Support.read(value, :schema, default: nil)
        return build_value(schema, path) if schema

        properties = Support.read(value, :properties, :fields, default: nil)
        if properties.is_a?(Hash)
          return properties.keys.map(&:to_s).sort.each_with_object({}) do |key, output|
            property = Support.read(properties, key)
            property_example = build(property, key, path)
            output[key] = property_example unless property_example.nil?
          end
        end

        enum = Array(Support.read(value, :enum, default: []))
        return Support.plain(enum.first) unless enum.empty?

        default = Support.read(value, :default, default: nil)
        return Support.plain(default) unless default.nil?

        scalar_example(value)
      end

      def explicit_examples(value)
        return [] unless value.is_a?(Hash)

        examples = Support.read(value, :examples, default: nil)
        case examples
        when Hash
          examples.keys.map(&:to_s).sort.filter_map do |key|
            item = Support.read(examples, key)
            Support.plain(Support.read(item, :value, default: item))
          end
        when Array
          examples.map { |item| Support.plain(Support.read(item, :value, default: item)) }
        else
          []
        end
      end

      def scalar_example(schema)
        type = Support.read(schema, :type).to_s
        format = Support.read(schema, :format).to_s
        minimum = Support.read(schema, :minimum, default: nil)
        minimum = nil if non_finite_number?(minimum)
        case type
        when "integer"
          minimum || 0
        when "number"
          minimum || 0.0
        when "boolean"
          false
        when "array"
          item = build_value(Support.read(schema, :items, default: {}))
          item.nil? ? [] : [item]
        when "string"
          return "00000000-0000-4000-8000-000000000000" if format == "uuid"
          return "2026-01-01T00:00:00Z" if format == "date-time"

          "example"
        end
      end

      def example_schema(value)
        content = Support.read(value, :content)
        return example_schema(Support.read(content, MediaTypes.preferred(content))) if content.is_a?(Hash) && !content.empty?

        Support.read(value, :schema, default: value)
      end

      def finite_numeric_example(schema)
        type = Support.read(schema, :type).to_s
        return scalar_example(schema) unless ["", "integer", "number"].include?(type)

        minimum = Support.read(schema, :minimum)
        maximum = Support.read(schema, :maximum)
        exclusive_min = Support.read(schema, :exclusiveMinimum)
        exclusive_max = Support.read(schema, :exclusiveMaximum)
        # The tighter bound wins and the exclusivity follows whichever one that
        # is — the same rule money_contract.rb applies to the amount bounds.
        # Letting the exclusive spelling overwrite unconditionally published an
        # example below a stricter declared minimum. A tie goes to the
        # exclusive spelling, which is the tighter of the two.
        exclusive_min = nil if exclusive_min.is_a?(Numeric) && minimum.is_a?(Numeric) && exclusive_min < minimum
        exclusive_max = nil if exclusive_max.is_a?(Numeric) && maximum.is_a?(Numeric) && exclusive_max > maximum
        minimum = exclusive_min if exclusive_min.is_a?(Numeric)
        maximum = exclusive_max if exclusive_max.is_a?(Numeric)
        lower = minimum if minimum.is_a?(Numeric) && !non_finite_number?(minimum)
        upper = maximum if maximum.is_a?(Numeric) && !non_finite_number?(maximum)
        # JSON Schema requires a positive `multipleOf`; anything else states no
        # step at all, so it is dropped once here rather than re-tested at every
        # use — the same reading money_contract.rb#amount_multiple_of takes.
        multiple = Support.read(schema, :multipleOf)
        multiple = nil unless multiple.is_a?(Numeric) && multiple.positive? && !non_finite_number?(multiple)
        candidates = [Support.read(schema, :default), lower, upper, 0]
        candidates += [lower && lower + 1, upper && upper - 1]
        if multiple
          candidates += [lower && (Rational(lower.to_s) / Rational(multiple.to_s)).ceil * multiple,
                         upper && (Rational(upper.to_s) / Rational(multiple.to_s)).floor * multiple]
        end
        enum = Support.read(schema, :enum)
        candidates = enum if enum.is_a?(Array)
        constant = Support.read(schema, :const)
        candidates = [constant] unless constant.nil?
        candidates.each do |candidate|
          next unless candidate.is_a?(Numeric) && !non_finite_number?(candidate)
          next if type == "integer" && candidate != candidate.to_i
          next if lower && (candidate < lower || (exclusive_min && candidate == lower))
          next if upper && (candidate > upper || (exclusive_max && candidate == upper))
          next if multiple && (Rational(candidate.to_s) / Rational(multiple.to_s)).denominator != 1
          next if enum.is_a?(Array) && !enum.include?(candidate)

          return type == "integer" ? candidate.to_i : candidate
        end
        raise InvalidNumericExample, "cannot replace non-finite example with a value satisfying the numeric schema"
      end

      def non_finite_number?(value)
        value.is_a?(Numeric) && value.respond_to?(:finite?) && !value.finite?
      end
    end
  end
end
