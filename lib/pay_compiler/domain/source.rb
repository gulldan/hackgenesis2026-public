# frozen_string_literal: true

require_relative "immutable"

module PayCompiler
  module Domain
    Source = Data.define(:path, :pointer, :line, :column) do
      def initialize(path:, pointer:, line: nil, column: nil)
        super(path: path.to_s.freeze, pointer: pointer.to_s.freeze, line:, column:)
      end

      def to_h
        { path: path, pointer: pointer, line: line, column: column }.compact
      end
    end

    Provenance = Data.define(:rule, :decision, :source, :evidence, :note) do
      # `assumed` is not a weaker `inferred`: the compiler read the answer out
      # of the document, but out of text written about something wider than the
      # field, so the value only reaches the mappings through a recorded
      # assumption an operator can overrule.
      DECISIONS = %i[explicit inferred assumed unresolved].freeze

      def initialize(rule:, decision:, source:, evidence: {}, note: nil)
        normalized = decision.to_sym
        raise ArgumentError, "unknown decision: #{decision}" unless DECISIONS.include?(normalized)

        super(
          rule: rule.to_s.freeze, decision: normalized, source:,
          evidence: Immutable.deep_freeze(evidence || {}), note: note&.to_s&.freeze
        )
      end

      def to_h
        { rule: rule, decision: decision, source: source&.to_h, evidence: evidence, note: note }.compact
      end
    end
  end
end
