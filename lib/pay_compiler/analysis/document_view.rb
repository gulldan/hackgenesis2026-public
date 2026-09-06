# frozen_string_literal: true

require_relative "../media_types"

module PayCompiler
  module Analysis
    # A read-only window on the parsed specification. Two things are needed to
    # walk an OpenAPI document safely and both live here: reference resolution,
    # and shape discipline.
    #
    # SHAPE DISCIPLINE
    #
    # A specification is untrusted input of arbitrary shape. OpenAPI says that
    # `properties` is an object, that a media type map is an object and that a
    # response is an object, but nothing enforces any of it: the compiler is
    # handed whatever the file contains, including a list where a map belongs,
    # a string where a schema belongs and a map where a list belongs.
    #
    # Analysis that indexes such a node by name raises - `TypeError: no implicit
    # conversion of String into Integer` - and the CLI turns the traceback into
    # a masked `fatal [CLI-001]`. Analysis that guards the read with `is_a?(Hash)`
    # instead drops a branch of the user's contract without telling anybody,
    # which is the same defect wearing a different hat.
    #
    # So every read of a node whose shape the analysis depends on declares that
    # shape: `schema`, `object`, `list`, `number`, `text`, `type_of`. A node of
    # any other shape is reported once as SPEC-SHAPE-001 - with its pointer, the
    # shape that was expected and the shape that was found - and then read as
    # the empty value of the declared shape, so every other branch of the
    # document is still analysed. Nothing is skipped in silence and nothing
    # raises.
    #
    # A view constructed without a diagnostics bag still refuses to raise; it
    # simply has nowhere to report the mismatch.
    class DocumentView
      class UnresolvedReference < StandardError; end
      class CircularReference < StandardError; end

      SHAPE_DIAGNOSTIC = "SPEC-SHAPE-001"

      EMPTY_OBJECT = {}.freeze
      EMPTY_LIST = [].freeze

      SHAPE_NAMES = {
        object: "an object",
        list: "an array",
        number: "a number",
        text: "a string",
        type: "a type name or a list of type names"
      }.freeze

      attr_reader :document

      def initialize(document, diagnostics: nil)
        @document = document
        @diagnostics = diagnostics
        @reported = {}
        @pointer_cache = { "" => document, "#" => document }
        @reference_cache = {}
      end

      # ------------------------------------------------------------ resolution

      def at(pointer)
        return document if pointer.nil? || pointer == "" || pointer == "#"
        unless pointer.is_a?(String) && pointer.start_with?("#/")
          raise UnresolvedReference, "only string local references are supported: #{pointer.inspect}"
        end

        return @pointer_cache.fetch(pointer) if @pointer_cache.key?(pointer)

        @pointer_cache[pointer] = pointer.delete_prefix("#/").split("/").reduce(document) do |node, encoded_token|
          token = encoded_token.gsub("~1", "/").gsub("~0", "~")
          unless node.is_a?(Hash) && node.key?(token)
            raise UnresolvedReference, "reference does not exist: #{pointer}"
          end

          node.fetch(token)
        end
      end

      def resolve(node, stack = [])
        return node unless node.is_a?(Hash) && node["$ref"]

        reference = node.fetch("$ref")
        raise CircularReference, "circular reference: #{(stack + [reference]).join(' -> ')}" if stack.include?(reference)

        siblings = node.reject { |key, _| key == "$ref" }
        resolved = @reference_cache.fetch(reference) do
          target = at(reference)
          @reference_cache[reference] = resolve(target, stack + [reference])
        end
        siblings.empty? ? resolved : deep_merge(resolved, siblings)
      end

      # A node that will not resolve is still a node: callers that walk a
      # document they did not author must keep going on a broken $ref.
      def resolve_or_self(value)
        resolve(value)
      rescue UnresolvedReference, CircularReference
        value
      end

      # ----------------------------------------------------------- shape reads

      # A schema node, resolved and read as an object.
      #
      # JSON Schema lets a schema be `true` or `false` - "anything" and
      # "nothing" - and OpenAPI 3.1 inherits that, so a boolean here is a legal
      # schema that happens to carry no members rather than a shape mismatch.
      def schema(value, pointer: nil)
        return EMPTY_OBJECT if value == true || value == false

        object(value, pointer: pointer, what: "schema")
      end

      # The node read as an object. An absent node is not a malformed one, so
      # nil reads as the empty object without a word.
      def object(value, pointer: nil, what: "node")
        return EMPTY_OBJECT if value.nil?
        return value if value.is_a?(Hash)

        mismatch(value, :object, pointer, what)
        EMPTY_OBJECT
      end

      # The node read as a list. A lone member written without the list around
      # it is read as a one-member list rather than discarded: that is what the
      # document says, if not how it says it. It is still reported, because the
      # provider's own tooling need not be as forgiving.
      def list(value, pointer: nil, what: "node")
        return EMPTY_LIST if value.nil?
        return value if value.is_a?(Array)

        mismatch(value, :list, pointer, what)
        [value]
      end

      # A numeric member - a bound, a length, a multiplier. A bound the
      # compiler cannot compare is dropped rather than guessed at, because the
      # alternative is comparing an Integer with a String at analysis time.
      def number(value, pointer: nil, what: "node")
        return nil if value.nil?
        return value if value.is_a?(Numeric)

        mismatch(value, :number, pointer, what)
        nil
      end

      # A textual member - a pattern, a format, a description.
      def text(value, pointer: nil, what: "node")
        return nil if value.nil?
        return value if value.is_a?(String)

        mismatch(value, :text, pointer, what)
        nil
      end

      # `type` is the one member OpenAPI writes both ways round: a single name
      # in 3.0, a list of names in 3.1. Both are read, and the first name wins,
      # which is what a nullable union such as `[string, "null"]` means. A
      # mapping is not a type under either version.
      def type_of(node, pointer: nil)
        value = object(node, pointer: pointer, what: "schema")["type"]
        return nil if value.nil?
        return value.first if value.is_a?(Array)
        return value unless value.is_a?(Hash)

        mismatch(value, :type, pointer, "type")
        nil
      end

      # The body schema of a response or a request body, with the pointer to
      # it. The node, its content map and the media type entry inside it are
      # three nodes the document is free to get wrong, so all three are read at
      # a declared shape rather than indexed on faith.
      def body_schema(node, pointer: nil, what: "response")
        body = object(node, pointer: pointer, what: what)
        if swagger_two? && body.key?("schema")
          return [body["schema"], "#{pointer}/schema"]
        end

        content = object(
          body["content"],
          pointer: "#{pointer}/content", what: "content"
        )
        media_type = MediaTypes.preferred(content)
        return [nil, pointer] if media_type.nil?

        media_pointer = "#{pointer}/content/#{escape(media_type)}"
        media = object(content[media_type], pointer: media_pointer, what: "media type")
        [media["schema"], "#{media_pointer}/schema"]
      end

      # The identity of a node, for the `seen` set of a recursive walk.
      #
      # A node reached through a `$ref` is identified by that reference and not
      # by the object it resolves to: resolution merges the reference's own
      # siblings into a fresh hash at every visit, so an identity taken from
      # the result is never seen twice and a specification with a reference
      # cycle - which is legal, and common in large vendor documents - is
      # walked until the stack runs out.
      def identity_of(node, resolved)
        (node.is_a?(Hash) && node["$ref"]) || resolved.object_id
      end

      # ------------------------------------------------------------- traversal

      def each_property(schema, pointer: "#", seen: [], &block)
        resolved = self.schema(resolve(schema, seen), pointer: pointer)
        identity = identity_of(schema, resolved)
        return if seen.include?(identity)

        next_seen = seen + [identity]
        list(resolved["allOf"], pointer: "#{pointer}/allOf", what: "allOf").each_with_index do |part, index|
          each_property(part, pointer: "#{pointer}/allOf/#{index}", seen: next_seen, &block)
        end
        list(resolved["oneOf"], pointer: "#{pointer}/oneOf", what: "oneOf").each_with_index do |part, index|
          each_property(part, pointer: "#{pointer}/oneOf/#{index}", seen: next_seen, &block)
        end

        properties = object(resolved["properties"], pointer: "#{pointer}/properties", what: "properties")
        properties.each do |name, property|
          property_pointer = "#{pointer}/properties/#{escape(name)}"
          yield name, property, property_pointer, resolved
          property_resolved = self.schema(resolve(property, next_seen), pointer: property_pointer)
          if property_resolved["properties"] || property_resolved["allOf"] || property_resolved["oneOf"]
            each_property(property, pointer: property_pointer, seen: next_seen, &block)
          end
        end
      rescue UnresolvedReference, CircularReference
        nil
      end

      def escape(token)
        token.to_s.gsub("~", "~0").gsub("/", "~1")
      end

      private

      attr_reader :diagnostics

      def swagger_two?
        document.is_a?(Hash) && document["swagger"] == "2.0"
      end

      # One mismatch is one report, however many times the traversal walks past
      # it: a malformed node is read again by every rule that reaches it, and
      # the user only needs to be told once per place.
      def mismatch(value, shape, pointer, what)
        return if diagnostics.nil?

        key = [pointer, what, shape]
        return if @reported.key?(key)

        @reported[key] = true
        expected = SHAPE_NAMES.fetch(shape)
        found = describe(value)
        diagnostics.add(
          SHAPE_DIAGNOSTIC, :warning,
          "#{what} must be #{expected}, found #{found}; this part of the specification is not analysed",
          pointer: pointer,
          details: { member: what, expected: expected, found: found }
        )
      end

      def describe(value)
        case value
        when Hash then "an object"
        when Array then "an array"
        when String then "a string"
        when Numeric then "a number"
        when true, false then "a boolean"
        else value.class.name
        end
      end

      def deep_merge(left, right)
        return right unless left.is_a?(Hash) && right.is_a?(Hash)

        left.merge(right) do |_key, left_value, right_value|
          deep_merge(left_value, right_value)
        end
      end
    end
  end
end
