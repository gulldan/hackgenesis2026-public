# frozen_string_literal: true

require_relative "../safety/auditor"

module PayCompiler
  module Application
    class ReleasePolicy
      Assessment = Data.define(:report, :diagnostics) do
        def manifest
          ReleasePolicy.manifest_for(report)
        end
      end

      class << self
        def manifest_for(report)
          {
            status: report.status,
            counts: report.counts,
            findings: report.findings.reject(&:clear?).map(&:code)
          }.freeze
        end
      end

      def initialize(auditor: Safety::Auditor)
        @auditor = auditor
      end

      def call(compilation, strict: false)
        report = auditor.call(compilation)
        diagnostics = if report.unsafe?
                        [diagnostic(
                          "COMPILE-SAFETY-001",
                          "Payment safety audit rejected the integration: #{report.summary}",
                          report
                        )]
                      elsif strict && report.manual_review_required?
                        [diagnostic(
                          "COMPILE-SAFETY-REVIEW-001",
                          "Strict compilation requires every payment safety rule to pass: #{report.summary}",
                          report
                        )]
                      else
                        []
                      end
        Assessment.new(report: report, diagnostics: diagnostics.freeze)
      end

      private

      attr_reader :auditor

      def diagnostic(code, message, report)
        Diagnostics::Diagnostic.new(
          code: code,
          severity: :error,
          message: message,
          details: ReleasePolicy.manifest_for(report)
        )
      end
    end
  end
end
