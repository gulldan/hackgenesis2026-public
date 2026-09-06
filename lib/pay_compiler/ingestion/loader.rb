# frozen_string_literal: true

require_relative "../source/json_pointer"
require_relative "diagnostic"
require_relative "operation_index"
require_relative "parser"
require_relative "reference_resolver"
require_relative "result"

module PayCompiler
  module Ingestion
    # Public ingestion API.
    #
    #   result = PayCompiler::Ingestion::Loader.call("provider.yaml")
    #   result.document
    #   result.source_map.span_for("/paths/~1payouts/post")
    #   result.operation_index["createPayout"]
    class Loader
      SUPPORTED_OPENAPI_VERSION = /\A3\.(?:0|1)(?:\.\d+)?(?:[-+][0-9A-Za-z.-]+)?\z/
      SUPPORTED_SWAGGER_VERSION = "2.0"

      class << self
        def call(path)
          new(path).call
        end
      end

      def initialize(path)
        @path = path
      end

      def call
        parsed = Parser.call(@path)
        unless parsed.document
          return Result.new(
            document: nil,
            source_map: parsed.source_map,
            diagnostics: parsed.diagnostics,
            operation_index: OperationIndex.empty,
            source_digest: parsed.source_digest
          )
        end

        diagnostics = parsed.diagnostics.dup
        diagnostics.concat(validate_document(parsed.document, parsed.source_map))

        resolved = ReferenceResolver.call(parsed.document, source_map: parsed.source_map)
        diagnostics.concat(resolved.diagnostics)

        indexed = OperationIndex.build(resolved.document, source_map: resolved.source_map)
        diagnostics.concat(indexed.diagnostics)

        Result.new(
          document: resolved.document,
          source_map: resolved.source_map,
          diagnostics: diagnostics,
          operation_index: indexed.index,
          source_digest: parsed.source_digest
        )
      end

      private

      def validate_document(document, source_map)
        unless document.is_a?(Hash)
          return [Diagnostic.new(
            code: "SPEC-ROOT-001",
            severity: :error,
            message: "OpenAPI document root must be an object",
            pointer: "",
            source_span: source_map.span_for("")
          )]
        end

        openapi_version = document["openapi"]
        swagger_version = document["swagger"]
        if document.key?("openapi") && document.key?("swagger")
          return [Diagnostic.new(
            code: "SPEC-VERSION-001",
            severity: :error,
            message: "expected exactly one API dialect marker, found both openapi and swagger",
            pointer: "",
            source_span: source_map.span_for(""),
            details: { openapi: openapi_version, swagger: swagger_version }
          )]
        end
        return [] if openapi_version.is_a?(String) && openapi_version.match?(SUPPORTED_OPENAPI_VERSION)
        return [] if swagger_version == SUPPORTED_SWAGGER_VERSION

        member = document.key?("swagger") ? "swagger" : "openapi"
        version = document[member]
        pointer = Source::JsonPointer.join("", member)
        [Diagnostic.new(
          code: "SPEC-VERSION-001",
          severity: :error,
          message: "expected OpenAPI 3.0/3.1 or Swagger 2.0, got #{version.inspect}",
          pointer: pointer,
          source_span: source_map.span_for(pointer),
          details: { detected_version: version }
        )]
      end
    end
  end
end
