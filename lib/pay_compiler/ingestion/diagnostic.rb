# frozen_string_literal: true

module PayCompiler
  module Ingestion
    # Stable, serializable diagnostic emitted by the ingestion frontend.
    class Diagnostic
      SEVERITIES = %i[error warning info].freeze

      attr_reader :code, :severity, :message, :pointer, :source_span, :details

      def initialize(code:, severity:, message:, pointer: nil, source_span: nil, details: {})
        severity = severity.to_sym
        raise ArgumentError, "unknown diagnostic severity: #{severity}" unless SEVERITIES.include?(severity)

        @code = code.to_s.freeze
        @severity = severity
        @message = message.to_s.freeze
        @pointer = pointer
        @source_span = source_span
        @details = details.dup.freeze
        freeze
      end

      def error?
        severity == :error
      end

      def warning?
        severity == :warning
      end

      def location
        source_span&.location
      end

      def to_h
        {
          code: code,
          severity: severity,
          message: message,
          pointer: pointer,
          source_span: source_span&.to_h,
          details: details
        }
      end

      def to_s
        prefix = [severity.to_s.upcase, code].join("[").concat("]")
        position = location ? " at #{location}" : ""
        "#{prefix}#{position}: #{message}"
      end
    end
  end
end
