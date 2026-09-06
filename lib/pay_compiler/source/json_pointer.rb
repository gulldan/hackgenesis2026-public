# frozen_string_literal: true

require "uri"

module PayCompiler
  module Source
    # Small, strict implementation of RFC 6901 JSON Pointer operations used by
    # both source mapping and local JSON Reference resolution.
    module JsonPointer
      class InvalidPointer < ArgumentError; end

      # Where OpenAPI 3 and Swagger 2 keep their reusable schemas.
      SCHEMA_CONTAINERS = ["#/components/schemas/", "#/definitions/"].freeze

      module_function

      def escape(token)
        string = token.to_s
        return string unless string.include?("~") || string.include?("/")

        string.gsub("~", "~0").gsub("/", "~1")
      end

      def unescape(token)
        return token unless token.include?("~")

        if token.match?(/~(?![01])/)
          raise InvalidPointer, "invalid '~' escape in JSON Pointer token #{token.inspect}"
        end

        token.gsub("~1", "/").gsub("~0", "~")
      end

      # The registry name a local schema reference points at; nil for any other
      # reference. Escapes are decoded leniently, the way every `$ref` reader
      # always did, so a malformed name misses the registry instead of raising.
      def schema_name(reference)
        return unless reference.is_a?(String)

        container = SCHEMA_CONTAINERS.find { |prefix| reference.start_with?(prefix) }
        container && reference.delete_prefix(container).gsub("~1", "/").gsub("~0", "~")
      end

      def join(pointer, token)
        base = normalize(pointer)
        "#{base}/#{escape(token)}"
      end

      # Splitting and re-escaping every pointer is pure overhead for the shape
      # that ingestion actually produces, and it is produced once per node.
      # A pointer with no escapes and no URI fragment is already its own
      # normal form, so recognising that is the difference between linear and
      # quadratic-in-depth ingestion.
      def normal?(pointer)
        pointer.is_a?(String) && !pointer.include?("~") && !pointer.start_with?("#") &&
          (pointer.empty? || pointer.start_with?("/"))
      end

      def normalize(pointer)
        return pointer if normal?(pointer)

        # "#/components/schemas/Card" needs nothing but its fragment marker
        # removed, and that is the shape of nearly every $ref ever written.
        if pointer.is_a?(String) && pointer.start_with?("#") && !pointer.match?(/[%~]/)
          stripped = pointer.delete_prefix("#")
          return stripped if stripped.empty? || stripped.start_with?("/")
        end

        tokens(pointer).reduce("") { |result, token| "#{result}/#{escape(token)}" }
      end

      def tokens(pointer)
        value = pointer.to_s
        value = decode_fragment(value) if value.start_with?("#")
        return [] if value.empty?

        unless value.start_with?("/")
          raise InvalidPointer, "JSON Pointer must be empty or start with '/': #{value.inspect}"
        end

        value.delete_prefix("/").split("/", -1).map { |token| unescape(token) }
      end

      def fetch(document, pointer)
        current = document

        tokens(pointer).each do |token|
          case current
          when Hash
            return [false, nil] unless current.key?(token)

            current = current[token]
          when Array
            return [false, nil] unless token.match?(/\A(?:0|[1-9]\d*)\z/)

            index = token.to_i
            return [false, nil] if index >= current.length

            current = current[index]
          else
            return [false, nil]
          end
        end

        [true, current]
      rescue InvalidPointer
        [false, nil]
      end

      def parent(pointer)
        if normal?(pointer)
          index = pointer.rindex("/")
          return index && pointer[0, index]
        end

        parts = tokens(pointer)
        return nil if parts.empty?

        parts.pop
        parts.reduce("") { |result, token| "#{result}/#{escape(token)}" }
      end

      def descendant_or_self?(pointer, ancestor)
        child_tokens = tokens(pointer)
        ancestor_tokens = tokens(ancestor)
        child_tokens.first(ancestor_tokens.length) == ancestor_tokens
      rescue InvalidPointer
        false
      end

      def decode_fragment(fragment)
        unless fragment == "#" || fragment.start_with?("#/")
          raise InvalidPointer, "only JSON Pointer URI fragments are supported"
        end

        URI::RFC2396_PARSER.unescape(fragment.delete_prefix("#"))
      rescue ArgumentError => error
        raise InvalidPointer, "invalid URI fragment: #{error.message}"
      end
      private_class_method :decode_fragment
    end
  end
end
