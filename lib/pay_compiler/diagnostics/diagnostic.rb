# frozen_string_literal: true

require_relative "../domain/immutable"

module PayCompiler
  module Diagnostics
    Diagnostic = Data.define(:code, :severity, :message, :pointer, :details) do
      SEVERITIES = %i[info warning error fatal].freeze

      def initialize(code:, severity:, message:, pointer: nil, details: {})
        normalized_severity = severity.to_sym
        raise ArgumentError, "unknown severity: #{severity}" unless SEVERITIES.include?(normalized_severity)

        super(
          code: code.to_s.tr("_", "-").upcase.freeze,
          severity: normalized_severity,
          message: message.to_s.freeze,
          pointer: pointer&.to_s&.freeze,
          details: Domain::Immutable.deep_freeze(details || {})
        )
      end

      def error?
        %i[error fatal].include?(severity)
      end

      def fatal?
        severity == :fatal
      end

      def to_h
        { code: code, severity: severity, message: message, pointer: pointer, details: details }.compact
      end

      def to_s
        location = pointer.to_s.empty? ? "" : " at #{pointer}"
        "#{severity.to_s.upcase} [#{code}] #{message}#{location}"
      end
    end
  end
end
