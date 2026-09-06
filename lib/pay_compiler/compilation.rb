# frozen_string_literal: true

require_relative "domain/immutable"

module PayCompiler
  Compilation = Data.define(
    :provider_name, :source_path, :spec_digest, :profile, :hir, :mir,
    :operations, :mappings, :diagnostics, :provenance, :metadata, :source_map
  ) do
    UNRESOLVED_DECISION_CODES = %w[
      MONEY-FORMAT-UNRESOLVED
      MONEY-UNIT-UNRESOLVED
      STATUS-UNMAPPED-001
    ].freeze

    # `source_map` is the map ingestion already built, carried rather than
    # rebuilt: the HTML report needs pointer spans that only exist after $ref
    # expansion, and re-reading the specification to get them pays for the whole
    # parse a second time.
    def initialize(provider_name:, source_path:, spec_digest:, profile:, hir:, mir:, operations:, mappings:, diagnostics:, provenance:, metadata: {}, source_map: nil)
      super(
        provider_name: provider_name.to_s.freeze,
        source_path: File.expand_path(source_path).freeze,
        spec_digest: spec_digest.to_s.freeze,
        profile:,
        hir:,
        mir:,
        operations: Domain::Immutable.deep_freeze(Array(operations)),
        mappings: Domain::Immutable.deep_freeze(mappings || {}),
        diagnostics: Domain::Immutable.deep_freeze(Array(diagnostics)),
        provenance: Domain::Immutable.deep_freeze(Array(provenance)),
        metadata: Domain::Immutable.deep_freeze(metadata || {}),
        source_map: source_map
      )
    end

    # An open decision, not merely the finding that raised one. A finding the
    # resolver settled by a stated assumption is kept in the report as
    # information - the specification still does not say - but the decision it
    # asked for has an answer, so it no longer holds the release.
    def unresolved?
      diagnostics.any? do |diagnostic|
        UNRESOLVED_DECISION_CODES.include?(diagnostic.code) && diagnostic.severity != :info
      end
    end
  end
end
