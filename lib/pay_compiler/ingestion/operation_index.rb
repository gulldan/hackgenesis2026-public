# frozen_string_literal: true

require_relative "../source/json_pointer"
require_relative "diagnostic"
require_relative "operation"

module PayCompiler
  module Ingestion
    # Immutable index of HTTP operations from paths, OpenAPI 3.1 webhooks, and
    # OpenAPI 3.0 callbacks.
    class OperationIndex
      HTTP_METHODS = %w[get put post delete options head patch trace].freeze
      BuildResult = Struct.new(:index, :diagnostics, keyword_init: true)

      class << self
        def empty
          new([])
        end

        def build(document, source_map:)
          Builder.new(document, source_map: source_map).call
        end
      end

      def initialize(operations)
        @operations = operations.freeze
        @by_id = operations.each_with_object({}) do |operation, index|
          next unless operation.operation_id

          (index[operation.operation_id] ||= []) << operation
        end.transform_values(&:freeze).freeze
        @by_key = operations.to_h { |operation| [operation.key, operation] }.freeze
        freeze
      end

      def [](identifier)
        matches = @by_id[identifier.to_s]
        return matches.first if matches&.one?

        @by_key[identifier.to_s]
      end

      def by_id(operation_id)
        @by_id.fetch(operation_id.to_s, EMPTY).dup
      end

      def fetch(identifier)
        self[identifier] || raise(KeyError, "operation not found: #{identifier}")
      end

      def size
        @operations.size
      end

      def empty?
        @operations.empty?
      end

      EMPTY = [].freeze
      private_constant :EMPTY

      class Builder
        def initialize(document, source_map:)
          @document = document
          @source_map = source_map
          @operations = []
          @diagnostics = []
        end

        def call
          unless @document.is_a?(Hash)
            return BuildResult.new(index: OperationIndex.empty, diagnostics: [].freeze)
          end

          scan_container(@document["paths"], "/paths", :path)
          scan_container(@document["webhooks"], "/webhooks", :webhook)
          diagnose_duplicate_ids

          BuildResult.new(
            index: OperationIndex.new(@operations),
            diagnostics: @diagnostics.freeze
          )
        end

        private

        def scan_container(container, container_pointer, kind)
          return unless container.is_a?(Hash)

          container.each do |route, path_item|
            next unless path_item.is_a?(Hash)

            path_pointer = Source::JsonPointer.join(container_pointer, route)
            scan_path_item(path_item, route.to_s, path_pointer, kind)
          end
        end

        def scan_path_item(path_item, route, path_pointer, kind)
          HTTP_METHODS.each do |method|
            definition = path_item[method]
            next unless definition.is_a?(Hash)

            operation_pointer = Source::JsonPointer.join(path_pointer, method)
            add_operation(definition, route, method, operation_pointer, kind)
            scan_callbacks(definition["callbacks"], operation_pointer, route, method)
          end
        end

        def scan_callbacks(callbacks, parent_pointer, parent_route, parent_method)
          return unless callbacks.is_a?(Hash)

          callbacks.each do |callback_name, callback|
            next unless callback.is_a?(Hash)

            callback_pointer = Source::JsonPointer.join(
              Source::JsonPointer.join(parent_pointer, "callbacks"),
              callback_name
            )

            callback.each do |expression, path_item|
              next unless path_item.is_a?(Hash)

              expression_pointer = Source::JsonPointer.join(callback_pointer, expression)
              route = "#{parent_method.upcase} #{parent_route} callback #{callback_name}:#{expression}"
              scan_path_item(path_item, route, expression_pointer, :callback)
            end
          end
        end

        def add_operation(definition, route, method, pointer, kind)
          operation_id = normalized_operation_id(definition["operationId"])
          success_codes = success_response_codes(definition["responses"])
          key = operation_id || synthetic_key(kind, method, route)

          operation = Operation.new(
            operation_id: operation_id,
            key: key,
            method: method,
            path: route,
            kind: kind,
            pointer: pointer,
            source_span: @source_map.span_for(pointer),
            definition: definition,
            success_response_codes: success_codes
          )
          @operations << operation

          diagnose_missing_operation_id(operation) unless operation_id
          diagnose_missing_success_response(operation) if success_codes.empty?
        end

        def normalized_operation_id(value)
          return nil unless value.is_a?(String)

          stripped = value.strip
          stripped.empty? ? nil : stripped
        end

        def success_response_codes(responses)
          return [] unless responses.is_a?(Hash)

          responses.keys.map(&:to_s).select do |code|
            code.match?(/\A2(?:\d{2}|XX)\z/i)
          end.sort
        end

        def synthetic_key(kind, method, route)
          "#{kind}:#{method.upcase}:#{route}"
        end

        def diagnose_missing_operation_id(operation)
          @diagnostics << Diagnostic.new(
            code: "SPEC-OPERATION-ID-001",
            severity: :warning,
            message: "operation has no operationId; using deterministic key #{operation.key.inspect}",
            pointer: operation.pointer,
            source_span: operation.source_span,
            details: { operation_key: operation.key }
          )
        end

        def diagnose_missing_success_response(operation)
          responses_pointer = Source::JsonPointer.join(operation.pointer, "responses")
          @diagnostics << Diagnostic.new(
            code: "SPEC-RESPONSE-001",
            severity: :error,
            message: "operation #{operation.key.inspect} declares no 2xx success response",
            pointer: responses_pointer,
            source_span: @source_map.span_for(responses_pointer),
            details: { operation_key: operation.key }
          )
        end

        def diagnose_duplicate_ids
          @operations.group_by(&:operation_id).each do |operation_id, matches|
            next if operation_id.nil? || matches.length < 2

            first = matches.first
            matches.drop(1).each do |duplicate|
              pointer = Source::JsonPointer.join(duplicate.pointer, "operationId")
              @diagnostics << Diagnostic.new(
                code: "SPEC-OPERATION-ID-002",
                severity: :error,
                message: "duplicate operationId #{operation_id.inspect}",
                pointer: pointer,
                source_span: @source_map.span_for(pointer),
                details: {
                  operation_id: operation_id,
                  first_pointer: first.pointer,
                  first_location: first.source_span&.location
                }
              )
            end
          end
        end
      end
    end
  end
end
