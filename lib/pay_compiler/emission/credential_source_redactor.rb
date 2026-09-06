# frozen_string_literal: true

require "psych"

module PayCompiler
  module Emission
    # Uses source spans instead of indentation to recognize credentials whose
    # name and value are siblings. It never loads YAML objects or follows aliases.
    class CredentialSourceRedactor
      VALUE_MEMBERS = %w[example examples default const value enum x-example].freeze

      # A span is addressed in Psych's line and column, so the offsets it is
      # resolved against have to end a line exactly where Psych does. Psych
      # ends one on a lone CR, on NEL and on the Unicode separators as well;
      # `String#lines` ends one only on "\n", and reading the offsets from it
      # moved every span below such a character down by a line - the marker
      # overwrote an innocent line and the credential stayed in the report.
      LINE_BREAK = /\r\n|[\n\r\u{0085}\u{2028}\u{2029}]/
      BYTE_ORDER_MARK = "\u{FEFF}"
      RARE_SEPARATORS = [0x85, 0x2028, 0x2029].map { |codepoint| codepoint.chr("UTF-8") }.freeze

      class << self
        def call(source)
          new(source).call
        end
      end

      def initialize(source)
        # libyaml refuses a byte order mark before the document start, so a
        # specification saved with one used to fail the parse below and leave
        # every credential in place.
        @mark = source.start_with?(BYTE_ORDER_MARK) ? BYTE_ORDER_MARK : ""
        @source = source.delete_prefix(BYTE_ORDER_MARK)
        @spans = []
      end

      def call
        stream = Psych.parse_stream(@source)
        visit(stream)
        return @mark + @source if @spans.empty?

        offsets = line_offsets
        output = @source.dup
        @spans.uniq.sort_by { |node| [node.start_line, node.start_column] }.reverse_each do |node|
          first = offsets.fetch(node.start_line) + node.start_column
          last = offsets.fetch(node.end_line) + node.end_column
          # Keep line numbers stable for the report's original source map. The
          # report splits on "\n", so put back the "\n" that were removed - not
          # the line breaks Psych counted.
          removed = @source[first...last]
          replacement = '"[REDACTED]"' + "\n" * removed.count("\n")
          replacement += " " * node.end_column if removed.include?("\n")
          output[first...last] = replacement
        end
        @mark + output
      rescue Psych::SyntaxError
        @mark + @source
      end

      private

      # Character offsets of every line start, in the line-break model Psych
      # uses. The exact scan is a regexp whose character class carries the
      # non-ASCII separators, and that class puts the engine on its slow
      # multibyte path: 18 seconds on a 6 MB specification, for a walk whose
      # result is needed only when a credential was actually found. When the
      # source has no lone CR and none of the Unicode separators, Psych's line
      # breaks and "\n" are the same breaks, and each_line counts them in
      # milliseconds. The regexp stays for the sources that need it.
      def line_offsets
        offsets = [0]
        if plain_line_breaks?
          # One offset per line break, exactly as the regexp path records
          # them: a final line without a trailing "\n" ends no line.
          @source.each_line { |line| offsets << offsets.last + line.length if line.end_with?("\n") }
        else
          @source.scan(LINE_BREAK) { offsets << Regexp.last_match.end(0) }
        end
        offsets
      end

      def plain_line_breaks?
        !@source.match?(/\r(?!\n)/) && RARE_SEPARATORS.none? { |separator| @source.include?(separator) }
      end

      def visit(node, credential_scope = false)
        if node.is_a?(Psych::Nodes::Mapping)
          pairs = node.children.each_slice(2).to_a
          scalars = pairs.to_h do |key, value|
            [scalar(key), scalar(value)]
          end
          credential_scope ||= scalars["type"] == "apiKey" ||
            (%w[header query cookie].include?(scalars["in"]) && Support.sensitive_name?(scalars["name"]))
          pairs.each do |key, value|
            name = scalar(key)
            if credential_scope && VALUE_MEMBERS.include?(name)
              collect_values(value)
            else
              visit(value, credential_scope || %w[securitySchemes securityDefinitions].include?(name))
            end
          end
        else
          Array(node.children).each { |child| visit(child, credential_scope) }
        end
      end

      def scalar(node)
        node.value if node.is_a?(Psych::Nodes::Scalar)
      end

      def collect_values(node)
        if node.is_a?(Psych::Nodes::Scalar)
          @spans << node
        elsif node.is_a?(Psych::Nodes::Mapping)
          node.children.each_slice(2) { |_key, value| collect_values(value) }
        else
          Array(node.children).each { |child| collect_values(child) }
        end
      end
    end
  end
end
