# frozen_string_literal: true

require "date"
require "digest"
require "json"
require "psych"
require_relative "../source/map_builder"
require_relative "../source/source_map"
require_relative "../source/source_span"
require_relative "diagnostic"

module PayCompiler
  module Ingestion
    # Safe syntax frontend. YAML aliases and tagged object construction are
    # disabled; JSON additions are never enabled.
    #
    # WHICH SYNTAX
    #
    # The syntax is decided by the bytes, not by the file name. Both mistakes
    # happen in the field - a `.json` file served as YAML, a `.yaml` file
    # holding JSON - and one of them is not survivable: a JSON document is not
    # always readable as YAML. libyaml implements YAML 1.1, whose escape
    # vocabulary is narrower than JSON's, so a perfectly valid specification
    # whose description happens to contain `\/` or `\uD83D` is rejected as
    # invalid YAML if it is routed through the YAML reader.
    #
    # So a document that opens with a brace or a bracket is read as JSON first;
    # anything else is read as YAML. Flow-style YAML also opens with a brace,
    # so a failed JSON reading falls back to YAML rather than being reported,
    # and only an input that is neither is reported as neither.
    class Parser
      ParseResult = Struct.new(:document, :source_map, :diagnostics, :source_digest, keyword_init: true)
      JSON_MAX_NESTING = 256
      MAX_SOURCE_BYTES = 16 * 1024 * 1024
      MAX_STRUCTURE_DEPTH = 256
      MAX_STRUCTURE_NODES = 1_000_000

      class << self
        def call(path)
          new(path).call
        end
      end

      def initialize(
        path,
        max_source_bytes: MAX_SOURCE_BYTES,
        max_structure_depth: MAX_STRUCTURE_DEPTH,
        max_structure_nodes: MAX_STRUCTURE_NODES
      )
        @path = File.expand_path(path.to_s)
        @max_source_bytes = Integer(max_source_bytes)
        @max_structure_depth = Integer(max_structure_depth)
        @max_structure_nodes = Integer(max_structure_nodes)
        @map_result = nil
        @json_error = nil
        @notes = []
      end

      def call
        source = read_source
        return source if source.is_a?(ParseResult)

        document = json_syntax?(source) ? read_json(source) : read_yaml(source)
        return document if document.is_a?(ParseResult)
        structural_failure = validate_structure(document)
        return structural_failure if structural_failure

        ParseResult.new(
          document: normalize_hash_keys(document),
          source_map: @map_result&.source_map || Source::SourceMap.empty(file: @path),
          diagnostics: @notes,
          source_digest: @source_digest
        )
      rescue Psych::SyntaxError => error
        @json_error ? unreadable_failure(error) : syntax_failure(error, "YAML")
      rescue JSON::ParserError => error
        syntax_failure(error, "JSON")
      rescue Psych::BadAlias
        span = @map_result&.alias_spans&.first
        failure(
          code: "SPEC-YAML-ALIAS-001",
          message: "YAML aliases are disabled to prevent unsafe or amplified input",
          source_map: @map_result&.source_map,
          span: span
        )
      rescue Psych::DisallowedClass
        _tag, span = @map_result&.tag_spans&.first
        failure(
          code: "SPEC-YAML-TAG-001",
          message: "YAML object deserialization is disabled",
          source_map: @map_result&.source_map,
          span: span
        )
      rescue Encoding::InvalidByteSequenceError, Encoding::UndefinedConversionError => error
        failure(code: "SPEC-ENCODING-001", message: "input is not valid UTF-8: #{error.message}")
      rescue SystemStackError
        failure(
          code: "SPEC-DEPTH-001",
          message: "specification nesting exceeds the #{@max_structure_depth}-level limit",
          details: { maximum_depth: @max_structure_depth }
        )
      rescue Errno::ENOENT
        failure(code: "SPEC-IO-001", message: "specification file does not exist: #{@path}")
      rescue Errno::EACCES
        failure(code: "SPEC-IO-001", message: "specification file is not readable: #{@path}")
      rescue Errno::EISDIR
        failure(code: "SPEC-IO-001", message: "specification path is a directory: #{@path}")
      end

      private

      def read_source
        # An empty file reads as nil, which is a document with no root, not a crash.
        source = File.open(@path, "rb") { |file| file.read(@max_source_bytes + 1) } || "".b
        if source.bytesize > @max_source_bytes
          return failure(
            code: "SPEC-SIZE-001",
            message: "specification exceeds the #{@max_source_bytes}-byte input limit",
            details: { maximum_bytes: @max_source_bytes }
          )
        end
        @source_digest = Digest::SHA256.hexdigest(source)
        bom = "\xEF\xBB\xBF".b
        source = source.byteslice(bom.bytesize..) if source.start_with?(bom)
        source.force_encoding(Encoding::UTF_8)
        unless source.valid_encoding?
          return failure(code: "SPEC-ENCODING-001", message: "input is not valid UTF-8")
        end

        source
      end

      def validate_structure(document)
        nodes = 0
        stack = [[document, 0]]
        until stack.empty?
          value, depth = stack.pop
          nodes += 1
          if depth > @max_structure_depth
            return failure(
              code: "SPEC-DEPTH-001",
              message: "specification nesting exceeds the #{@max_structure_depth}-level limit",
              details: { maximum_depth: @max_structure_depth }
            )
          end
          if nodes > @max_structure_nodes
            return failure(
              code: "SPEC-NODES-001",
              message: "specification exceeds the #{@max_structure_nodes}-node structure limit",
              details: { maximum_nodes: @max_structure_nodes }
            )
          end

          case value
          when Hash
            value.each { |key, child| stack << [key, depth + 1] << [child, depth + 1] }
          when Array
            value.each { |child| stack << [child, depth + 1] }
          end
        end
        nil
      end

      # The first character that is not whitespace. A JSON document can only
      # start with `{` or `[`; nothing else has to be guessed at.
      JSON_OPENERS = ["{", "["].freeze

      def json_syntax?(source)
        JSON_OPENERS.include?(source[/\A\s*(.)/m, 1])
      end

      def read_json(source)
        document = parse_json(source)
        @map_result = safe_source_map(source)
        note_unmapped_source if @map_result.nil?
        document
      rescue JSON::ParserError => error
        # Flow-style YAML opens with a brace too. If the bytes are not JSON
        # after all, the YAML reading is the answer - and when that fails as
        # well, the caller is told that the input is neither.
        @json_error = error
        read_yaml(source)
      end

      def read_yaml(source)
        @map_result = Source::MapBuilder.call(source, file: @path)
        if @map_result.document_count != 1
          return failure(
            code: "SPEC-DOCUMENT-001",
            message: "an OpenAPI input must contain exactly one document; found #{@map_result.document_count}",
            source_map: @map_result.source_map
          )
        end

        parse_yaml(source)
      end

      # Spans come from Psych's syntax tree for both formats, because a JSON
      # document is usually also a YAML document. "Usually" is the whole
      # difficulty: when it is not, the map is dropped rather than the input,
      # and the loss is reported instead of quietly costing every excerpt in
      # the generated report.
      def safe_source_map(source)
        result = Source::MapBuilder.call(source, file: @path)
        result.document_count == 1 ? result : nil
      rescue Psych::SyntaxError, Psych::BadAlias, Psych::DisallowedClass
        nil
      end

      def note_unmapped_source
        @notes << Diagnostic.new(
          code: "SPEC-SOURCEMAP-001",
          severity: :info,
          message: "the JSON input cannot be read as YAML, so no source spans are available; " \
            "diagnostics and provenance carry pointers but no line numbers",
          details: { format: "json" }
        )
      end

      def parse_json(source)
        JSON.parse(
          source,
          create_additions: false,
          max_nesting: JSON_MAX_NESTING,
          allow_nan: false,
          symbolize_names: false
        )
      end

      def parse_yaml(source)
        Psych.safe_load(
          source,
          # Date and Time are what a bare YAML timestamp deserialises to. They
          # carry no code and no object graph, and refusing them rejects
          # ordinary specifications over an ordinary literal.
          permitted_classes: [Date, Time],
          permitted_symbols: [],
          aliases: false,
          filename: @path,
          fallback: nil,
          symbolize_names: false,
          freeze: false
        )
      end

      def normalize_hash_keys(value)
        case value
        when Hash
          value.each_with_object({}) do |(key, child), normalized|
            normalized[key.to_s] = normalize_hash_keys(child)
          end
        when Array
          value.map { |child| normalize_hash_keys(child) }
        else
          value
        end
      end

      def syntax_failure(error, format)
        failure(
          code: "SPEC-SYNTAX-001",
          message: "invalid #{format} syntax#{problem_location(error)}",
          span: span_for(error),
          details: { format: format.downcase }
        )
      end

      # The input opened like JSON, is not JSON, and is not YAML either. Naming
      # only the second failure would send the reader looking for a YAML bug in
      # a file that was meant to be JSON, so both readings are reported.
      def unreadable_failure(yaml_error)
        failure(
          code: "SPEC-SYNTAX-002",
          message: "input is neither valid JSON nor valid YAML#{problem_location(yaml_error)}",
          span: span_for(yaml_error),
          details: { attempted_formats: %w[json yaml] }
        )
      end

      def problem_location(error)
        line = error.respond_to?(:line) ? error.line : error.message.to_s[/\bline\s+(\d+)/i, 1]
        column = error.respond_to?(:column) ? error.column : error.message.to_s[/\bcolumn\s+(\d+)/i, 1]
        return "" if line.nil? && column.nil?

        " at #{[line && "line #{line}", column && "column #{column}"].compact.join(', ')}"
      end

      def span_for(error)
        Source::SourceSpan.new(
          file: @path,
          pointer: "",
          start_line: error.respond_to?(:line) ? error.line : nil,
          start_column: error.respond_to?(:column) ? error.column : nil
        )
      end

      def failure(code:, message:, source_map: nil, span: nil, details: {})
        source_map ||= Source::SourceMap.empty(file: @path)
        diagnostic = Diagnostic.new(
          code: code,
          severity: :error,
          message: message,
          pointer: span&.pointer,
          source_span: span,
          details: details
        )
        ParseResult.new(
          document: nil,
          source_map: source_map,
          diagnostics: @notes + [diagnostic],
          source_digest: @source_digest
        )
      end
    end
  end
end
