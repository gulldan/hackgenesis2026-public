# frozen_string_literal: true

module PayCompiler
  module Emission
    module ContextParts
      class SchemaNavigator
        WALK_BUDGET = 200_000

        def initialize(schemas)
          @schemas = schemas
          freeze
        end

        def constraint(schema, path, *keys)
          return nil if schema.nil?

          current = unwrap(schema)
          path.each do |segment|
            properties = Support.read(current, :properties, :fields, default: {})
            current = Support.read(properties, segment, default: nil)
            return nil if current.nil?

            current = unwrap(current)
          end
          Support.read(current, *keys, default: nil)
        end

        def field_path(schema, names, prefer_data: false, prefer_money: false)
          paths = field_paths(schema, names)
          return nil if paths.empty?

          paths.min_by do |path|
            segments = path.split(".")
            [
              prefer_data && segments.include?("data") ? 0 : 1,
              prefer_money && segments.include?("money") ? 0 : 1,
              names.index(segments.last) || names.length,
              segments.length,
              path
            ]
          end
        end

        def node_at(schema, path)
          return {} if path.to_s.empty?

          current = unwrap(schema)
          path.split(".").each do |segment|
            properties = Support.read(current, :properties, :fields, default: {})
            current = unwrap(Support.read(properties, segment, default: {}))
          end
          current
        end

        # `allOf` is a conjunction, so a member any branch requires is required by
        # the composition - which is how a specification factors a shared base out
        # of a response and then adds its own required list. oneOf/anyOf are NOT
        # composed: a member required by one alternative is not required by the
        # union, and guessing otherwise would refuse responses the provider is
        # entitled to send. That is the same policy payload_contract applies, and
        # this is the function that made the two disagree.
        def required_names(schema, depth = 0)
          current = unwrap(schema)
          own = Array(Support.read(current, :required, default: [])).map(&:to_s)
          return own.uniq.freeze unless current.is_a?(Hash) && depth < 6

          composed = Array(Support.read(current, :allOf, default: [])).flat_map do |part|
            required_names(part, depth + 1)
          end
          (own + composed).uniq.freeze
        end

        def property_required?(schema, path)
          return false if path.to_s.empty?

          segments = path.to_s.split(".")
          parent = segments.length == 1 ? unwrap(schema) : node_at(schema, segments[0..-2].join("."))
          required_names(parent).include?(segments.last)
        end

        # A compact executable contract for an object schema: required names,
        # JSON types, enums and nested object fields. oneOf/anyOf are left
        # alone; those need an operator decision, not a guessed alternative.
        def payload_contract(schema, depth = 0)
          return nil if schema.nil? || depth > 6

          current = unwrap(schema)
          return nil unless current.is_a?(Hash)

          Array(Support.read(current, :allOf, default: [])).each do |part|
            merged = payload_contract(part, depth + 1)
            next unless merged

            current = merge_contract_sources(current, part)
          end

          fields = {}
          properties = Support.read(current, :properties, :fields, default: {})
          if properties.is_a?(Hash)
            properties.keys.map(&:to_s).sort.each do |name|
              field = field_contract(Support.read(properties, name), depth + 1)
              fields[name] = field if field
            end
          end

          required = required_names(current)
          return nil if required.empty? && fields.empty?

          {
            "required" => required,
            "fields" => fields.freeze
          }.freeze
        end

        private

        def field_paths(schema, names)
          walk_field_paths(schema, names, new_walk)
        end

        attr_reader :schemas

        def unwrap(value)
          current = value
          8.times do
            current = resolve_reference(current)
            content = Support.read(current, :content, default: nil)
            if content.is_a?(Hash) && !content.empty?
              media_key = content.keys.map(&:to_s).sort.find { |key| key.include?("json") } ||
                content.keys.map(&:to_s).sort.first
              current = Support.read(content, media_key)
              next
            end

            nested = Support.read(current, :schema, default: nil)
            break unless nested

            current = nested
          end
          resolve_reference(current)
        end

        def resolve_reference(value)
          name = Source::JsonPointer.schema_name(Support.read(value, :$ref, default: nil))
          name ? Support.read(schemas, name, default: value) : value
        end

        def field_contract(schema, depth)
          current = unwrap(schema)
          return nil unless current.is_a?(Hash)

          types = json_types(current)
          nullable = current["nullable"] == true || types.include?("null")
          types -= ["null"]
          enum = Support.read(current, :enum, default: nil)
          enum = Array(enum).freeze if enum
          nested = types.include?("object") || Support.read(current, :properties, default: nil) ? payload_contract(current, depth) : nil
          contract = {}
          contract["type"] = types.one? ? types.first : types unless types.empty?
          contract["enum"] = enum if enum
          contract["nullable"] = true if nullable
          contract["required"] = nested["required"] if nested
          contract["fields"] = nested["fields"] if nested
          return nil if contract.empty?

          contract.freeze
        end

        def json_types(schema)
          raw = Support.read(schema, :type, default: nil)
          Array(raw).map(&:to_s).reject(&:empty?).uniq
        end

        def merge_contract_sources(base, extra)
          extra = unwrap(extra)
          return base unless extra.is_a?(Hash)

          properties = Support.read(base, :properties, default: {})
          extra_properties = Support.read(extra, :properties, default: {})
          required = required_names(base) + required_names(extra)
          merged = base.merge(extra)
          merged["properties"] = properties.merge(extra_properties) if properties.is_a?(Hash) || extra_properties.is_a?(Hash)
          merged["required"] = required
          merged
        end

        def new_walk
          { seen: {}, memo: {}, budget: WALK_BUDGET }
        end

        def walk_field_paths(schema, names, state)
          current = unwrap(schema)
          return [] unless current.is_a?(Hash)

          key = current.object_id
          memo = state.fetch(:memo)
          return memo[key] if memo.key?(key)

          seen = state.fetch(:seen)
          return [] if seen[key] || state[:budget] <= 0

          state[:budget] -= 1
          seen[key] = true
          begin
            memo[key] = collect_field_paths(current, names, state)
          ensure
            seen.delete(key)
          end
        end

        def collect_field_paths(current, names, state)
          paths = []
          properties = Support.read(current, :properties, :fields, default: {})
          if properties.is_a?(Hash)
            properties.keys.map(&:to_s).sort.each do |name|
              paths << name if names.include?(name)
              nested = walk_field_paths(Support.read(properties, name), names, state)
              nested.each { |path| paths << "#{name}.#{path}" }
            end
          end
          Array(Support.read(current, :allOf, :oneOf, :anyOf, default: [])).each do |part|
            paths.concat(walk_field_paths(part, names, state))
          end
          paths.uniq.freeze
        end
      end
    end
  end
end
