# frozen_string_literal: true

require_relative "../patterns/ecma262"

module PayCompiler
  module Analysis
    class ConstraintValidator
      Violation = Data.define(:path, :constraint, :message)
      PATTERN_TIMEOUT = 0.05

      def initialize(document:, diagnostics:)
        @document = document
        @diagnostics = diagnostics
        @view = DocumentView.new(document, diagnostics: diagnostics)
        @patterns = {}
      end

      def call
        root = view.object(document, what: "document")
        validate_reachable_patterns(root)
        %w[paths webhooks].each do |container|
          validate_operation_examples(root[container], "#/#{container}")
        end
        validate_component_examples
      end

      def validate(value, schema, path: "$", pointer: nil)
        resolved = view.schema(view.resolve(schema), pointer: pointer)

        if resolved["oneOf"]
          alternatives = view.list(resolved["oneOf"], pointer: "#{pointer}/oneOf", what: "oneOf")
            .map { |part| validate(value, part, path: path, pointer: pointer) }
          return [] if alternatives.any?(&:empty?)
          return [Violation.new(path: path, constraint: "oneOf", message: "does not satisfy any oneOf alternative")]
        end

        violations = []
        view.list(resolved["allOf"], pointer: "#{pointer}/allOf", what: "allOf")
          .each { |part| violations.concat(validate(value, part, path: path, pointer: pointer)) }
        violations.concat(validate_type(value, resolved, path))

        if resolved.key?("const") && value != resolved["const"]
          violations << Violation.new(path: path, constraint: "const", message: "does not equal the declared constant")
        end
        if resolved["enum"]
          enum = view.list(resolved["enum"], pointer: "#{pointer}/enum", what: "enum")
          unless enum.include?(value)
            violations << Violation.new(path: path, constraint: "enum", message: "is not one of #{enum.length} declared values")
          end
        end

        case value
        when Hash
          view.list(resolved["required"], pointer: "#{pointer}/required", what: "required").each do |required_name|
            unless value.key?(required_name)
              violations << Violation.new(path: "#{path}.#{required_name}", constraint: "required", message: "required property is missing")
            end
          end
          properties = view.object(resolved["properties"], pointer: "#{pointer}/properties", what: "properties")
          properties.each do |name, property_schema|
            next unless value.key?(name)

            violations.concat(validate(value[name], property_schema, path: "#{path}.#{name}", pointer: "#{pointer}/properties/#{view.escape(name)}"))
          end
        when Array
          value.each_with_index do |item, index|
            next unless resolved["items"]

            violations.concat(validate(item, resolved["items"], path: "#{path}[#{index}]", pointer: "#{pointer}/items"))
          end
        when String
          violations.concat(validate_string(value, resolved, path, pointer))
        when Numeric
          violations.concat(validate_number(value, resolved, path, pointer))
        end

        violations
      rescue DocumentView::UnresolvedReference, DocumentView::CircularReference
        []
      end

      private

      attr_reader :document, :diagnostics, :view

      SCHEMA_COLLECTION_MEMBERS = %w[
        allOf anyOf oneOf prefixItems
      ].freeze
      SCHEMA_MAP_MEMBERS = %w[
        properties patternProperties dependentSchemas $defs definitions
      ].freeze
      SCHEMA_SINGLE_MEMBERS = %w[
        additionalProperties unevaluatedProperties propertyNames items contains
        not if then else
      ].freeze

      def validate_reachable_patterns(root)
        @validated_schema_patterns = {}
        schemas, base_pointer = component_schemas(root)
        schemas.each do |name, schema|
          validate_schema_patterns(schema, "#{base_pointer}/#{view.escape(name)}")
        end
        find_embedded_schemas(root, "#")
        @patterns_prevalidated = true
      end

      # Schema objects are embedded in operations, parameters, headers,
      # request bodies and responses. Finding those roots generically keeps the
      # validation complete for OpenAPI 3.0, 3.1, callbacks and webhooks without
      # coupling it to the example walker.
      def find_embedded_schemas(node, pointer, seen = {})
        return unless node.is_a?(Hash) || node.is_a?(Array)
        return if seen[node.object_id]

        seen[node.object_id] = true
        if node.is_a?(Array)
          node.each_with_index { |item, index| find_embedded_schemas(item, "#{pointer}/#{index}", seen) }
          return
        end

        node.each do |name, value|
          child_pointer = "#{pointer == '#' ? '#' : pointer}/#{view.escape(name)}"
          if name == "schema"
            validate_schema_patterns(value, child_pointer)
          else
            find_embedded_schemas(value, child_pointer, seen)
          end
        end
      end

      def validate_schema_patterns(schema, pointer, ancestors = [])
        resolved = view.schema(view.resolve(schema), pointer: pointer)
        identity = schema_pattern_identity(schema, resolved)
        return if ancestors.include?(identity) || @validated_schema_patterns[identity]

        @validated_schema_patterns[identity] = true
        next_ancestors = ancestors + [identity]
        if resolved.key?("pattern")
          pattern_pointer = "#{pointer}/pattern"
          pattern = view.text(resolved["pattern"], pointer: pattern_pointer, what: "pattern")
          compile_pattern(pattern, pattern_pointer) if pattern
        end

        SCHEMA_COLLECTION_MEMBERS.each do |member|
          view.list(resolved[member], pointer: "#{pointer}/#{member}", what: member).each_with_index do |child, index|
            validate_schema_patterns(child, "#{pointer}/#{member}/#{index}", next_ancestors)
          end
        end
        SCHEMA_MAP_MEMBERS.each do |member|
          view.object(resolved[member], pointer: "#{pointer}/#{member}", what: member).each do |name, child|
            validate_schema_patterns(child, "#{pointer}/#{member}/#{view.escape(name)}", next_ancestors)
          end
        end
        SCHEMA_SINGLE_MEMBERS.each do |member|
          next unless resolved.key?(member) && (resolved[member].is_a?(Hash) || [true, false].include?(resolved[member]))

          validate_schema_patterns(resolved[member], "#{pointer}/#{member}", next_ancestors)
        end
      rescue DocumentView::UnresolvedReference, DocumentView::CircularReference
        nil
      end

      def schema_pattern_identity(schema, resolved)
        return resolved.object_id unless schema.is_a?(Hash) && schema["$ref"]

        siblings = schema.reject { |name, _value| name == "$ref" }
        siblings.empty? ? resolved.object_id : [schema["$ref"], siblings]
      end

      def validate_operation_examples(container, base_pointer)
        view.object(container, pointer: base_pointer, what: base_pointer.delete_prefix("#/")).each do |path, path_item|
          path_pointer = "#{base_pointer}/#{view.escape(path)}"
          item = view.object(path_item, pointer: path_pointer, what: "path item")

          OperationExtractor::HTTP_METHODS.each do |method|
            next unless item.key?(method)

            op_pointer = "#{path_pointer}/#{method}"
            operation = view.object(item[method], pointer: op_pointer, what: "operation")
            request_body = view.object(operation["requestBody"], pointer: "#{op_pointer}/requestBody", what: "requestBody")
            validate_content_examples(request_body["content"], "#{op_pointer}/requestBody/content")

            responses = view.object(operation["responses"], pointer: "#{op_pointer}/responses", what: "responses")
            responses.each do |status, response|
              response_pointer = "#{op_pointer}/responses/#{view.escape(status)}"
              resolved_response = view.object(view.resolve_or_self(response), pointer: response_pointer, what: "response")
              validate_content_examples(resolved_response["content"], "#{response_pointer}/content")
            end
          end
        end
      end

      def validate_content_examples(content, base_pointer)
        view.object(content, pointer: base_pointer, what: "content").each do |media_type, media|
          media_pointer = "#{base_pointer}/#{view.escape(media_type)}"
          media_object = view.object(media, pointer: media_pointer, what: "media type")
          next unless media_object["schema"]

          examples = []
          examples << ["example", media_object["example"]] if media_object.key?("example")
          named = view.object(media_object["examples"], pointer: "#{media_pointer}/examples", what: "examples")
          named.each do |name, wrapper|
            value = wrapper.is_a?(Hash) && wrapper.key?("value") ? wrapper["value"] : wrapper
            examples << ["examples/#{view.escape(name)}/value", value]
          end

          schema_pointer = "#{media_pointer}/schema"
          examples.each do |suffix, value|
            report(validate(value, media_object["schema"], pointer: schema_pointer), "#{media_pointer}/#{suffix}")
          end
        end
      end

      def validate_component_examples
        root = view.object(document, what: "document")
        schemas, base_pointer = component_schemas(root)
        schemas.each do |schema_name, schema|
          pointer = "#{base_pointer}/#{view.escape(schema_name)}"
          validate_schema_examples(schema, pointer)
        end
      end

      def component_schemas(root)
        if root["swagger"] == "2.0"
          return [view.object(root["definitions"], pointer: "#/definitions", what: "definitions"), "#/definitions"]
        end

        components = view.object(root["components"], pointer: "#/components", what: "components")
        [view.object(components["schemas"], pointer: "#/components/schemas", what: "schemas"), "#/components/schemas"]
      end

      def validate_schema_examples(schema, pointer, seen = [])
        resolved = view.schema(view.resolve_or_self(schema), pointer: pointer)
        return if resolved.empty?

        identity = view.identity_of(schema, resolved)
        return if seen.include?(identity)

        seen = seen + [identity]
        report(validate(resolved["example"], resolved, pointer: pointer), "#{pointer}/example") if resolved.key?("example")

        properties = view.object(resolved["properties"], pointer: "#{pointer}/properties", what: "properties")
        properties.each do |name, property|
          property_pointer = "#{pointer}/properties/#{view.escape(name)}"
          property_resolved = view.schema(view.resolve_or_self(property), pointer: property_pointer)
          if property_resolved.key?("example")
            report(validate(property_resolved["example"], property_resolved, pointer: property_pointer), "#{property_pointer}/example")
          end
          validate_schema_examples(property, property_pointer, seen)
        end
      end

      def report(violations, pointer)
        violations.each do |violation|
          diagnostics.add(
            "SPEC-EXAMPLE-001", :warning,
            "Example #{violation.path} violates #{violation.constraint}: #{violation.message}",
            pointer: pointer,
            details: { value_path: violation.path, constraint: violation.constraint }
          )
        end
      end

      def validate_type(value, schema, path)
        types = Array(schema["type"]).grep(String)
        return [] if types.empty? || types.any? { |type| valid_type?(value, type) }

        [Violation.new(path: path, constraint: "type", message: "expected #{types.join(' or ')}, got #{ruby_type(value)}")]
      end

      def valid_type?(value, type)
        case type
        when "null" then value.nil?
        when "object" then value.is_a?(Hash)
        when "array" then value.is_a?(Array)
        when "string" then value.is_a?(String)
        when "integer" then value.is_a?(Integer)
        when "number" then value.is_a?(Numeric)
        when "boolean" then value == true || value == false
        else true
        end
      end

      def ruby_type(value)
        value.nil? ? "null" : value.class.name
      end

      def validate_string(value, schema, path, pointer = nil)
        violations = []
        minimum_length = view.number(schema["minLength"], pointer: pointer, what: "minLength")
        maximum_length = view.number(schema["maxLength"], pointer: pointer, what: "maxLength")
        pattern = view.text(schema["pattern"], pointer: pointer, what: "pattern")
        if minimum_length && value.length < minimum_length
          violations << Violation.new(path: path, constraint: "minLength", message: "length #{value.length} is below #{minimum_length}")
        end
        if maximum_length && value.length > maximum_length
          violations << Violation.new(path: path, constraint: "maxLength", message: "length #{value.length} exceeds #{maximum_length}")
        end
        if pattern
          regexp = pattern_for_validation(pattern, pointer)
          if regexp && !regexp.match?(value)
            violations << Violation.new(path: path, constraint: "pattern", message: "does not match #{pattern.inspect}")
          end
        end
        violations
      end

      def pattern_for_validation(pattern, pointer)
        return compile_pattern(pattern, pointer) unless @patterns_prevalidated

        entry = @patterns.find { |(_pointer, candidate), _regexp| candidate == pattern }
        entry ? entry.last : compile_pattern(pattern, pointer)
      end

      def compile_pattern(pattern, pointer)
        key = [pointer.to_s, pattern]
        return @patterns[key] if @patterns.key?(key)

        @patterns[key] = Patterns::ECMA262.compile(pattern, timeout: PATTERN_TIMEOUT)
      rescue Patterns::ECMA262::Unsupported, RegexpError => error
        diagnostics.add(
          "SPEC-PATTERN-001", :error,
          "Pattern cannot be executed safely by the Ruby backend: #{error.message}",
          pointer: pointer,
          details: { pattern: pattern }
        )
        @patterns[key] = nil
      end

      def validate_number(value, schema, path, pointer = nil)
        violations = []
        minimum = view.number(schema["minimum"], pointer: pointer, what: "minimum")
        maximum = view.number(schema["maximum"], pointer: pointer, what: "maximum")
        if minimum && value < minimum
          violations << Violation.new(path: path, constraint: "minimum", message: "#{value} is below #{minimum}")
        end
        if maximum && value > maximum
          violations << Violation.new(path: path, constraint: "maximum", message: "#{value} exceeds #{maximum}")
        end
        if schema["exclusiveMinimum"].is_a?(Numeric) && value <= schema["exclusiveMinimum"]
          violations << Violation.new(path: path, constraint: "exclusiveMinimum", message: "#{value} is not above #{schema['exclusiveMinimum']}")
        end
        if schema["exclusiveMaximum"].is_a?(Numeric) && value >= schema["exclusiveMaximum"]
          violations << Violation.new(path: path, constraint: "exclusiveMaximum", message: "#{value} is not below #{schema['exclusiveMaximum']}")
        end
        violations
      end
    end
  end
end
