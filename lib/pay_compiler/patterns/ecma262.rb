# frozen_string_literal: true

module PayCompiler
  module Patterns
    # Compiles the deliberately small intersection of JSON Schema's ECMA-262
    # regular expressions and Ruby's regexp engine that PayCompiler can execute
    # without changing meaning.
    #
    # JSON Schema patterns are unanchored by default. We preserve that behavior,
    # but translate ECMAScript's string anchors to Ruby's true string anchors:
    # Ruby ^/$ are line anchors and would otherwise accept an embedded line.
    # Constructs whose semantics differ between the engines are rejected at
    # compile time instead of being guessed by generated code.
    module ECMA262
      class Unsupported < ArgumentError; end

      MAX_PATTERN_BYTES = 4_096
      # ECMA-262 `\s` is WhiteSpace plus LineTerminator; Ruby's `\s` is six
      # ASCII characters. `.` differs by the same line terminators. Both are
      # spelled out here as explicit character classes, so the compiled Ruby
      # regexp accepts and rejects exactly what the specification's dialect
      # does - a translation, not a reinterpretation.
      ECMA_WHITESPACE = '\t\n\v\f\r \u{00A0}\u{1680}\u{2000}-\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}'
      ECMA_LINE_TERMINATORS = '\n\r\u{2028}\u{2029}'
      RUBY_ONLY_ESCAPE = /[AZGKRXOCMNPghpzH]/
      DECIMAL_BACKREFERENCE = /[1-9]/
      ALLOWED_SPECIAL_GROUP_PREFIXES = ["?:", "?=", "?!"].freeze

      module_function

      def compile(source, timeout:)
        Regexp.new(to_ruby_source(source), timeout: timeout)
      end

      def to_ruby_source(source)
        raise Unsupported, "pattern must be a string" unless source.is_a?(String)

        pattern = source
        raise Unsupported, "pattern exceeds #{MAX_PATTERN_BYTES} bytes" if pattern.bytesize > MAX_PATTERN_BYTES
        raise Unsupported, "pattern is not valid UTF-8" unless pattern.valid_encoding?
        raise Unsupported, "NUL is not supported" if pattern.include?("\0")
        raise Unsupported, "POSIX character classes are Ruby-specific" if pattern.include?("[[:")
        if pattern.match?(/\\x(?:5b|5d)/i)
          raise Unsupported, "hex-escaped square brackets are ambiguous inside Ruby character classes"
        end
        if pattern.match?(/(?:\*|\+|\?|\})\+/)
          raise Unsupported, "possessive quantifiers are not portable to ECMA-262"
        end
        if character_classes(pattern).any? { |tokens| unsafe_hyphen_range?(tokens) }
          raise Unsupported,
            "an unescaped hyphen creates a punctuation or chained range; escape it or place it at a class edge"
        end

        translate(pattern)
      end

      def translate(pattern)
        output = +""
        in_character_class = false
        index = 0

        while index < pattern.length
          character = pattern[index]
          if character == "\\"
            escaped, consumed = escaped_token(pattern, index, in_character_class)
            output << escaped
            index += consumed
            next
          end

          if in_character_class
            raise Unsupported, "Ruby character-class intersection is not portable to ECMA-262" if pattern[index, 2] == "&&"

            in_character_class = false if character == "]"
            output << character
            index += 1
            next
          end

          case character
          when "["
            in_character_class = true
            output << character
          when "."
            output << "[^#{ECMA_LINE_TERMINATORS}]"
          when "^"
            output << "\\A"
          when "$"
            output << "\\z"
          when "("
            validate_group_prefix!(pattern, index)
            output << character
          else
            output << character
          end
          index += 1
        end

        output.freeze
      end
      private_class_method :translate

      def escaped_token(pattern, index, in_character_class = false)
        following = pattern[index + 1]
        raise Unsupported, "trailing escape is invalid" if following.nil?
        if following.match?(RUBY_ONLY_ESCAPE)
          raise Unsupported, "escape \\#{following} is not in the portable ECMA-262 subset"
        end
        if following.match?(DECIMAL_BACKREFERENCE) || following == "k"
          raise Unsupported, "backreferences are not in the portable ECMA-262 subset"
        end
        if following == "s"
          return [in_character_class ? ECMA_WHITESPACE : "[#{ECMA_WHITESPACE}]", 2]
        end
        if following == "S"
          raise Unsupported, "\\S has no character-class member form" if in_character_class

          return ["[^#{ECMA_WHITESPACE}]", 2]
        end
        if following == "x" && pattern[index + 2, 2].to_s.match?(/\A(?:5b|5d)\z/i)
          raise Unsupported, "hex-escaped square brackets are ambiguous inside Ruby character classes"
        end

        [pattern[index, 2], 2]
      end
      private_class_method :escaped_token

      def validate_group_prefix!(pattern, index)
        return unless pattern[index + 1] == "?"
        return if ALLOWED_SPECIAL_GROUP_PREFIXES.any? { |prefix| pattern[index + 1, prefix.length] == prefix }

        raise Unsupported, "special group syntax is not in the portable ECMA-262 subset"
      end
      private_class_method :validate_group_prefix!

      def character_classes(pattern)
        classes = []
        current = nil
        escaped = false
        pattern.each_char do |character|
          if escaped
            current << "\\#{character}" if current
            escaped = false
          elsif character == "\\"
            escaped = true
          elsif current
            if character == "]" && !current.empty? && current != ["^"]
              classes << current
              current = nil
            else
              current << character
            end
          elsif character == "["
            current = []
          end
        end
        classes
      end
      private_class_method :character_classes

      def unsafe_hyphen_range?(tokens)
        effective = tokens.first == "^" ? tokens.drop(1) : tokens
        effective.each_index.any? do |index|
          next false unless effective[index] == "-"
          next false if index.zero? || index == effective.length - 1

          !portable_alphanumeric_range?(effective[index - 1], effective[index + 1])
        end
      end
      private_class_method :unsafe_hyphen_range?

      def portable_alphanumeric_range?(left, right)
        [/\A[0-9]\z/, /\A[a-z]\z/, /\A[A-Z]\z/].any? do |character_class|
          left.to_s.match?(character_class) && right.to_s.match?(character_class)
        end
      end
      private_class_method :portable_alphanumeric_range?
    end
  end
end
