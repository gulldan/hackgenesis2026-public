# frozen_string_literal: true

require "json"
require_relative "../emission/support"

module PayCompiler
  module Application
    # Answers "why does this generated line look like this?" by walking the
    # emitted source map back to the specification fragment that produced it.
    #
    # This is debug information for a generated integration: the compiler keeps
    # provenance on every lowered construct, and this use case renders it.
    class ExplainGeneratedLine
      TARGET = /\A(?<path>.+?):(?<line>\d+)\z/
      CONTEXT_LINES = 2
      # A pointer can span a whole operation. Show the head of the span rather
      # than reprinting eighty lines of specification into the terminal.
      MAX_FOCUS_LINES = 10

      Answer = Data.define(
        :generated_excerpt, :symbol, :pointer,
        :source_file, :source_excerpt, :diagnostics, :spec_digest
      )

      class Error < StandardError; end

      def call(target:)
        match = TARGET.match(target.to_s)
        raise Error, "expected FILE:LINE, got #{target.inspect}" unless match

        generated_path = File.expand_path(match[:path])
        line = Integer(match[:line])
        raise Error, "line must be positive" unless line.positive?
        raise Error, "no such generated file: #{generated_path}" unless File.file?(generated_path)

        map = load_map(generated_path)
        mapping = mapping_for(map, line)
        pointer = mapping&.dig("source", "pointer")
        source_file = map["source_file"] || mapping&.dig("source", "path")

        Answer.new(
          generated_excerpt: excerpt(read_lines(generated_path), line, line),
          symbol: mapping && mapping["symbol"],
          pointer: pointer,
          source_file: source_file,
          source_excerpt: source_excerpt(source_file, pointer),
          diagnostics: diagnostics_for(generated_path, pointer),
          spec_digest: map["spec_digest"]
        )
      end

      private

      def load_map(generated_path)
        map_path = "#{generated_path}.map.json"
        unless File.file?(map_path)
          raise Error, "no source map beside #{File.basename(generated_path)}; regenerate with paycompiler compile"
        end

        JSON.parse(File.read(map_path))
      rescue JSON::ParserError => error
        raise Error, "corrupt source map #{map_path}: #{error.message}"
      end

      # Narrowest covering range wins, so a per-statement mapping beats the
      # enclosing method when both cover the requested line.
      def mapping_for(map, line)
        Array(map["mappings"])
          .select { |entry| covers?(entry, line) }
          .min_by { |entry| span_length(entry) }
      end

      def covers?(entry, line)
        start_line = entry.dig("generated", "start_line")
        end_line = entry.dig("generated", "end_line") || start_line
        return false unless start_line

        (start_line..end_line).cover?(line)
      end

      def span_length(entry)
        start_line = entry.dig("generated", "start_line")
        (entry.dig("generated", "end_line") || start_line) - start_line
      end

      def source_excerpt(source_file, pointer)
        return nil if pointer.nil? || source_file.nil? || !File.file?(source_file)

        ingestion = Ingestion::Loader.call(source_file)
        span = ingestion.source_map&.span_for(pointer)
        return nil unless span&.start_line

        safe_lines = Emission::Support.redact_source_lines(read_lines(source_file))
        excerpt(safe_lines, span.start_line, span.end_line || span.start_line)
      rescue StandardError
        nil
      end

      def diagnostics_for(generated_path, pointer)
        return [] unless pointer

        path = File.join(File.dirname(generated_path), "diagnostics.json")
        return [] unless File.file?(path)

        JSON.parse(File.read(path)).select do |entry|
          candidate = entry["pointer"].to_s
          candidate == pointer || candidate.start_with?("#{pointer}/") || pointer.start_with?("#{candidate}/")
        end
      rescue JSON::ParserError
        []
      end

      def read_lines(path)
        File.readlines(path, chomp: true)
      end

      def excerpt(lines, start_line, end_line)
        truncated_end = [end_line, start_line + MAX_FOCUS_LINES - 1].min
        first = [start_line - CONTEXT_LINES, 1].max
        last = [truncated_end + CONTEXT_LINES, lines.length].min
        rows = (first..last).map do |number|
          { "line" => number, "text" => lines[number - 1].to_s, "focus" => (start_line..truncated_end).cover?(number) }
        end
        return rows if truncated_end >= end_line

        rows + [{ "line" => nil, "text" => "… #{end_line - truncated_end} more line(s) through #{end_line}", "focus" => false }]
      end
    end
  end
end
