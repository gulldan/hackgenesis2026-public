# frozen_string_literal: true

module PayCompiler
  module Analysis
    class MoneyInference
      class SchemaSearch
        def initialize(operations:, view:)
          @operations = operations
          @view = view
        end

        def amount_source
          create = operations.find { |operation| operation.role == :create }
          return create_amount_source(create) if create

          response_amount_source
        end

        def money_object_roles(schema, pointer = nil)
          return nil unless schema.is_a?(Hash)

          type = view.type_of(schema, pointer: pointer)
          return nil unless type.nil? || type == "object"

          properties = view.object(schema["properties"], pointer: "#{pointer}/properties", what: "properties")
          return nil if properties.empty?

          roles = {}
          properties.each do |name, property|
            role = OBJECT_ROLES.find { |_role, pattern| name.to_s.match?(pattern) }&.first
            if role.nil?
              next if structured_detail?(property, "#{pointer}/properties/#{view.escape(name)}")

              return nil
            end
            return nil if roles.key?(role)

            roles[role] = name
          end
          return nil unless roles.key?("value") && roles.key?("currency")
          return nil unless scalar_amount?(object_amount_schema(schema, roles, pointer))

          OBJECT_ROLES.keys.filter_map { |role| [role, roles[role]] if roles.key?(role) }.to_h.freeze
        end

        def object_amount_schema(schema, roles, pointer = nil)
          properties = view.object(schema["properties"], pointer: "#{pointer}/properties", what: "properties")
          value_pointer = object_member_pointer(pointer, roles, "value")
          resolved = view.schema(view.resolve_or_self(properties[roles.fetch("value")]), pointer: value_pointer)
          flatten(resolved, pointer: value_pointer)
        end

        def object_member_pointer(pointer, roles, role)
          "#{pointer}/properties/#{view.escape(roles.fetch(role))}"
        end


        private

        attr_reader :operations, :view

        def create_amount_source(create)
          return [nil, nil] unless create.request_schema

          [find_amount(create.request_schema, "#{create.source&.pointer}/requestBody"), create]
        end

        def response_amount_source
          ordered = operations.each_with_index.sort_by do |operation, index|
            [operation.role == :status ? 0 : 1, index]
          end
          ordered.each do |operation, _index|
            successful_responses(operation).each do |response, pointer|
              schema, schema_pointer = view.body_schema(response, pointer: pointer)
              next unless schema

              match = find_amount(schema, schema_pointer)
              return [match, operation] if match
            end
          end
          [nil, nil]
        end

        def successful_responses(operation)
          base = "#{operation.source&.pointer}/responses"
          responses = view.object(operation.responses, pointer: base, what: "responses")
          responses
            .select { |code, _response| code.to_s.match?(/\A2\d\d\z/) }
            .sort_by { |code, _response| code.to_s }
            .map { |code, response| [response, "#{base}/#{view.escape(code)}"] }
        end

        def flatten(schema, seen = [], pointer: nil)
          return schema unless schema.is_a?(Hash)

          parts = view.list(schema["allOf"], pointer: "#{pointer}/allOf", what: "allOf")
          return schema if parts.empty?

          merged = schema.reject { |key, _value| key == "allOf" }
          parts.each_with_index do |part, index|
            part_pointer = "#{pointer}/allOf/#{index}"
            resolved = view.schema(view.resolve_or_self(part), pointer: part_pointer)
            next if resolved.empty?

            identity = view.identity_of(part, resolved)
            next if seen.include?(identity)

            merged = merge_schema(merged, flatten(resolved, seen + [identity], pointer: part_pointer), part_pointer)
          end
          merged
        end

        def merge_schema(left, right, pointer = nil)
          right.each_with_object(left.dup) do |(key, value), output|
            output[key] = case key
                          when "properties"
                            if value.is_a?(Hash) && output[key].is_a?(Hash)
                              value.merge(output[key])
                            else
                              output[key] || value
                            end
                          when "required"
                            required = ->(node) { view.list(node, pointer: "#{pointer}/required", what: "required") }
                            (required.call(output[key]) + required.call(value)).uniq
                          else
                            output.key?(key) ? output[key] : value
                          end
          end
        end

        def structured_detail?(property, pointer)
          resolved = view.schema(view.resolve_or_self(property), pointer: pointer)
          type = view.type_of(resolved, pointer: pointer)
          return true if %w[object array].include?(type)
          return false unless type.nil?

          STRUCTURAL_KEYWORDS.any? { |keyword| resolved[keyword] }
        end

        def scalar_amount?(schema)
          return false unless schema.is_a?(Hash)
          return false if schema["properties"]

          type = view.type_of(schema)
          type.nil? || SCALAR_AMOUNT_TYPES.include?(type)
        end

        # Two amount candidates leave the question open, and that is the right
        # answer when both are amounts. A `{key, value}` metadata block is not
        # an amount, and counting its `value` as one turned every document that
        # carries metadata beside its payment into an unanswerable one.
        #
        # So `value` is read as money only where the document corroborates it:
        # a currency named beside it, or a numeric shape of its own. A `value`
        # holding a whole money object needs no special case - the search
        # descends into it and money_object_roles recognises it there.
        def amount_property?(name, properties, pointer)
          return false unless name.to_s.match?(AMOUNT_PROPERTY)
          return true unless name.to_s.match?(GENERIC_AMOUNT_PROPERTY)

          properties.keys.any? { |sibling| sibling.to_s.match?(OBJECT_ROLES.fetch("currency")) } ||
            numeric_shape?(properties[name], "#{pointer}/properties/#{view.escape(name)}")
        end

        # A number, or a string the document constrains to a number's spelling.
        # ponytail: a pattern is the only string constraint read here; a bare
        # `format: decimal` amount named `value` with no currency anywhere would
        # need `format` and `multipleOf` added to this list.
        def numeric_shape?(property, pointer)
          resolved = view.schema(view.resolve_or_self(property), pointer: pointer)
          type = view.type_of(resolved, pointer: pointer)
          return true if %w[integer number].include?(type)

          type == "string" && !view.text(resolved["pattern"], pointer: pointer, what: "pattern").to_s.empty?
        end

        def find_amount(schema, pointer)
          budget = [2048]
          result = find_amount_within_budget(schema, pointer, [], nil, budget)
          budget[0].positive? ? result : nil
        end

        def find_amount_within_budget(schema, pointer, seen, current_name, budget)
          return if budget[0] <= 0 || seen.length >= 16

          budget[0] -= 1
          resolved = view.schema(view.resolve_or_self(schema), pointer: pointer)
          return if resolved.empty?

          identity = view.identity_of(schema, resolved)
          return if seen.include?(identity)

          seen = seen + [identity]
          merged = flatten(resolved, seen, pointer: pointer)
          properties = view.object(merged["properties"], pointer: "#{pointer}/properties", what: "properties")

          if current_name && money_object_roles(merged, pointer)
            return Match.new(
              name: current_name,
              schema: merged,
              pointer: pointer,
              parent: merged,
              parent_pointer: pointer
            )
          end

          amount_names = properties.keys.select { |name| amount_property?(name, properties, pointer) }
          return if amount_names.length > 1

          amount_name = amount_names.first
          if amount_name
            amount_pointer = "#{pointer}/properties/#{view.escape(amount_name)}"
            amount_schema = view.schema(view.resolve_or_self(properties[amount_name]), pointer: amount_pointer)
            return Match.new(
              name: amount_name,
              schema: flatten(amount_schema, seen, pointer: amount_pointer),
              pointer: amount_pointer,
              parent: merged,
              parent_pointer: pointer
            )
          end

          matches = properties.filter_map do |name, property|
            find_amount_within_budget(property, "#{pointer}/properties/#{view.escape(name)}", seen, name, budget)
          end
          matches.one? ? matches.first : nil
        end
      end
    end
  end
end
