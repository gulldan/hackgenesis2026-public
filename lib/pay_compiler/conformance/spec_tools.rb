# frozen_string_literal: true

require "bigdecimal"
require_relative "../media_types"
require_relative "../emission/schema_examples"
require_relative "../emission/support"
require_relative "../patterns/ecma262"

module PayCompiler
  module Conformance
    module SpecTools
      module_function

      Support = Emission::Support
      SchemaExamples = Emission::SchemaExamples

      MAX_REFERENCE_DEPTH = 12

      REFERENCE_NAMES = %w[external_id merchant_reference reference order_id client_reference].freeze
      AMOUNT_NAMES = %w[amount value sum].freeze
      ERROR_CODE_NAMES = %w[code error_code error type title reason].freeze
      ERROR_MESSAGE_NAMES = %w[message error_message detail description title].freeze
      ERROR_STATUS_NAMES = %w[status status_code http_status].freeze

      VALIDATION_KEYS = %w[
        type required properties items enum const pattern nullable
        minimum maximum exclusiveMinimum exclusiveMaximum
        minLength maxLength minItems maxItems
        oneOf anyOf allOf
      ].freeze

      PROGRESS_RANKS = [
        [/new|creat|pend|queue|init|accept|receiv|submit/i, 0],
        [/author|hold|reserv|approv/i, 1],
        [/process|sending|progress|transit|execut|clear/i, 2]
      ].freeze

      SUCCESS_HINTS = /complet|settl|captur|succe|paid|finish|deliver/i
      FAILURE_HINTS = /fail|declin|reject|error|return|block|chargeback/i
      CANCEL_HINTS = /cancel|void|abort|revok/i

      # The mock sends the inbound callback credential and the harness puts the
      # same value in the environment the service reads. One derivation, used by
      # both, is what keeps them from disagreeing.
      def inbound_auth_samples(context)
        context.callback_inbound_auth.map do |credential|
          credential.merge(
            "values" => credential.fetch("env")
              .to_h { |role, _name| [role, "#{context.provider_slug}-conformance-#{role}"] }.freeze
          ).freeze
        end.freeze
      end

      def default_api_key(context)
        "#{context.provider_slug}-conformance-key"
      end

      def default_callback_secret(context)
        "#{context.provider_slug}-conformance-secret"
      end

      def registry(context)
        declared = Support.read(context, :schemas, default: nil)
        declared.is_a?(Hash) ? declared : {}
      end

      # Expansions are cached by schema name and depth. Without that a provider
      # whose schemas share subschemas expands the same subtree once per path
      # that reaches it, which is exponential: Stripe exhausted 48 GB here
      # rather than emitting a harness. Depth is part of the key because the
      # depth cut in `resolve_reference` is the only thing a result reads from
      # the stack besides the cycle check.
      #
      # The cache is held against the registry it was built from and dropped
      # the moment a different one arrives, so one compilation expands each
      # schema once across every renderer instead of once per mention.
      # ponytail: one live entry, single-threaded; make it a WeakKeyMap under a
      # lock if renderers ever run in parallel.
      def memo_for(registry)
        unless defined?(@memo_registry) && @memo_registry.equal?(registry)
          @memo_registry = registry
          @memo = {}
        end
        @memo
      end

      def resolve(node, registry, stack = [], memo = memo_for(registry))
        case node
        when Array
          node.map { |item| resolve(item, registry, stack, memo) }
        when Hash
          name = Source::JsonPointer.schema_name(Support.read(node, :$ref, default: nil))
          return resolve_reference(node, name, registry, stack, memo) if name

          node.each_with_object({}) { |(key, value), output| output[key.to_s] = resolve(value, registry, stack, memo) }
        else
          Support.plain(node)
        end
      end

      def resolve_reference(node, name, registry, stack, memo = {})
        return {} if stack.include?(name) || stack.length >= MAX_REFERENCE_DEPTH

        target = Support.read(registry, name, default: nil)
        return {} if target.nil?

        key = [name, stack.length]
        resolved = memo.fetch(key) { memo[key] = resolve(target, registry, stack + [name], memo) }
        siblings = node.reject { |key_name, _value| key_name.to_s == "$ref" }
        return resolved if siblings.empty? || !resolved.is_a?(Hash)

        resolved.merge(resolve(siblings, registry, stack, memo))
      end

      def media_schema(node)
        current = node
        MAX_REFERENCE_DEPTH.times do
          break unless current.is_a?(Hash)

          content = current["content"]
          if content.is_a?(Hash) && !content.empty?
            current = content[MediaTypes.preferred(content)]
            next
          end

          nested = current["schema"]
          break unless nested

          current = nested
        end
        current.is_a?(Hash) ? current : {}
      end

      # `all` is the sanitised entry point every other sample path already
      # uses; `build` is the raw one it is built on. Calling `build` here left
      # the mock provider as the single artifact whose samples were never
      # checked against their schema, so a `.inf` or a JSON-overflowing `1e999`
      # in a provider example was rendered as the bare literal `Infinity` and
      # the emitted harness died with a NameError on load — past the release
      # gate the compile had already cleared.
      def example_for(node, registry)
        schema = resolve(node, registry)
        example = SchemaExamples.build(schema)
        # Sanitise the EXAMPLE against the schema, not the schema itself.
        # `SchemaExamples.all` starts by deep-copying the resolved schema, and a
        # resolved schema is a graph with heavy sharing: Stripe's error object is
        # reachable from every response. Copying a shared graph as a tree is
        # exponential, and it turned a 32-second compile into a timeout. The
        # example is a bounded value, so walking it is cheap.
        example.nil? ? nil : SchemaExamples.sanitize_for_schema(example, SchemaExamples.example_schema(schema))
      end

      def validation_schema(node)
        return {} unless node.is_a?(Hash)

        node.each_with_object({}) do |(key, value), output|
          name = key.to_s
          next unless VALIDATION_KEYS.include?(name)

          output[name] = normalize_keyword(name, value)
        end
      end

      def normalize_keyword(name, value)
        case name
        when "properties"
          value.is_a?(Hash) ? value.keys.map(&:to_s).sort.to_h { |key| [key, validation_schema(value[key] || value[key.to_sym])] } : {}
        when "items"
          validation_schema(value)
        when "oneOf", "anyOf", "allOf"
          Array(value).map { |part| validation_schema(part) }
        when "required"
          Array(value).map(&:to_s)
        when "type"
          Array(value).map(&:to_s)
        when "pattern"
          # A pattern Ruby cannot express is already reported by analysis as
          # SPEC-PATTERN-001. The conformance provider drops the constraint
          # rather than dying on it: one unverifiable field is a smaller loss
          # than an integration nobody can exercise.
          begin
            Patterns::ECMA262.to_ruby_source(value)
          rescue Patterns::ECMA262::Unsupported
            nil
          end
        else
          Support.plain(value)
        end
      end

      def field_path(schema, names)
        candidates = field_paths(schema, names)
        return nil if candidates.empty?

        candidates.min_by do |path|
          segments = path.split(".")
          [names.index(segments.last) || names.length, segments.length, path]
        end
      end

      def field_paths(schema, names, prefix = [], depth = 0)
        return [] unless schema.is_a?(Hash) && depth <= MAX_REFERENCE_DEPTH

        paths = []
        properties = schema["properties"]
        if properties.is_a?(Hash)
          properties.keys.map(&:to_s).sort.each do |name|
            path = prefix + [name]
            paths << path.join(".") if names.include?(name)
            paths.concat(field_paths(properties[name] || properties[name.to_sym], names, path, depth + 1))
          end
        end
        %w[allOf oneOf anyOf].each do |keyword|
          Array(schema[keyword]).each { |part| paths.concat(field_paths(part, names, prefix, depth + 1)) }
        end
        paths.uniq
      end

      def typed_field_path(schema, names, type)
        field_paths(schema, names).select { |path| Array(node_at(schema, path)["type"]).include?(type) }.min_by do |path|
          segments = path.split(".")
          [names.index(segments.last) || names.length, segments.length, path]
        end
      end

      def node_at(schema, path)
        path.to_s.split(".").reduce(schema) do |current, segment|
          properties = current.is_a?(Hash) ? current["properties"] : nil
          value = properties.is_a?(Hash) ? (properties[segment] || properties[segment.to_sym]) : nil
          value.is_a?(Hash) ? value : {}
        end
      end

      def path_pattern(path)
        names = []
        source = +"\\A"
        path.to_s.split(/(\{[^}]+\})/).each do |part|
          if part.start_with?("{") && part.end_with?("}")
            names << part[1..-2]
            source << "([^/]+)"
          else
            source << Regexp.escape(part)
          end
        end
        source << "\\z"
        [source, names]
      end

      def state_machine(status_map, preferred_states: [])
        non_final = status_map.select { |_provider, platform| platform == "in_progress" }.keys
        ordered = non_final.sort_by { |state| [progress_rank(state), state] }
        success = pick_state(status_map, "approved", SUCCESS_HINTS, preferred_states)
        failure = pick_state(status_map, "rejected", FAILURE_HINTS, preferred_states)
        cancel = pick_state(status_map, "rejected", CANCEL_HINTS, preferred_states) || failure
        {
          "sequence" => (ordered + [success]).compact,
          "initial" => ordered.first || success,
          "success" => success,
          "failure" => failure,
          "cancel" => cancel,
          "all" => status_map.keys.sort
        }
      end

      def progress_rank(state)
        PROGRESS_RANKS.each { |pattern, rank| return rank if state.to_s.match?(pattern) }
        3
      end

      def pick_state(status_map, platform, hints, preferred_states = [])
        candidates = status_map.select { |_provider, mapped| mapped == platform }.keys.sort
        preferred = candidates & preferred_states
        candidates = preferred unless preferred.empty?
        candidates.find { |state| state.to_s.match?(hints) } || candidates.first
      end

      def literal(value, indent = 0)
        pad = "  " * indent
        case value
        when Hash
          return "{}" if value.empty?

          entries = value.keys.map(&:to_s).sort.map do |key|
            "#{pad}  #{key.inspect} => #{literal(Support.read(value, key), indent + 1)}"
          end
          "{\n#{entries.join(",\n")}\n#{pad}}"
        when Array
          return "[]" if value.empty?

          entries = value.map { |item| "#{pad}  #{literal(item, indent + 1)}" }
          "[\n#{entries.join(",\n")}\n#{pad}]"
        when String, Symbol
          value.to_s.inspect
        when Integer, Float
          # `Float::INFINITY.to_s` is "Infinity" and neither that nor "NaN" is
          # a Ruby constant, so a non-finite value anywhere in the emitted data
          # — a `maximum: .inf` bound as much as an example — rendered a mock
          # that raised NameError the moment it was loaded. Emit the literal
          # Ruby actually spells them with instead.
          non_finite_literal(value) || value.to_s
        when BigDecimal
          value.to_s("F").inspect
        when true, false, nil
          value.inspect
        else
          value.to_s.inspect
        end
      end

      def non_finite_literal(value)
        return nil unless value.is_a?(Float) && !value.finite?
        return "Float::NAN" if value.nan?

        value.negative? ? "-Float::INFINITY" : "Float::INFINITY"
      end
    end
  end
end
