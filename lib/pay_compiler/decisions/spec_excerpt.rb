# frozen_string_literal: true

require_relative "../ingestion/loader"
require_relative "../emission/support"

module PayCompiler
  module Decisions
    # The fragment of the specification a question came from.
    #
    #   excerpt = SpecExcerpt.new("provider.yaml")
    #   excerpt.call("#/components/schemas/Payout/properties/state")
    #
    # A question that names only a JSON Pointer asks the operator to go and look
    # somewhere else; a question that shows the four lines it came from can be
    # answered where it is asked. The source map already records the span, so
    # this only renders it.
    #
    # Source lines are redacted the same way `paycompiler why` redacts them: a
    # specification may carry example keys, and a prompt is still output.
    class SpecExcerpt
      Fragment = Data.define(:location, :lines)

      CONTEXT_LINES = 2
      # A pointer can span a whole operation. Show the head of the span rather
      # than scrolling the question off the terminal.
      MAX_FOCUS_LINES = 8
      MAX_TEXT = 96

      def initialize(spec_path)
        @spec_path = spec_path.to_s
        @loaded = false
      end

      # Returns nil when the pointer has no recorded span or the specification
      # cannot be read: a prompt without its fragment is still a prompt, an
      # exception in the middle of a question is not.
      def call(pointer)
        return nil if pointer.to_s.empty?

        load!
        span = @source_map&.span_for(pointer)
        return nil unless span&.start_line && @lines

        render(span)
      rescue StandardError
        nil
      end

      private

      attr_reader :spec_path

      def render(span)
        start_line = span.start_line
        end_line = span.end_line || start_line
        focus_end = [end_line, start_line + MAX_FOCUS_LINES - 1].min
        first = [start_line - CONTEXT_LINES, 1].max
        last = [focus_end + CONTEXT_LINES, @lines.length].min
        width = last.to_s.length

        rows = (first..last).map do |number|
          marker = (start_line..focus_end).cover?(number) ? ">" : " "
          "#{marker} #{number.to_s.rjust(width)} | #{clip(@lines[number - 1])}"
        end
        if end_line > focus_end
          rows << "  #{' ' * width} | … #{end_line - focus_end} more line(s) through #{end_line}"
        end

        Fragment.new(location: "#{spec_path}:#{start_line}", lines: rows.freeze)
      end

      def clip(text)
        value = text.to_s.rstrip
        value.length > MAX_TEXT ? "#{value[0, MAX_TEXT]}…" : value
      end

      def load!
        return if @loaded

        @loaded = true
        ingestion = Ingestion::Loader.call(File.expand_path(spec_path))
        @source_map = ingestion.source_map
        @lines = Emission::Support.redact_source_lines(File.readlines(spec_path, chomp: true))
      rescue StandardError
        @source_map = nil
        @lines = nil
      end
    end
  end
end
