# frozen_string_literal: true

module PayCompiler
  module Drift
    module ComparatorSupport
      class CompiledModel
        STATUS_FIELDS = /\A(?:status|state)\z/
        EXAMPLE_KEYS = %w[example examples].freeze

        def operations(compilation)
          Array(compilation.operations).to_h { |operation| [operation.id.to_s, operation] }
        end

        def statuses(compilation)
          (compilation.mappings[:statuses] || {}).transform_keys(&:to_s)
        end

        def money(compilation)
          compilation.mappings[:money] || {}
        end

        def webhook(compilation)
          compilation.mappings[:webhook] || {}
        end

        def parameters(operation)
          Array(operation.parameters).each_with_object({}) do |parameter, result|
            next unless parameter.is_a?(Hash)

            name = parameter["name"].to_s
            result[name] = parameter unless name.empty?
          end
        end

        def pointer_of(operation)
          operation.respond_to?(:source) ? operation.source&.pointer : nil
        end

        def parameter_pointer(operation, parameter)
          base = pointer_of(operation)
          index = Array(operation.parameters).index(parameter)
          return base if base.nil? || index.nil?

          "#{base}/parameters/#{index}"
        end

        def callback_pointer(compilation)
          operation = Array(compilation.operations).find { |item| item.direction.to_sym == :inbound }
          operation ? pointer_of(operation) : nil
        end

        def status_field?(entry)
          entry[:subject].to_s.split(".").last.to_s.match?(STATUS_FIELDS)
        end

        def enum_values(entry)
          schema = entry[:schema]
          return [] unless schema.is_a?(Hash)

          Array(schema["enum"]).compact.map(&:to_s).sort
        end

        # Every property of every distinct object in the model, keyed by the JSON
        # Pointer of the construct that declares it. Local references are already
        # inlined by ingestion, so a node that is also a named component schema is
        # skipped here and visited once at its own canonical location - otherwise
        # `Recipient.bank_name` would be reported once per schema that embeds it.
        def properties(compilation)
          named = schemas(compilation)
          map = {}
          named.keys.map(&:to_s).sort.each do |name|
            walk(named[name], "#/components/schemas/#{escape(name)}", name, map, named)
          end
          operations(compilation).sort.each do |id, operation|
            schema = operation.request_schema
            next unless schema.is_a?(Hash)
            next if named_equivalent?(named, schema)

            walk(schema, "#{pointer_of(operation)}/requestBody", "#{id}.request", map, named)
          end
          map
        end

        # Where the provider declares the enum that contains this status value.
        def status_pointer(compilation, status)
          candidates = []
          properties(compilation).each_value do |entry|
            next unless status_field?(entry)
            next unless enum_values(entry).include?(status.to_s)

            candidates << "#{entry[:pointer]}/enum"
          end
          return candidates.min_by { |pointer| [pointer.count("/"), pointer] } unless candidates.empty?

          callback_pointer(compilation)
        end

        private

        def schemas(compilation)
          compilation.hir.respond_to?(:schemas) ? (compilation.hir.schemas || {}) : {}
        end

        def walk(node, pointer, label, map, named, depth = 0)
          return unless node.is_a?(Hash) && depth < 8

          properties = node["properties"]
          return unless properties.is_a?(Hash)

          required = Array(node["required"]).map(&:to_s)
          properties.keys.map(&:to_s).sort.each do |name|
            child = properties[name]
            key = "#{pointer}/properties/#{escape(name)}"
            map[key] = {
              subject: "#{label}.#{name}",
              pointer: key,
              container: pointer,
              required: required.include?(name),
              schema: child
            }
            next if named_equivalent?(named, child)

            walk(child, key, "#{label}.#{name}", map, named, depth + 1)
          end
        end

        def named_equivalent?(named, node)
          return false unless node.is_a?(Hash)

          stripped = strip_examples(node)
          named.each_value { |schema| return true if schema.equal?(node) || strip_examples(schema) == stripped }
          false
        end

        def strip_examples(node)
          return node unless node.is_a?(Hash)
          return node unless EXAMPLE_KEYS.any? { |key| node.key?(key) }

          node.reject { |key, _value| EXAMPLE_KEYS.include?(key.to_s) }
        end

        def escape(value)
          value.to_s.gsub("~", "~0").gsub("/", "~1")
        end
      end
    end
  end
end
