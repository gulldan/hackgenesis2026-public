# frozen_string_literal: true

require_relative "../indifferent"

module PayCompiler
  module Analysis
    class StatusVocabularyValidator
      class ResponseValidator
        def initialize(hir:, mir:, view:, evidence_resolver:, reporter:)
          @hir = hir
          @mir = mir
          @view = view
          @evidence_resolver = evidence_resolver
          @reporter = reporter
        end

        def call
          consumptions = []
          http_requests.each do |procedure, request|
            arguments = request.arguments
            role = Indifferent.read(arguments, :role)&.to_sym
            next unless RESPONSE_ROLES.include?(role)

            operation = operation_by_id(Indifferent.read(arguments, :operation_id))
            next unless operation

            response_paths = Indifferent.read(arguments, :response_paths)
            status_path = Indifferent.read(response_paths, :status).to_s
            success_statuses = Array(Indifferent.read(arguments, :success_statuses)).map(&:to_s)
            pairs = response_pairs(operation).select do |status, _response|
              success_statuses.include?(status.to_s)
            end
            if status_path.empty?
              status_path = inferred_missing_path(operation, role, pairs)
              next unless status_path
            end

            pairs.each do |status, response|
              base = "#{operation.source&.pointer}/responses/#{view.escape(status)}"
              schema, schema_pointer = response_schema(response, base)
              evidence = if schema
                           evidence_resolver.path_evidence(schema, status_path.split("."), schema_pointer)
                         else
                           evidence_resolver.absent(base)
                         end
              consumptions << Consumption.new(
                operation: operation,
                path: status_path,
                evidence: evidence,
                procedure: procedure.name.to_s,
                response_status: status.to_s
              )
            end
          end

          validate_consumptions(consumptions)
        end

        private

        attr_reader :hir, :mir, :view, :evidence_resolver, :reporter

        def validate_consumptions(consumptions)
          consumptions.each do |consumption|
            unless consumption.evidence.present
              reporter.report_missing_status_path(
                consumption.operation,
                consumption.path,
                consumption.evidence,
                procedure: consumption.procedure,
                response_status: consumption.response_status
              )
              next
            end
            next if consumption.evidence.closed
            next if inherited_closed_vocabulary?(consumption, consumptions)
            next if closed_on_the_same_resource?(consumption, consumptions)

            reporter.report_open_vocabulary(
              consumption.operation,
              consumption.path,
              consumption.evidence,
              procedure: consumption.procedure,
              response_status: consumption.response_status
            )
          end
        end

        def http_requests
          Array(mir&.procedures).flat_map do |procedure|
            procedure.instructions.filter_map do |instruction|
              [procedure, instruction] if instruction.opcode == :http_request
            end
          end
        end

        def operation_by_id(id)
          hir.operations.find { |operation| operation.id.to_s == id.to_s }
        end

        def response_pairs(operation)
          operation.responses.is_a?(Hash) ? operation.responses.sort_by { |status, _response| status.to_s } : []
        end

        def inferred_missing_path(operation, role, responses)
          candidates = responses.filter_map do |status, _response|
            IR::ResponsePathResolver.new(hir).call(operation, success_statuses: [status]).fetch(:status)
          end
          return nil if role == :create && candidates.empty?
          return "status" if candidates.empty?

          candidates.min_by do |path|
            segments = path.split(".")
            [
              StatusInference::STATUS_NAMES.index(segments.last) || StatusInference::STATUS_NAMES.length,
              segments.length,
              path
            ]
          end
        end

        def response_schema(response, pointer)
          if response.is_a?(Hash) && response.key?("schema")
            return [response["schema"], "#{pointer}/schema"]
          end
          if response.is_a?(Hash) && (response.key?("properties") || COMPOSITIONS.any? { |key| response.key?(key) })
            return [response, pointer]
          end

          view.body_schema(response, pointer: pointer)
        end

        # The read of the resource describes it over its whole life; the
        # acknowledgement of the create describes one moment of it. So a closed
        # enum on the polled resource is the vocabulary of that field, and the
        # create response that repeats the field bare adds no second vocabulary
        # to bound - the integration executes one status map either way, and a
        # value outside it still reaches the generated handler's unknown-state
        # branch rather than a wrong transition. Demanding the enum be repeated
        # on every response blocks a release on a redundancy nobody can add to a
        # third-party document, and no decision can answer it either, which is a
        # dead end rather than a requirement.
        #
        # The inference runs only in that direction. A create that enumerates
        # the states a resource can be created *in* says nothing about the states
        # it later reaches, which is why the reverse stays reported.
        RESOURCE_READER = :status
        INHERITS_FROM_READER = %i[create follow_up].freeze

        def closed_on_the_same_resource?(consumption, consumptions)
          return false unless INHERITS_FROM_READER.include?(consumption.operation.role)

          family = resource_family(consumption.operation)
          return false unless family

          vocabularies = consumptions.select do |candidate|
            candidate.operation.role == RESOURCE_READER && candidate.evidence.closed &&
              candidate.path == consumption.path && resource_family(candidate.operation) == family
          end.map { |candidate| candidate.evidence.vocabulary.map(&:to_s).sort }.uniq
          vocabularies.one? && full_lifecycle?(vocabularies.first)
        end

        def inherited_closed_vocabulary?(consumption, consumptions)
          evidence = consumption.evidence
          type = scalar_type(evidence)
          family = resource_family(consumption.operation)
          return false unless evidence.present && type == "integer" && family
          return false unless consumption.path == "state" && %i[status follow_up].include?(consumption.operation.role)

          create = hir.operations.find do |operation|
            operation.role == :create && resource_family(operation) == family
          end
          return false unless create && explicit_follow_up_flow?(create, family)

          related = consumptions.select do |candidate|
            candidate.path == consumption.path &&
              scalar_type(candidate.evidence) == type &&
              resource_family(candidate.operation) == family
          end
          return false unless %i[follow_up status].all? do |role|
            related.any? { |candidate| candidate.operation.role == role }
          end

          closed = related.select { |candidate| candidate.evidence.closed }
          return false if closed.empty?

          vocabularies = closed.map { |candidate| candidate.evidence.vocabulary.map(&:to_s).sort }.uniq
          return false unless vocabularies.one?

          declared = closed.find do |candidate|
            candidate.operation.id == create.id &&
              candidate.evidence.contract_vocabulary == vocabularies.first
          end
          return false unless declared

          full_lifecycle?(vocabularies.first)
        end

        def explicit_follow_up_flow?(create, family)
          mappings = hir.respond_to?(:mappings) ? hir.mappings : {}
          flow = Indifferent.read(mappings, :flow)
          Array(Indifferent.read(flow, :steps)).any? do |step|
            next false unless Indifferent.read(step, :source_operation_id).to_s == create.id.to_s

            follow_up = hir.operations.find do |operation|
              operation.id.to_s == Indifferent.read(step, :operation_id).to_s
            end
            follow_up&.role == :follow_up && resource_family(follow_up) == family
          end
        end

        def scalar_type(evidence)
          types = evidence.types.uniq
          return unless types.one? && %w[string integer number].include?(types.first)

          types.first
        end

        def resource_family(operation)
          create = hir.operations.find { |candidate| candidate.role == :create }
          return unless create

          base = path_segments(create.path)
          current = path_segments(operation.path)
          return unless current.first(base.length) == base
          return base.join("/") if operation.id == create.id

          remainder = current.drop(base.length)
          case operation.role
          when :status
            return unless remainder.first.to_s.match?(/\A\{[^}]+\}\z/)
            return unless remainder.length == 1 || (remainder.length == 2 && remainder.last.match?(/\Astatus\z/i))
          when :follow_up
            return unless flow_links?(create, operation)
            return unless remainder.first.to_s.match?(/\A\{[^}]+\}\z/) && remainder.length >= 2
          else
            return
          end
          base.join("/")
        end

        def flow_links?(create, operation)
          mappings = hir.respond_to?(:mappings) ? hir.mappings : {}
          flow = Indifferent.read(mappings, :flow)
          Array(Indifferent.read(flow, :steps)).any? do |step|
            Indifferent.read(step, :operation_id).to_s == operation.id.to_s &&
              Indifferent.read(step, :source_operation_id).to_s == create.id.to_s
          end
        end

        def path_segments(path)
          path.to_s.split("/").reject(&:empty?)
        end

        def full_lifecycle?(vocabulary)
          mappings = hir.respond_to?(:mappings) ? hir.mappings : {}
          statuses = Indifferent.read(mappings, :statuses)
          return false unless statuses.is_a?(Hash)

          targets = vocabulary.map do |value|
            mapped = Indifferent.read(statuses, value.to_s).to_s
            return false if mapped.empty? || mapped == "unresolved"

            mapped
          end.uniq
          %w[in_progress approved rejected].all? { |target| targets.include?(target) }
        end
      end
    end
  end
end
