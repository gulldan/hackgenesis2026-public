# frozen_string_literal: true

require_relative "../indifferent"

module PayCompiler
  module Analysis
    class StatusVocabularyValidator
      class CallbackValidator
        def initialize(hir:, mir:, view:, evidence_resolver:, reporter:)
          @hir = hir
          @mir = mir
          @view = view
          @evidence_resolver = evidence_resolver
          @reporter = reporter
        end

        def call
          operation = hir.operations.find { |candidate| candidate.inbound? && candidate.role == :callback }
          procedure = mir&.procedure(:process_callback)
          return unless operation && procedure

          definitions = procedure.instructions.to_h { |instruction| [instruction.result.to_s, instruction] }
          status = definitions["%provider_status"]
          return unless status

          schema, schema_pointer = callback_schema(operation)
          return unless schema

          case status.opcode
          when :extract
            path = Indifferent.read(status.arguments, :path).to_s
            evidence = evidence_resolver.path_evidence(schema, path.split("."), schema_pointer)
            reporter.report_open_vocabulary(operation, path, evidence, procedure: procedure.name.to_s)
          when :derive_status
            event = definitions[Indifferent.read(status.arguments, :input).to_s]
            return unless event&.opcode == :extract

            validate_callback_event(operation, procedure, event, schema, schema_pointer)
          when :const
            event = definitions["%provider_event"]
            validate_callback_event(operation, procedure, event, schema, schema_pointer) if event&.opcode == :extract
          end
        end

        private

        attr_reader :hir, :mir, :view, :evidence_resolver, :reporter

        def validate_callback_event(operation, procedure, event, schema, schema_pointer)
          path = Indifferent.read(event.arguments, :path).to_s
          evidence = evidence_resolver.path_evidence(schema, path.split("."), schema_pointer)
          reporter.report_open_vocabulary(
            operation,
            path,
            evidence,
            procedure: procedure.name.to_s,
            derived_from: "event"
          )
        end

        def callback_schema(operation)
          definition = view.at(operation.source.pointer)
          request_pointer = "#{operation.source.pointer}/requestBody"
          schema, pointer = view.body_schema(Indifferent.read(definition, :requestBody), pointer: request_pointer)
          return [schema, pointer] if schema

          [operation.request_schema, request_pointer]
        rescue DocumentView::UnresolvedReference
          [operation.request_schema, "#{operation.source&.pointer}/requestBody"]
        end
      end
    end
  end
end
