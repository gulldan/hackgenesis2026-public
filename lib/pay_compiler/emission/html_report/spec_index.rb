# frozen_string_literal: true

module PayCompiler
  module Emission
    module HtmlReport
      class SpecIndex
        MAX_FRAGMENT_LINES = 16

        attr_reader :lines, :byte_size, :span_count, :schema_count

        # The compiler already parsed this file and already holds the map that
        # points back into it; re-reading it here paid for the whole parse, the
        # reference expansion and the map a second time per compilation.
        def initialize(path, source_map: nil, schema_count: nil)
          @path = path.to_s
          @available = false
          @lines = []
          @byte_size = 0
          @span_count = 0
          @schema_count = schema_count
          @source_map = source_map
          @fragments = {}
          load_spec
        end

        def available?
          @available
        end

        def fragment(pointer)
          return nil unless available? && pointer

          @fragments.fetch(pointer) { @fragments[pointer] = build_fragment(pointer) }
        end

        private

        def load_spec
          return if @path.empty? || !File.file?(@path)

          source = File.binread(@path).force_encoding(Encoding::UTF_8).scrub("?")
          @byte_size = source.bytesize
          @lines = Support.redact_source_lines(
            source.split("\n", -1).tap { |lines| lines.pop if lines.last == "" }
          ).freeze
          load_source_map
          @available = !@source_map.nil?
        rescue SystemCallError, ArgumentError
          @available = false
        end

        def load_source_map
          @source_map ||= Source::MapBuilder.call(File.binread(@path), file: @path).source_map
          @span_count = @source_map.size
        rescue StandardError
          @source_map = nil
        end

        def build_fragment(pointer)
          exact = !@source_map[pointer].nil?
          span = @source_map.span_for(pointer)
          return nil unless span&.start_line

          start_line = span.start_line
          end_line = span.end_line || start_line
          visible_end = [end_line, start_line + MAX_FRAGMENT_LINES - 1].min
          rows = (start_line..visible_end).map do |number|
            { number: number, text: @lines[number - 1].to_s }
          end
          if visible_end < end_line
            rows << { number: nil, text: "… #{end_line - visible_end} more line(s) through #{end_line}" }
          end

          { pointer: span.pointer, start_line: start_line, end_line: end_line, exact: exact, rows: rows }
        rescue StandardError
          nil
        end
      end
    end
  end
end
