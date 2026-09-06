# frozen_string_literal: true

require_relative "indifferent"
require_relative "../transport/origin"
require_relative "document_view"

module PayCompiler
  module Analysis
    # Resolves OpenAPI's effective server precedence and closes server-variable
    # alternatives into the exact HTTPS origins a backend may contact.
    class ServerOriginResolver
      MAX_EXPANSIONS = 256
      ServerScope = Data.define(:operation_id, :role, :source_pointer, :server_pointer, :scope, :urls)
      Result = Data.define(:plan, :scopes, :common_urls, :invalid_entries) do
        def success?
          !plan.fetch("provider_origins").empty? && invalid_entries.empty?
        end
      end

      def initialize(document:, operations:, authorization_plan:, diagnostics:)
        @document = document
        @operations = operations
        @authorization_plan = authorization_plan
        @view = DocumentView.new(document, diagnostics: diagnostics)
      end

      def call
        invalid = []
        scopes = operations.sort_by { |operation| [operation.role.to_s, operation.id.to_s] }.map do |operation|
          effective_server_scope(operation, invalid)
        end
        common_urls = scopes.map(&:urls).reduce { |left, right| left & right } || []
        origins = common_urls.filter_map { |url| origin_for(url, invalid, "effective server") }.uniq.sort
        oauth_origins = resolve_oauth_origins(invalid)
        plan = {
          "provider_origins" => origins.freeze,
          # The MIR keeps this list canonical (sorted) so two compilations of the
          # same document are comparable. The address the service actually dials
          # is a different fact: the document's FIRST server, which sorting would
          # silently replace with whichever host happens to sort first.
          "provider_server_urls" => common_urls.uniq.sort.freeze,
          # The provider address the document proves, compiled into the service
          # so that registering a provider needs no separate platform
          # configuration. OpenAPI declares servers as alternatives with no
          # machine-readable production marker, so the first of the common
          # server URLs is the default and BASE_URL_ENV picks any other one.
          #
          # ponytail: the document's first server wins. If picking production
          # out of several ever needs more than declaration order - a
          # description, a naming convention - decide it here.
          "default_server_url" => common_urls.first&.freeze,
          "oauth_origins" => oauth_origins.freeze
        }.freeze
        Result.new(plan:, scopes: scopes.freeze, common_urls: common_urls.freeze, invalid_entries: invalid.freeze)
      end

      private

      attr_reader :document, :operations, :authorization_plan, :view

      def effective_server_scope(operation, invalid)
        definition = operation_definition(operation) || {}
        path_pointer = operation.source.pointer.sub(%r{/[^/]+\z}, "")
        path_item = resolved_object(view.at(path_pointer))
        owner, pointer, scope = [
          [definition, "#{operation.source.pointer}/servers", "operation"],
          [path_item, "#{path_pointer}/servers", "path"],
          [document, "#/servers", "root"]
        ].find { |candidate, _pointer, _scope| member?(candidate, "servers") }
        if owner.nil? && Indifferent.read(document, "swagger").to_s.start_with?("2.")
          return ServerScope.new(
            operation_id: operation.id.to_s,
            role: operation.role.to_s,
            source_pointer: operation.source.pointer.to_s,
            server_pointer: "#/host",
            scope: "root",
            urls: swagger_server_urls(invalid)
          )
        end
        unless owner
          owner = {}
          pointer = "#/servers"
          scope = "default"
        end

        ServerScope.new(
          operation_id: operation.id.to_s,
          role: operation.role.to_s,
          source_pointer: operation.source.pointer.to_s,
          server_pointer: pointer,
          scope: scope,
          urls: server_urls(Indifferent.read(owner, "servers"), pointer, invalid)
        )
      rescue DocumentView::UnresolvedReference, DocumentView::CircularReference
        invalid << { pointer: "#{operation.source.pointer}/servers", reason: "server reference is unresolved" }
        ServerScope.new(
          operation_id: operation.id.to_s, role: operation.role.to_s,
          source_pointer: operation.source.pointer.to_s,
          server_pointer: "#{operation.source.pointer}/servers", scope: "unresolved", urls: [].freeze
        )
      end

      def swagger_server_urls(invalid)
        host = Indifferent.read(document, "host").to_s
        if host.empty?
          invalid << { pointer: "#/host", reason: "Swagger host is missing, so no production origin is provable" }
          return [].freeze
        end

        schemes = Array(Indifferent.read(document, "schemes")).map(&:to_s)
        if schemes.empty?
          invalid << { pointer: "#/schemes", reason: "Swagger schemes are missing, so HTTPS is not proven" }
          return [].freeze
        end
        base_path = Indifferent.read(document, "basePath").to_s
        schemes.filter_map do |scheme|
          canonical_server_url("#{scheme}://#{host}#{base_path}", "#/host", invalid)
        end.uniq.freeze
      end

      def server_urls(value, pointer, invalid)
        entries = value.is_a?(Array) ? value : value.nil? ? [] : view.list(value, pointer:, what: "servers")
        if entries.empty?
          invalid << { pointer:, value: "/", reason: "relative/default server has no provable production origin" }
          return [].freeze
        end

        entries.each_with_index.flat_map do |entry, index|
          entry_pointer = "#{pointer}/#{index}"
          server = view.object(view.resolve_or_self(entry), pointer: entry_pointer, what: "server")
          expand_server(server, entry_pointer, invalid)
        end.uniq.freeze
      end

      def expand_server(server, pointer, invalid)
        template = Indifferent.read(server, "url")
        unless template.is_a?(String) && !template.empty?
          invalid << { pointer: "#{pointer}/url", reason: "server URL is missing" }
          return []
        end

        names = template.scan(/\{([^{}]+)\}/).flatten.uniq
        variables = Indifferent.read(server, "variables")
        choices = names.map do |name|
          definition = variables.is_a?(Hash) ? Indifferent.read(variables, name) : nil
          values = variable_values(definition)
          if values.empty?
            invalid << { pointer: "#{pointer}/variables/#{name}", reason: "server variable has no default/enum value" }
            return []
          end
          [name, values]
        end
        expansion_count = choices.reduce(1) { |count, (_name, values)| count * values.length }
        if expansion_count > MAX_EXPANSIONS
          invalid << { pointer:, reason: "server variables expand beyond #{MAX_EXPANSIONS} alternatives" }
          return []
        end

        expanded = choices.reduce([template]) do |urls, (name, values)|
          urls.product(values).map { |url, value| url.gsub("{#{name}}", value) }
        end
        expanded.filter_map { |url| canonical_server_url(url, pointer, invalid) }
      end

      def variable_values(definition)
        return [] unless definition.is_a?(Hash)

        values = []
        default = Indifferent.read(definition, "default")
        values << default.to_s unless default.nil?
        Array(Indifferent.read(definition, "enum")).each { |value| values << value.to_s unless value.nil? }
        values.uniq.sort
      end

      def canonical_server_url(value, pointer, invalid)
        uri = URI.parse(value)
        raise Transport::Invalid, "server URL contains unresolved variables" if value.match?(/[{}]/)
        raise Transport::Invalid, "server URL must not contain query or fragment" if uri.query || uri.fragment

        origin = Transport::Origin.parse(uri)
        path = uri.path.to_s.sub(%r{/+\z}, "")
        path = "" if path == "/"
        "#{origin.canonical}#{path}"
      rescue URI::InvalidURIError, Transport::Invalid => error
        invalid << { pointer: "#{pointer}/url", value:, reason: error.message }
        nil
      end

      def resolve_oauth_origins(invalid)
        operation_plans = Indifferent.read(authorization_plan, "operations")
        operation_plans = {} unless operation_plans.is_a?(Hash)
        operations.each_with_object({}) do |operation, result|
          plan = Indifferent.read(operation_plans, operation.id) || authorization_plan
          schemes = Indifferent.read(plan, "schemes")
          operation_origins = []
          Array(schemes).each do |scheme|
            next unless Indifferent.read(scheme, "kind").to_s == "oauth2_client_credentials"

            token_url = Indifferent.read(scheme, "token_url").to_s
            next if token_url.empty? || relative_url?(token_url)

            origin = origin_for(token_url, invalid, "OAuth token endpoint", Indifferent.read(scheme, "pointer"))
            operation_origins << origin if origin
          end
          distinct = operation_origins.uniq.sort
          if distinct.length > 1
            invalid << {
              pointer: operation.source.pointer.to_s,
              reason: "selected OAuth client-credentials schemes have conflicting absolute token origins",
              origins: distinct
            }
          elsif distinct.one?
            result[operation.id.to_s] = distinct.first
          end
        end.sort.to_h
      end

      def relative_url?(value)
        URI.parse(value).scheme.nil?
      rescue URI::InvalidURIError
        false
      end

      def origin_for(value, invalid, label, pointer = nil)
        Transport::Origin.parse(value).canonical
      rescue Transport::Invalid => error
        invalid << { pointer:, value:, reason: "#{label}: #{error.message}" }.compact
        nil
      end

      def operation_definition(operation)
        definition = view.resolve(view.at(operation.source.pointer))
        definition if definition.is_a?(Hash)
      end

      def resolved_object(value)
        resolved = view.resolve_or_self(value)
        resolved.is_a?(Hash) ? resolved : {}
      end

      def member?(value, name)
        value.is_a?(Hash) && (value.key?(name) || value.key?(name.to_sym))
      end
    end
  end
end
