# frozen_string_literal: true

require "psych"
require_relative "json_pointer"
require_relative "source_map"
require_relative "source_span"

module PayCompiler
  module Source
    # Builds pointer-to-range metadata directly from Psych's syntax tree. Psych
    # parses JSON as YAML too, so the same mapper is used for both input formats.
    class MapBuilder
      BuildResult = Struct.new(
        :source_map,
        :document_count,
        :alias_spans,
        :tag_spans,
        keyword_init: true
      )

      class << self
        def call(source, file:)
          new(source, file: file).call
        end
      end

      def initialize(source, file:)
        @source = source
        @file = file
        @spans = {}
        @alias_spans = []
        @tag_spans = []
      end

      def call
        stream = Psych.parse_stream(@source, filename: @file)
        documents = stream.children
        root = documents.first&.children&.first
        visit(root, "") if root

        BuildResult.new(
          source_map: SourceMap.new(file: @file, spans: @spans),
          document_count: documents.length,
          alias_spans: @alias_spans.freeze,
          tag_spans: @tag_spans.freeze
        )
      end

      private

      def visit(node, pointer, key_node: nil)
        return unless node

        span = span_for(node, pointer, key_node: key_node)
        @spans[pointer] = span
        inspect_security_metadata(node, span)

        case node
        when Psych::Nodes::Mapping
          node.children.each_slice(2) do |key, value|
            token = key.respond_to?(:value) ? key.value.to_s : key.to_s
            child_pointer = JsonPointer.join(pointer, token)
            visit(value, child_pointer, key_node: key)
          end
        when Psych::Nodes::Sequence
          node.children.each_with_index do |child, index|
            visit(child, JsonPointer.join(pointer, index))
          end
        end
      end

      def span_for(node, pointer, key_node: nil)
        start_node = key_node || node
        SourceSpan.new(
          file: @file,
          pointer: pointer,
          start_line: start_node.start_line + 1,
          start_column: start_node.start_column + 1,
          end_line: node.end_line + 1,
          end_column: node.end_column + 1
        )
      end

      def inspect_security_metadata(node, span)
        @alias_spans << span if node.is_a?(Psych::Nodes::Alias)

        tag = node.respond_to?(:tag) ? node.tag : nil
        return if tag.nil? || tag.empty? || tag.start_with?("tag:yaml.org,2002:")

        @tag_spans << [tag, span]
      end
    end
  end
end
