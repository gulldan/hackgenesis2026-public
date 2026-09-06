# frozen_string_literal: true

module PayCompiler
  module Analysis
    class StatusVocabularyValidator
      DIAGNOSTIC_CODE = "STATUS-VOCAB-OPEN-001"
      MISSING_DIAGNOSTIC_CODE = "STATUS-PATH-MISSING-001"
      RESPONSE_ROLES = %i[create status follow_up].freeze
      COMPOSITIONS = %w[allOf oneOf anyOf].freeze
      NUMBERED_VALUE = /(?:\A|[,.;]\s*)(-?\d+)\s*=\s*([a-z][a-z _-]*)/i

      # +recovered+ holds the status words the document shows without declaring
      # them - an `x-enum*` extension, an example, a "Possible values:" list. It
      # is never merged into +vocabulary+ and never makes the path +closed+: a
      # vocabulary nobody declared cannot bound the provider, it can only say
      # what was read.
      PathEvidence = Data.define(:present, :closed, :pointer, :vocabulary, :types, :contract_vocabulary, :recovered) do
        def initialize(present:, closed:, pointer:, vocabulary:, types:, contract_vocabulary:, recovered: [])
          super
        end
      end
      Consumption = Data.define(:operation, :path, :evidence, :procedure, :response_status)
    end
  end
end

require_relative "status_vocabulary_validator/evidence_resolver"
require_relative "status_vocabulary_validator/reporter"
require_relative "status_vocabulary_validator/response_validator"
require_relative "status_vocabulary_validator/callback_validator"

module PayCompiler
  module Analysis
    class StatusVocabularyValidator
      def initialize(document:, hir:, mir:, diagnostics:, source_map: nil)
        view = DocumentView.new(document)
        evidence_resolver = EvidenceResolver.new(view)
        reporter = Reporter.new(diagnostics: diagnostics, source_map: source_map)
        @response_validator = ResponseValidator.new(
          hir: hir,
          mir: mir,
          view: view,
          evidence_resolver: evidence_resolver,
          reporter: reporter
        )
        @callback_validator = CallbackValidator.new(
          hir: hir,
          mir: mir,
          view: view,
          evidence_resolver: evidence_resolver,
          reporter: reporter
        )
        @diagnostics = diagnostics
      end

      def call
        response_validator.call
        callback_validator.call
        diagnostics
      end

      private

      attr_reader :response_validator, :callback_validator, :diagnostics
    end
  end
end
