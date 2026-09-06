# frozen_string_literal: true

module PayCompiler
  module Analysis
    # A POST status operation often carries the provider's operation id in a
    # small JSON object instead of in the URL. Only that nominal identifier is
    # safe to bind automatically; every other required member remains visible
    # as an unresolved field and blocks release.
    class StatusRequestInference
      PROVIDER_IDENTIFIER_NAMES = %w[
        payout_id payment_id deposit_id transfer_id settlement_id transaction_id
        provider_id provider_reference pspReference psp_reference id
      ].freeze

      def initialize(diagnostics:, resolver: nil)
        @diagnostics = diagnostics
        @resolver = resolver
      end

      def call(operation)
        return {}.freeze unless operation&.role == :status && operation.method == "POST"
        return {}.freeze unless operation.request_schema.is_a?(Hash) && !operation.request_schema.empty?

        discovery = RequestFieldDiscovery.new(resolver: resolver).call(operation.request_schema)
        provider_field = select_provider_identifier(discovery.fields.keys)
        fields = provider_field ? { provider_field => "operation.provider_operation_id" } : {}
        unresolved = discovery.required - fields.keys
        unresolved.each { |field| report_unmapped(operation, field) }
        fields.freeze
      end

      private

      attr_reader :diagnostics, :resolver

      def select_provider_identifier(names)
        candidates = names.map(&:to_s) & PROVIDER_IDENTIFIER_NAMES
        return candidates.first if candidates.one?

        nil
      end

      def report_unmapped(operation, field)
        diagnostics.add(
          "FIELD-REQUIRED-UNMAPPED-001", :error,
          "Required status request field #{field.inspect} has no safe target-contract binding",
          pointer: "#{operation.source&.pointer}/requestBody/properties/#{field}",
          details: {
            operation_id: operation.id,
            role: "status",
            provider_field: field,
            reason: "unmapped",
            consequence: "fetch_status omits this field and the integration is not releasable"
          }
        )
      end
    end
  end
end
