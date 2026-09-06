# frozen_string_literal: true

module PayCompiler
  module Ingestion
    class Result
      attr_reader :document, :source_map, :diagnostics, :operation_index, :source_digest

      def initialize(document:, source_map:, diagnostics:, operation_index:, source_digest: nil)
        @document = document
        @source_map = source_map
        @diagnostics = diagnostics.freeze
        @operation_index = operation_index
        @source_digest = source_digest&.to_s&.freeze
        freeze
      end

      def success?
        !document.nil? && diagnostics.none?(&:error?)
      end

      # A parsed, supported document can still contain invalid operations or
      # components that are unrelated to the payment contract. Keep those
      # diagnostics as release-blocking errors, but let later stages select and
      # verify the usable portion of the document.
      def processable?
        !document.nil? && diagnostics.none? do |diagnostic|
          %w[SPEC-ROOT-001 SPEC-VERSION-001].include?(diagnostic.code)
        end
      end

      def failure?
        !success?
      end
    end
  end
end
