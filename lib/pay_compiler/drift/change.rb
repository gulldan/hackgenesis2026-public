# frozen_string_literal: true

module PayCompiler
  # Semantic drift between two compiled versions of the same integration.
  #
  # A textual diff of two OpenAPI files answers "which bytes moved". The
  # question an integration owner has before an upgrade is different: "which of
  # my assumptions stopped holding, and what breaks if I deploy this?" Drift
  # therefore compares two `Compilation` values - resolved operations, status
  # vocabulary, money model, auth and callback contract - and reports changes in
  # the platform's own terms. A raised minimum is reported as
  # "1000 RUB -> 2500 RUB", never as "100000 -> 250000", because nobody
  # approves a limit change in the provider's minor units.
  module Drift
    # Data.define evaluates its block in the enclosing lexical scope, so these
    # belong to the module rather than to the value class.
    SEVERITIES = %i[breaking risky compatible].freeze
    SEVERITY_ORDER = { breaking: 0, risky: 1, compatible: 2 }.freeze
    ABSENT = "(absent)"

    # One diagnostic code per family, so `paycompiler explain` can describe a
    # change the same way it describes a compiler diagnostic.
    CHANGE_CODES = {
      operation_added: "DRIFT-SURFACE-001",
      operation_removed: "DRIFT-SURFACE-001",
      operation_moved: "DRIFT-SURFACE-001",
      operation_role_changed: "DRIFT-SURFACE-001",
      provider_status_added: "DRIFT-STATUS-001",
      provider_status_removed: "DRIFT-STATUS-001",
      provider_status_remapped: "DRIFT-STATUS-001",
      field_required_added: "DRIFT-CONTRACT-001",
      field_required_removed: "DRIFT-CONTRACT-001",
      parameter_added_required: "DRIFT-CONTRACT-001",
      parameter_added_optional: "DRIFT-CONTRACT-001",
      parameter_required_added: "DRIFT-CONTRACT-001",
      parameter_required_removed: "DRIFT-CONTRACT-001",
      parameter_removed: "DRIFT-CONTRACT-001",
      money_threshold_changed: "DRIFT-LIMIT-001",
      constraint_tightened: "DRIFT-LIMIT-001",
      constraint_relaxed: "DRIFT-LIMIT-001",
      money_unit_changed: "DRIFT-MONEY-001",
      auth_scheme_changed: "DRIFT-AUTH-001",
      callback_signature_changed: "DRIFT-SIGN-001",
      callback_support_changed: "DRIFT-SIGN-001",
      callback_correlation_changed: "DRIFT-SIGN-001",
      enum_value_added: "DRIFT-ENUM-001",
      enum_value_removed: "DRIFT-ENUM-001"
    }.freeze

    DEFAULT_CHANGE_CODE = "DRIFT-OTHER-001"

    Change = Data.define(:kind, :severity, :subject, :before, :after, :pointer, :remediation) do
      def initialize(kind:, severity:, subject:, before: nil, after: nil, pointer: nil, remediation: nil)
        normalized = severity.to_sym
        raise ArgumentError, "unknown drift severity: #{severity.inspect}" unless SEVERITIES.include?(normalized)

        location = pointer.to_s
        super(
          kind: kind.to_sym,
          severity: normalized,
          subject: subject.to_s,
          before: normalize_value(before),
          after: normalize_value(after),
          pointer: location.empty? ? nil : location,
          remediation: remediation.nil? ? nil : remediation.to_s
        )
      end

      def code
        CHANGE_CODES.fetch(kind, DEFAULT_CHANGE_CODE)
      end

      def label
        severity.to_s.upcase
      end

      def breaking?
        severity == :breaking
      end

      def risky?
        severity == :risky
      end

      def compatible?
        severity == :compatible
      end

      # Deterministic order: worst first, then by source location so a change
      # keeps its position between runs even when detectors are reordered.
      def sort_key
        [SEVERITY_ORDER.fetch(severity), pointer.to_s, kind.to_s, subject]
      end

      def to_h
        {
          code: code,
          kind: kind,
          severity: severity,
          subject: subject,
          before: before,
          after: after,
          pointer: pointer,
          remediation: remediation
        }.compact
      end

      def to_s
        "#{label} #{code} #{subject}: #{before} -> #{after}"
      end

      private

      def normalize_value(value)
        return ABSENT if value.nil?

        value.to_s
      end
    end
  end
end
