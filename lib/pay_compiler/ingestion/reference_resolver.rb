# frozen_string_literal: true

require_relative "../source/json_pointer"
require_relative "../source/source_map"
require_relative "diagnostic"

module PayCompiler
  module Ingestion
    # Resolves local JSON Pointer references without performing network or file
    # access. Cyclic components are diagnosed and deliberately left as $refs so
    # recursive schemas cannot make resolution loop or expand without bound.
    class ReferenceResolver
      ResolutionResult = Struct.new(:document, :source_map, :diagnostics, keyword_init: true)
      Occurrence = Struct.new(:object_pointer, :ref_pointer, :raw, :status, :target, keyword_init: true)
      Edge = Struct.new(:from, :to, :occurrence, keyword_init: true)

      class << self
        def call(document, source_map:)
          new(document, source_map: source_map).call
        end
      end

      def initialize(document, source_map:)
        @document = document
        @source_map = source_map
        @diagnostics = []
        @diagnostic_keys = {}
        @occurrences = []
        @occurrence_by_pointer = {}
        @memo = {}
        @cyclic_targets = {}
        @classified = {}
        @target_pointers = {}
        @origins = {}
        @redirects = {}
      end

      def call
        collect_occurrences(@document, "")
        classify_occurrences
        detect_cycles
        @occurrences.each { |occurrence| @target_pointers[occurrence.target] = true if occurrence.status == :valid }

        # A document with an invalid reference cannot enter analysis. Expanding
        # every other valid reference first only amplifies an input that is
        # already rejected (Square's published schema used to spend ~30s
        # duplicating a 3 MiB graph after six missing targets were known).
        # Keep the original tree and source map so OperationIndex can still
        # report independent structural diagnostics.
        if @diagnostics.any?(&:error?)
          return ResolutionResult.new(
            document: @document,
            source_map: @source_map,
            diagnostics: @diagnostics.freeze
          )
        end

        document = resolve_node(@document, "")
        ResolutionResult.new(
          document: document,
          source_map: Source::SourceMap.new(file: @source_map.file, spans: @origins, redirects: @redirects),
          diagnostics: @diagnostics.freeze
        )
      end

      private

      # Keywords whose values are free-form data rather than OpenAPI objects.
      # A "$ref" key inside them is payload, not a Reference Object, so it must
      # never be resolved or diagnosed. Real vendor specifications do contain
      # example payloads with a literal "$ref" field.
      FREE_FORM_KEYS = %w[example default enum].freeze

      def collect_occurrences(node, pointer, free_form: false, scope: nil)
        case node
        when Hash
          if !free_form && node.key?("$ref")
            ref_pointer = Source::JsonPointer.join(pointer, "$ref")
            occurrence = Occurrence.new(
              object_pointer: pointer,
              ref_pointer: ref_pointer,
              raw: node["$ref"]
            )
            @occurrences << occurrence
            @occurrence_by_pointer[pointer] = occurrence
          end

          node.each do |key, child|
            token = key.to_s
            collect_occurrences(
              child,
              Source::JsonPointer.join(pointer, key),
              free_form: free_form || free_form_child?(token, scope),
              scope: child_scope(token, scope)
            )
          end
        when Array
          child_free_form = free_form || scope == :examples_map
          node.each_with_index do |child, index|
            collect_occurrences(child, Source::JsonPointer.join(pointer, index), free_form: child_free_form)
          end
        end
      end

      def free_form_child?(token, scope)
        case scope
        when :properties, :examples_map then false
        when :example_object then token == "value"
        else FREE_FORM_KEYS.include?(token)
        end
      end

      def child_scope(token, scope)
        case scope
        when :properties then nil
        when :examples_map then :example_object
        when :example_object then nil
        else
          case token
          when "properties" then :properties
          when "examples" then :examples_map
          end
        end
      end

      def classify_occurrences
        @occurrences.each do |occurrence|
          classify_occurrence(occurrence)
        end
      end

      # One "$ref" string always names the same target, and a real vendor
      # specification writes a few hundred distinct ones tens of thousands of
      # times. Classifying each string once - the pointer parse and the
      # document lookup both - keeps that linear in distinct references
      # instead of in occurrences.
      def classify_occurrence(occurrence)
        status, target, diagnostic = @classified[occurrence.raw] ||= classify_reference(occurrence.raw)
        occurrence.status = status
        occurrence.target = target
        add_ref_diagnostic(occurrence, **diagnostic) if diagnostic
      end

      def classify_reference(raw)
        return [:invalid, nil, { code: "SPEC-REF-004", message: "$ref must be a string" }] unless raw.is_a?(String)

        unless raw.start_with?("#")
          return [:external, nil, {
            code: "SPEC-REF-003",
            message: "external $ref is disabled; only local '#/...' references are supported",
            details: { reference_kind: "external" }
          }]
        end

        begin
          target = Source::JsonPointer.normalize(raw)
        rescue Source::JsonPointer::InvalidPointer => error
          return [:invalid, nil, {
            code: "SPEC-REF-004",
            message: "invalid local $ref #{raw.inspect}: #{error.message}",
            details: { reference: raw }
          }]
        end

        found, = Source::JsonPointer.fetch(@document, target)
        unless found
          return [:unresolved, target, {
            code: "SPEC-REF-001",
            message: "unresolved local $ref #{raw.inspect}",
            details: { reference: raw, target_pointer: target }
          }]
        end

        [:valid, target, nil]
      end

      def detect_cycles
        targets = @occurrences.filter_map { |occurrence| occurrence.target if occurrence.status == :valid }.uniq
        graph = targets.to_h { |target| [target, []] }
        edges = []

        # Pairing every target with every occurrence is quadratic and does not
        # survive a real vendor specification with thousands of schemas.
        # Each occurrence instead walks its own pointer upwards, which is
        # bounded by document depth.
        target_set = targets.to_h { |target| [target, true] }
        @occurrences.each do |occurrence|
          next unless occurrence.status == :valid

          ancestor = occurrence.object_pointer
          loop do
            if target_set[ancestor]
              graph[ancestor] << occurrence.target
              edges << Edge.new(from: ancestor, to: occurrence.target, occurrence: occurrence)
            end
            break if ancestor.nil? || ancestor.empty?

            ancestor = Source::JsonPointer.parent(ancestor)
            break if ancestor.nil?
          end
        end
        graph.each_value(&:uniq!)

        strongly_connected_components(graph).each do |component|
          cyclic = component.length > 1 || graph.fetch(component.first, []).include?(component.first)
          next unless cyclic

          component.each { |target| @cyclic_targets[target] = true }
          cycle_edge = edges
            .select { |edge| component.include?(edge.from) && component.include?(edge.to) }
            .min_by { |edge| edge.occurrence.ref_pointer }
          occurrence = cycle_edge&.occurrence
          next unless occurrence

          add_ref_diagnostic(
            occurrence,
            code: "SPEC-REF-002",
            message: "circular local $ref detected among #{component.sort.join(', ')}",
            details: { cycle_targets: component.sort },
            severity: :warning
          )
        end
      end

      def strongly_connected_components(graph)
        index = 0
        indexes = {}
        low_links = {}
        stack = []
        on_stack = {}
        components = []

        visit = lambda do |node|
          indexes[node] = index
          low_links[node] = index
          index += 1
          stack << node
          on_stack[node] = true

          graph.fetch(node, []).each do |neighbor|
            unless indexes.key?(neighbor)
              visit.call(neighbor)
              low_links[node] = [low_links[node], low_links[neighbor]].min
              next
            end

            low_links[node] = [low_links[node], indexes[neighbor]].min if on_stack[neighbor]
          end

          return unless low_links[node] == indexes[node]

          component = []
          loop do
            member = stack.pop
            on_stack.delete(member)
            component << member
            break if member == node
          end
          components << component
        end

        graph.each_key { |node| visit.call(node) unless indexes.key?(node) }
        components
      end

      # Origins are accumulated flat, keyed by their absolute pointer in the
      # resolved document. The previous shape - a relative map per node that
      # every ancestor re-keyed under its own prefix - copied each span once
      # per level and once per reference site, which is quadratic on any
      # specification that shares subschemas.
      def resolve_node(node, pointer)
        return resolve_value(node, pointer) unless @target_pointers[pointer]
        return @memo[pointer] if @memo.key?(pointer)

        @memo[pointer] = resolve_value(node, pointer)
      end

      def resolve_value(node, pointer)
        case node
        when Hash
          node.key?("$ref") ? resolve_reference(node, pointer) : resolve_hash(node, pointer)
        when Array
          resolve_array(node, pointer)
        else
          record_origin(pointer)
          node
        end
      end

      def record_origin(pointer)
        span = @source_map[pointer]
        @origins[pointer] = span if span
      end

      def resolve_reference(node, pointer)
        occurrence = @occurrence_by_pointer[pointer]
        return resolve_hash(node, pointer) unless occurrence&.status == :valid && !@cyclic_targets[occurrence.target]

        target = resolve_target(occurrence.target)
        siblings = node.reject { |key, _value| key == "$ref" }
        if siblings.any? && !target.is_a?(Hash)
          add_ref_diagnostic(
            occurrence,
            code: "SPEC-REF-005",
            message: "$ref with sibling fields must resolve to an object",
            details: { target_pointer: occurrence.target }
          )
          return resolve_hash(node, pointer)
        end

        # An expanded reference keeps reporting its component definition, but
        # by redirection rather than by copying the definition's spans under
        # every site that mentions it.
        @redirects[pointer] = occurrence.target
        value = Domain::Immutable.deep_dup(target)
        siblings.each do |key, child|
          value[key] = resolve_node(child, Source::JsonPointer.join(pointer, key.to_s))
        end
        value
      end

      def resolve_target(target_pointer)
        return @memo[target_pointer] if @memo.key?(target_pointer)

        found, target = Source::JsonPointer.fetch(@document, target_pointer)
        raise KeyError, "resolved target disappeared: #{target_pointer}" unless found

        @memo[target_pointer] = resolve_value(target, target_pointer)
      end

      def resolve_hash(hash, pointer)
        record_origin(pointer)
        value = {}
        hash.each { |key, child| value[key] = resolve_node(child, Source::JsonPointer.join(pointer, key.to_s)) }
        value
      end

      def resolve_array(array, pointer)
        record_origin(pointer)
        array.each_with_index.map { |child, index| resolve_node(child, Source::JsonPointer.join(pointer, index)) }
      end

      def add_ref_diagnostic(occurrence, code:, message:, details: {}, severity: :error)
        key = [code, occurrence.ref_pointer]
        return if @diagnostic_keys[key]

        @diagnostic_keys[key] = true
        @diagnostics << Diagnostic.new(
          code: code,
          severity: severity,
          message: message,
          pointer: occurrence.ref_pointer,
          source_span: @source_map.span_for(occurrence.ref_pointer),
          details: details
        )
      end
    end
  end
end
