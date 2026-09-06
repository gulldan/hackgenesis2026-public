# frozen_string_literal: true

module PayCompiler
  module Analysis
    class StatusVocabularyValidator
      class Reporter
        def initialize(diagnostics:, source_map:)
          @diagnostics = diagnostics
          @source_map = source_map
          @reported = {}
        end

        def report_open_vocabulary(operation, path, evidence, **extra)
          return unless evidence.present && !evidence.closed

          pointer = canonical_pointer(evidence.pointer)
          key = [operation.id.to_s, path, pointer]
          return if reported[key]

          reported[key] = true
          # A vocabulary the document shows without declaring is still a
          # vocabulary. It cannot bound the provider - the generated service
          # keeps its unknown-status branch either way - but it is enough to
          # compile a status map from and to say where every value came from,
          # which is a stated reading rather than a release blocked on a
          # redundancy nobody can add to a third-party document. With no such
          # evidence at all there is nothing to read and the finding stands.
          recovered = evidence.recovered.map(&:to_s).uniq.sort
          diagnostics.add(
            DIAGNOSTIC_CODE, recovered.empty? ? :error : :info,
            if recovered.empty?
              "Status path #{path.inspect} consumed by #{operation.id} has no closed provider vocabulary"
            else
              "Status path #{path.inspect} consumed by #{operation.id} declares no enum; its vocabulary was " \
                "read from the document's own examples and prose: #{recovered.join(', ')}"
            end,
            pointer: pointer,
            details: {
              operation_id: operation.id.to_s,
              role: operation.role.to_s,
              path: path,
              recovered_vocabulary: recovered
            }.merge(extra)
          )
        end

        def report_missing_status_path(operation, path, evidence, **extra)
          pointer = canonical_pointer(evidence.pointer)
          key = [MISSING_DIAGNOSTIC_CODE, operation.id.to_s, path, pointer]
          return if reported[key]

          reported[key] = true
          diagnostics.add(
            MISSING_DIAGNOSTIC_CODE, :error,
            "Status path #{path.inspect} consumed by #{operation.id} is missing from a successful response",
            pointer: pointer,
            details: {
              operation_id: operation.id.to_s,
              role: operation.role.to_s,
              path: path
            }.merge(extra)
          )
        end

        private

        attr_reader :diagnostics, :source_map, :reported

        def canonical_pointer(pointer)
          span = source_map&.span_for(pointer, nearest: false)
          origin = span&.pointer.to_s
          return pointer if origin.empty?

          origin.start_with?("#") ? origin : "##{origin}"
        end
      end
    end
  end
end
