# frozen_string_literal: true

require_relative "../domain/semantic_field_classifier"
require_relative "authorization_inference"
require_relative "contract_validator"
require_relative "error_inference"
require_relative "request_field_discovery"
require_relative "status_request_inference"
require_relative "webhook_inference"
require_relative "wire_contract_validator"

module PayCompiler
  module Analysis
    class Analyzer
      def initialize(document:, source_path:, provider_name:, diagnostics: Diagnostics::Bag.new)
        @document = document
        @source_path = source_path
        @provider_name = provider_name
        @diagnostics = diagnostics
        @view = DocumentView.new(document, diagnostics: diagnostics)
      end

      def call
        extractor = OperationExtractor.new(document:, source_path:, diagnostics:)
        operations = extractor.call
        contract_validator = ContractValidator.new(
          operations:,
          view:,
          diagnostics:,
          component_schemas: method(:component_schemas),
          component_schemas_pointer: component_schemas_pointer
        )
        contract_validator.validate_operation_ids
        ConstraintValidator.new(document:, diagnostics:).call

        money = MoneyInference.new(document:, operations:, source_path:, diagnostics:).call
        flow = FollowUpInference.new(document:, operations:, diagnostics:).call
        errors = ErrorInference.new(operations:, view:).call
        errors.inferred_codes.each do |code, action|
          diagnostics.add(
            "ERROR-CODE-001", :info,
            "Declared provider error code #{code} is read as #{action} by keyword; confirm it against the provider's documentation",
            details: { code: code, action: action }
          )
        end
        status_inference = StatusInference.new(
          document:, operations:, provider_name:, diagnostics:, flow:, operation_errors: errors.operations
        )
        statuses = status_inference.call
        callback_events = status_inference.event_values
        webhook = WebhookInference.new(operations:, view:, diagnostics:).call(events: callback_events)
        webhook = status_inference.settle_callback_event_contract(webhook, statuses: statuses)
        field_discovery = RequestFieldDiscovery.new(resolver: view.method(:resolve_or_self))
          .call(operations.find { |operation| operation.role == :create }&.request_schema)
        status_request_fields = StatusRequestInference.new(
          diagnostics:, resolver: view.method(:resolve_or_self)
        ).call(operations.find { |operation| operation.role == :status })

        contract_validator.call(
          field_discovery: field_discovery,
          status_values: statuses.keys,
          event_values: callback_events
        )

        provenance = operations.flat_map(&:provenance)
        provenance.concat(extractor.role_provenance)
        provenance << money[:provenance] if money[:provenance]
        info = view.object(document["info"], pointer: "#/info", what: "info")
        servers = view.list(document["servers"], pointer: "#/servers", what: "servers")
          .map { |server| server.is_a?(Hash) ? server : { "url" => server.to_s } }
        schemas = component_schemas
        security_schemes = component_security_schemes
        authorization = AuthorizationInference.new(
          document:,
          operations:,
          view:,
          diagnostics:,
          security_schemes:
        )
        authorization_mapping = authorization.auth
        authorization_plan = authorization.plan
        wire_validator = WireContractValidator.new(
          document:,
          operations:,
          diagnostics:,
          flow:,
          authorization_plan:,
          webhook:,
          operation_errors: errors.operations
        )
        wire_validator.call

        Domain::HIR::ApiModel.new(
          provider_name: provider_name,
          title: info["title"] || provider_name,
          version: info["version"] || "unknown",
          servers: servers,
          transport: wire_validator.transport_plan,
          operations: operations,
          schemas: schemas,
          security_schemes: security_schemes,
          mappings: {
            statuses: statuses,
            errors: errors.global,
            operation_errors: errors.operations,
            money: money,
            fields: field_discovery.fields,
            status_request_fields: status_request_fields,
            flow: flow,
            webhook: webhook,
            auth: authorization_mapping,
            auth_plan: authorization_plan
          }.freeze,
          diagnostics: diagnostics.to_a,
          provenance: provenance
        )
      end

      private

      attr_reader :document, :source_path, :provider_name, :diagnostics, :view

      def components
        @components ||= view.object(document["components"], pointer: "#/components", what: "components")
      end

      def component_schemas
        if swagger_two?
          return @component_schemas ||= view.object(
            document["definitions"], pointer: "#/definitions", what: "definitions"
          )
        end

        @component_schemas ||= view.object(
          components["schemas"], pointer: "#/components/schemas", what: "schemas"
        )
      end

      def component_security_schemes
        if swagger_two?
          return @component_security_schemes ||= view.object(
            document["securityDefinitions"], pointer: "#/securityDefinitions", what: "security schemes"
          )
        end

        @component_security_schemes ||= view.object(
          components["securitySchemes"], pointer: "#/components/securitySchemes", what: "security schemes"
        )
      end

      def swagger_two?
        document["swagger"] == "2.0"
      end

      def component_schemas_pointer
        swagger_two? ? "#/definitions" : "#/components/schemas"
      end
    end
  end
end
