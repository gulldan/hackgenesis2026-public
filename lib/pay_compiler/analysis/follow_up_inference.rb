# frozen_string_literal: true

module PayCompiler
  module Analysis
    # Binds a provider operation that the specification explicitly makes the
    # second phase of creation. The inference is deliberately narrow: an
    # arbitrary capture/approve endpoint is a business decision, not something
    # a compiler may call merely because its path looks related.
    class FollowUpInference
      ACTIONS = %w[confirm commit execute submit activate].freeze
      WRITE_METHODS = %w[POST PUT PATCH].freeze

      def initialize(document:, operations:, diagnostics:)
        @operations = operations
        @diagnostics = diagnostics
        @view = DocumentView.new(document, diagnostics: diagnostics)
      end

      def call
        create = operations.find { |operation| operation.role == :create }
        candidates = operations.select { |operation| operation.role == :follow_up }
        return empty_flow if candidates.empty?

        steps = candidates.filter_map { |operation| infer_step(create, operation) }
        {
          placement: :create_request,
          steps: steps.sort_by { |step| [step.fetch(:order), step.fetch(:operation_id)] }.freeze
        }.freeze
      end

      private

      attr_reader :operations, :diagnostics, :view

      def empty_flow
        { placement: :create_request, steps: [].freeze }.freeze
      end

      def infer_step(create, operation)
        action = inferred_action(operation)
        return unless create && action && explicit_sequence?(create.summary, action)

        relation = related_path(create, operation)
        provider_id_path = relation && response_path(create, relation.fetch(:parameter))
        reason = unsupported_reason(create, operation, relation, provider_id_path)
        return report_unresolved(operation, reason) if reason

        {
          operation_id: operation.id,
          source_operation_id: create.id,
          path_bindings: {
            relation.fetch(:parameter) => {
              response: create.id,
              path: provider_id_path
            }.freeze
          }.freeze,
          order: explicit_order(create.summary, relation.fetch(:action)),
          evidence: "#{create.id} explicitly requires #{relation.fetch(:action)} after creation"
        }.freeze
      end

      def unsupported_reason(create, operation, relation, provider_id_path)
        return "the operation is not a supported bodyless write under the create resource" unless relation
        return "the create response does not expose path parameter #{relation.fetch(:parameter)}" unless provider_id_path
        return "the follow-up request has required body fields" if required_request_body?(operation)

        nil
      end

      def inferred_action(operation)
        text = [operation.id, operation.path.split("/").last].join(" ")
        ACTIONS.find { |action| text.match?(/#{Regexp.escape(action)}/i) }
      end

      def related_path(create, operation)
        return nil unless create && WRITE_METHODS.include?(operation.method)

        prefix = create.path.to_s.sub(%r{/+\z}, "")
        match = operation.path.to_s.match(
          %r!\A#{Regexp.escape(prefix)}/\{([^}/]+)\}/(#{ACTIONS.join('|')})/?\z!i
        )
        return nil unless match

        parameter = match[1]
        declaration = operation.parameters.find do |item|
          item.is_a?(Hash) && item["in"].to_s == "path" && item["name"].to_s == parameter
        end
        return nil unless declaration && declaration["required"] == true

        { parameter: parameter, action: match[2].downcase }.freeze
      end

      def required_request_body?(operation)
        schema = view.resolve_or_self(operation.request_schema)
        schema.is_a?(Hash) && Array(schema["required"]).any?
      end

      def explicit_sequence?(text, action)
        escaped = Regexp.escape(action)
        variants = "#{escaped}(?:ed|ing|ation)?"
        normalized = text.to_s.gsub(/\s+/, " ")
        normalized.match?(/\b(?:not|never)\b.{0,160}\b(?:until|before)\b.{0,100}\b#{variants}\b/i) ||
          normalized.match?(/\bmust\b.{0,140}\b#{variants}\b/i) ||
          normalized.match?(/\b(?:then|after(?:wards)?)\b.{0,100}\b(?:call|invoke|#{variants})\b/i)
      end

      def explicit_order(text, action)
        index = text.to_s.downcase.index(action).to_i
        index.zero? ? 1 : index
      end

      def response_path(operation, name)
        operation.responses.sort_by { |status, _response| status.to_s }.each do |status, response|
          next unless status.to_s.match?(/\A2\d\d\z/)

          response_pointer = "#{operation.source.pointer}/responses/#{view.escape(status)}"
          resolved_response = view.resolve_or_self(response)
          if resolved_response.is_a?(Hash) && resolved_response.key?("schema")
            schema = resolved_response["schema"]
            pointer = "#{response_pointer}/schema"
          else
            schema, pointer = view.body_schema(response, pointer: response_pointer)
          end
          paths = []
          view.each_property(schema, pointer: pointer) do |property_name, _property, property_pointer, _parent|
            next unless property_name.to_s == name.to_s

            marker = "/properties/"
            paths << property_pointer.split(marker).drop(1).map do |part|
              part.split("/").first.to_s.gsub("~1", "/").gsub("~0", "~")
            end.join(".")
          end
          path = paths.reject(&:empty?).min_by { |candidate| [candidate.count("."), candidate] }
          return path if path
        end
        nil
      end

      def report_unresolved(operation, reason)
        diagnostics.add(
          "FLOW-MULTISTEP-001", :error,
          "Follow-up operation #{operation.id} cannot be placed safely in create_request: #{reason}",
          pointer: operation.source.pointer,
          details: { method: operation.method, path: operation.path, reason: reason }
        )
        nil
      end
    end
  end
end
