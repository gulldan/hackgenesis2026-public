# frozen_string_literal: true

require_relative "indifferent"
require_relative "../media_types"
require_relative "document_view"
require_relative "server_origin_resolver"

module PayCompiler
  module Analysis
    class WireContractValidator
      OUTBOUND_ROLES = %i[create status follow_up].freeze
      TARGET_PATH_FIELDS = %w[id provider_operation_id amount currency payout_requisite].freeze
      STANDARD_HEADERS = %w[accept content-type].freeze
      STATUS_RANGE = /\A[1-5][xX]{2}\z/
      IDEMPOTENCY_PARAMETER = /idempoten/i

      Parameter = Data.define(:value, :pointer)
      attr_reader :transport_plan

      def initialize(document:, operations:, diagnostics:, flow:, authorization_plan:, webhook:, operation_errors: {})
        @document = document
        @operations = operations
        @diagnostics = diagnostics
        @flow = flow
        @authorization_plan = authorization_plan
        @webhook = webhook
        @operation_errors = operation_errors
        @view = DocumentView.new(document, diagnostics: diagnostics)
        @reported = {}
      end

      def call
        selected = selected_operations
        selected.each do |operation|
          definition = operation_definition(operation)
          next unless definition

          validate_request_media_type(operation, definition)
          validate_parameters(operation, definition)
          validate_responses(operation, definition) if operation.outbound?
        end
        validate_server_scopes(selected.select(&:outbound?))
        diagnostics
      end

      private

      attr_reader :document, :operations, :diagnostics, :flow, :authorization_plan, :webhook,
        :operation_errors, :view, :reported

      def selected_operations
        follow_up_ids = Array(Indifferent.read(flow, :steps)).filter_map do |step|
          operation_id = Indifferent.read(step, :operation_id).to_s
          operation_id unless operation_id.empty?
        end
        callback_id = Indifferent.read(webhook, :operation_id).to_s
        operations.select do |operation|
          %i[create status].include?(operation.role) ||
            (operation.role == :follow_up && follow_up_ids.include?(operation.id.to_s)) ||
            (operation.inbound? && operation.role == :callback && operation.id.to_s == callback_id)
        end
      end

      def operation_definition(operation)
        definition = view.resolve(view.at(operation.source.pointer))
        definition if definition.is_a?(Hash)
      rescue DocumentView::UnresolvedReference, DocumentView::CircularReference
        nil
      end

      def validate_request_media_type(operation, definition)
        if swagger_two?
          body = effective_parameters(operation, definition).find do |entry|
            location = Indifferent.read(entry.value, "in").to_s
            (location == "body" && schema_declared?(entry.value)) || location == "formData"
          end
          return unless body

          media_types, pointer = swagger_media_types(definition, "consumes", operation.source.pointer)
          report_media_type(operation, "request", body.pointer, media_types) unless json_declared?(media_types)
          return
        end

        pointer = "#{operation.source.pointer}/requestBody"
        request_body = resolved_object(Indifferent.read(definition, "requestBody"))
        return if request_body.empty?

        content = Indifferent.read(request_body, "content")
        media_types = content.is_a?(Hash) ? content.keys : []
        body_declared = schema_declared?(request_body) || !media_types.empty?
        return unless body_declared
        # An OpenAPI 3 request body may also be form-encoded: the generated
        # service serializes it itself. Swagger 2 `formData` stays blocked
        # above, because its body is assembled from parameters, not a schema.
        return if json_declared?(media_types) || media_types.any? { |type| MediaTypes.form?(type) }

        report_media_type(operation, "request", "#{pointer}/content", media_types)
      end

      def validate_responses(operation, definition)
        operation.responses.sort_by { |status, _response| status.to_s }.each do |status, response|
          status_text = status.to_s
          pointer = "#{operation.source.pointer}/responses/#{view.escape(status_text)}"
          if status_text.match?(STATUS_RANGE)
            report(
              "WIRE-STATUS-RANGE-001", pointer,
              "#{operation.id} declares response range #{status_text}, but the generated runtime matches exact HTTP status codes",
              operation_id: operation.id, location: "response", name: status_text,
              response_status: status_text, pointer: pointer
            )
            next
          end
          next unless status_text.match?(/\A2\d\d\z/) || idempotent_success?(operation, status_text)

          validate_success_response_media_type(operation, definition, response, status_text, pointer)
        end
      end

      def validate_success_response_media_type(operation, definition, response, status, pointer)
        resolved = resolved_object(response)
        if swagger_two?
          return unless schema_declared?(resolved)

          media_types, media_pointer = swagger_media_types(definition, "produces", operation.source.pointer)
          report_media_type(operation, "response", media_pointer, media_types, response_status: status) unless json_declared?(media_types)
          return
        end

        content = Indifferent.read(resolved, "content")
        media_types = content.is_a?(Hash) ? content.keys : []
        body_declared = schema_declared?(resolved) || !media_types.empty?
        return unless body_declared
        return if json_declared?(media_types)

        report_media_type(operation, "response", "#{pointer}/content", media_types, response_status: status)
      end

      def swagger_media_types(definition, member, operation_pointer)
        if definition.key?(member) || definition.key?(member.to_sym)
          value = Indifferent.read(definition, member)
          pointer = "#{operation_pointer}/#{member}"
        else
          value = Indifferent.read(document, member)
          pointer = "#/#{member}"
        end
        values = value.is_a?(Array) ? value : value.nil? ? [] : [value]
        [values.map(&:to_s), pointer]
      end

      def report_media_type(operation, location, pointer, media_types, response_status: nil)
        declared = media_types.map(&:to_s).sort
        message = if declared.empty?
                    "#{operation.id} declares a #{location} body without an explicit JSON media type"
                  else
                    "#{operation.id} declares a #{location} body only as unsupported media type(s): #{declared.join(', ')}"
                  end
        report(
          "WIRE-MEDIA-TYPE-001", pointer, message,
          operation_id: operation.id, location: location, name: "#{location}_body",
          media_types: declared, response_status: response_status, pointer: pointer
        )
      end

      def idempotent_success?(operation, status)
        scoped = Indifferent.read(operation_errors, operation.id)
        scoped.is_a?(Hash) && Indifferent.read(scoped, status).to_s == "idempotent_success"
      end

      def validate_server_scopes(outbound)
        if outbound.empty?
          @transport_plan = {
            "provider_origins" => [].freeze,
            "provider_server_urls" => [].freeze,
            "oauth_origins" => {}.freeze
          }.freeze
          return
        end

        resolution = ServerOriginResolver.new(
          document:, operations: outbound, authorization_plan:, diagnostics:
        ).call
        @transport_plan = resolution.plan
        return if resolution.success?

        pointer = resolution.invalid_entries.first&.fetch(:pointer, nil) ||
          resolution.scopes.find { |scope| scope.urls.empty? }&.server_pointer ||
          resolution.scopes.first.server_pointer
        details = resolution.scopes.map do |scope|
          {
            operation_id: scope.operation_id,
            role: scope.role,
            source_pointer: scope.source_pointer,
            server_pointer: scope.server_pointer,
            scope: scope.scope,
            urls: scope.urls
          }
        end
        report(
          "WIRE-SERVER-SCOPE-001", pointer,
          "Selected outbound operations do not yield one fully verified common HTTPS server origin set",
          operation_id: resolution.scopes.map(&:operation_id).join(","),
          location: "servers", name: "effective_servers",
          common_urls: resolution.common_urls,
          provider_origins: resolution.plan.fetch("provider_origins"),
          invalid_entries: resolution.invalid_entries,
          operations: details, pointer: pointer
        )
      end

      def validate_parameters(operation, definition)
        parameters = effective_parameters(operation, definition)
        placeholders = operation.outbound? ? operation.path.scan(/\{([^}]+)\}/).flatten.uniq : []

        placeholders.each do |name|
          declaration = parameters.find do |entry|
            Indifferent.read(entry.value, "in").to_s == "path" && Indifferent.read(entry.value, "name").to_s == name
          end
          next if path_parameter_bound?(operation, name)

          report_unbound_parameter(operation, "path", name, declaration&.pointer || operation.source.pointer)
        end

        parameters.each do |entry|
          parameter = entry.value
          next unless Indifferent.read(parameter, "required") == true

          location = Indifferent.read(parameter, "in").to_s
          name = Indifferent.read(parameter, "name").to_s
          case location
          when "query", "header", "cookie"
            next if parameter_bound?(operation, location, name)
          when "path"
            next if operation.inbound?
            next if placeholders.include?(name) && path_parameter_bound?(operation, name)
          else
            next
          end

          report_unbound_parameter(operation, location, name, entry.pointer)
        end
      end

      def effective_parameters(operation, definition)
        path_item_pointer = operation.source.pointer.sub(%r{/[^/]+\z}, "")
        path_item = resolved_object(view.at(path_item_pointer))
        entries = parameter_entries(Indifferent.read(path_item, "parameters"), "#{path_item_pointer}/parameters")
        entries.concat(parameter_entries(Indifferent.read(definition, "parameters"), "#{operation.source.pointer}/parameters"))
        entries.each_with_object({}) do |entry, selected|
          location = Indifferent.read(entry.value, "in").to_s
          name = Indifferent.read(entry.value, "name").to_s
          selected[[location, normalized_parameter_name(location, name)]] = entry
        end.values
      rescue DocumentView::UnresolvedReference, DocumentView::CircularReference
        operation.parameters.each_with_index.map do |parameter, index|
          Parameter.new(value: parameter, pointer: "#{operation.source.pointer}/parameters/#{index}")
        end
      end

      def parameter_entries(value, base_pointer)
        list = value.is_a?(Array) ? value : value.nil? ? [] : [value]
        list.each_with_index.filter_map do |parameter, index|
          resolved = view.resolve_or_self(parameter)
          next unless resolved.is_a?(Hash)

          Parameter.new(value: resolved, pointer: "#{base_pointer}/#{index}")
        end
      end

      def parameter_bound?(operation, location, name)
        return true if location == "header" && STANDARD_HEADERS.include?(name.downcase)
        return true if OUTBOUND_ROLES.include?(operation.role) && auth_parameter?(operation, location, name)
        return true if signed_request_parameter?(operation, location, name)
        return true if callback_signature_parameter?(operation, location, name)

        %i[create follow_up].include?(operation.role) && location == "header" && name.match?(IDEMPOTENCY_PARAMETER)
      end

      def auth_parameter?(operation, location, name)
        operation_plan(operation).fetch("schemes", []).any? do |scheme|
          expected_location, expected_name = auth_wire_field(scheme)
          expected_location == location && names_equal?(location, expected_name, name)
        end
      end

      def operation_plan(operation)
        plans = Indifferent.read(authorization_plan, "operations")
        return {} unless plans.is_a?(Hash)

        Indifferent.read(plans, operation.id) || {}
      end

      def auth_wire_field(scheme)
        case Indifferent.read(scheme, "kind").to_s
        when "api_key" then ["header", Indifferent.read(scheme, "parameter_name")]
        when "api_key_query" then ["query", Indifferent.read(scheme, "parameter_name")]
        when "api_key_cookie" then ["cookie", Indifferent.read(scheme, "parameter_name")]
        when "basic", "bearer", "oauth2_client_credentials" then ["header", "Authorization"]
        else [nil, nil]
        end
      end

      def signed_request_parameter?(operation, location, name)
        return false unless operation.outbound? && location == "header"

        signing = Indifferent.read(authorization_plan, "signed_request")
        return false unless signing.is_a?(Hash)

        roles = Array(Indifferent.read(signing, "roles")).map(&:to_s)
        roles.include?(operation.id) && name.casecmp?(Indifferent.read(signing, "header").to_s)
      end

      def callback_signature_parameter?(operation, location, name)
        operation.inbound? && operation.role == :callback && location == "header" &&
          operation.id.to_s == Indifferent.read(webhook, :operation_id).to_s &&
          name.casecmp?(Indifferent.read(webhook, :signature_header).to_s)
      end

      def path_parameter_bound?(operation, name)
        return true if TARGET_PATH_FIELDS.include?(name)
        return true if operation.role == :status && status_provider_parameter(operation) == name

        follow_up_path_bindings(operation).include?(name)
      end

      def status_provider_parameter(operation)
        names = operation.path.scan(/\{([^}]+)\}/).flatten.uniq
        names.find do |name|
          name.match?(/(?:payout|payment|transfer|deposit|transaction|provider).*id|id.*(?:payout|payment|transfer|deposit|transaction|provider)/i)
        end || (names.one? ? names.first : nil)
      end

      def follow_up_path_bindings(operation)
        steps = Indifferent.read(flow, :steps)
        step = Array(steps).find { |candidate| Indifferent.read(candidate, :operation_id).to_s == operation.id.to_s }
        bindings = Indifferent.read(step, :path_bindings)
        bindings.is_a?(Hash) ? bindings.keys.map(&:to_s) : []
      end

      def report_unbound_parameter(operation, location, name, pointer)
        report(
          "WIRE-PARAM-UNBOUND-001", pointer,
          "Required #{location} parameter #{name.inspect} for #{operation.id} has no target-contract binding",
          operation_id: operation.id, location: location, name: name, pointer: pointer
        )
      end

      def report(code, pointer, message, details)
        key = [code, pointer, details[:operation_id], details[:location], details[:name]]
        return if reported[key]

        reported[key] = true
        diagnostics.add(code, :error, message, pointer: pointer, details: details.compact)
      end

      def schema_declared?(value)
        value.is_a?(Hash) && (value.key?("schema") || value.key?(:schema))
      end

      def json_declared?(media_types)
        media_types.any? { |media_type| MediaTypes.json?(media_type) }
      end

      def swagger_two?
        document["swagger"].to_s.start_with?("2.")
      end

      def resolved_object(value)
        resolved = view.resolve_or_self(value)
        resolved.is_a?(Hash) ? resolved : {}
      end

      def normalized_parameter_name(location, name)
        location == "header" ? name.downcase : name
      end

      def names_equal?(location, left, right)
        return false if left.nil?
        return left.to_s.casecmp?(right.to_s) if location == "header"

        left.to_s == right.to_s
      end
    end
  end
end
