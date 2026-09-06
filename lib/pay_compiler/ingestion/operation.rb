# frozen_string_literal: true

module PayCompiler
  module Ingestion
    class Operation
      attr_reader :operation_id,
        :key,
        :method,
        :path,
        :kind,
        :pointer,
        :source_span,
        :definition,
        :success_response_codes

      def initialize(operation_id:, key:, method:, path:, kind:, pointer:, source_span:, definition:,
                     success_response_codes:)
        @operation_id = operation_id
        @key = key.freeze
        @method = method.freeze
        @path = path.freeze
        @kind = kind
        @pointer = pointer.freeze
        @source_span = source_span
        @definition = definition
        @success_response_codes = success_response_codes.freeze
        freeze
      end
    end
  end
end
