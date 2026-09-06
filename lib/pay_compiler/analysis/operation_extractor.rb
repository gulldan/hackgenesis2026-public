# frozen_string_literal: true

require_relative "../ingestion/operation_index"

module PayCompiler
  module Analysis
    class OperationExtractor
      HTTP_METHODS = Ingestion::OperationIndex::HTTP_METHODS
      INBOUND_METHODS = %w[post put patch].freeze

      attr_reader :role_provenance
    end
  end
end

require_relative "operation_extractor/operation_collector"
require_relative "operation_extractor/role_classifier"
require_relative "operation_extractor/operation_fact_builder"

module PayCompiler
  module Analysis
    class OperationExtractor
      def initialize(document:, source_path:, diagnostics:)
        @source_path = source_path
        @diagnostics = diagnostics
        @view = DocumentView.new(document, diagnostics: diagnostics)
        @collector = OperationCollector.new(
          document: document,
          source_path: source_path,
          diagnostics: diagnostics,
          view: view
        )
        @role_provenance = [].freeze
      end

      def call
        collected = collector.call
        result = RoleClassifier.new(
          operations: collected.operations,
          definition_facts: collected.definition_facts,
          view: view,
          source_path: source_path,
          diagnostics: diagnostics
        ).call
        @role_provenance = result.provenance
        result.operations
      end

      private

      attr_reader :source_path, :diagnostics, :view, :collector
    end
  end
end
