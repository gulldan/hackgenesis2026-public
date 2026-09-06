# frozen_string_literal: true

require_relative "token_endpoint_inference"

module PayCompiler
  module Analysis
    class AuthorizationInference
      AUTH_KIND_RANK = {
        "api_key" => 0,
        "basic" => 1,
        "bearer" => 1,
        "oauth2_client_credentials" => 1,
        "mutual_tls" => 2,
        "api_key_cookie" => 3,
        "oauth2_interactive" => 4,
        "api_key_query" => 4,
        "open_id_connect" => 5,
        "unsupported" => 9
      }.freeze

      def initialize(document:, operations:, view:, diagnostics:, security_schemes:)
        @operations = operations
        @view = view
        @diagnostics = diagnostics
        @token_inference = TokenEndpointInference.new(document:, view:, security_schemes:)
      end

      def auth
        entries = operations.select(&:outbound?).flat_map(&:auth)
          .uniq { |entry| entry.reject { |key, _| key == "requirement" } }
        entries.map do |entry|
          {
            name: entry["name"],
            type: entry["type"],
            location: entry["in"],
            parameter_name: entry["parameter_name"],
            scheme: entry["scheme"]
          }.compact
        end.freeze
      end

      def plan
        selected_operations = operations.select do |operation|
          operation.outbound? && %i[create status follow_up cancel].include?(operation.role)
        end
        if selected_operations.empty?
          selected_operations = operations.select(&:outbound?).select { |operation| !Array(operation.auth).empty? }
        end
        plans = selected_operations.to_h { |operation| [operation.id, operation_plan(operation)] }.freeze
        primary = selected_operations.find { |operation| operation.role == :create } ||
          selected_operations.find { |operation| operation.role == :status } ||
          selected_operations.find { |operation| !Array(operation.auth).empty? } ||
          selected_operations.first
        primary_plan = primary && plans[primary.id]

        legacy = primary_plan ? primary_plan.slice(
          "requirement", "anonymous", "schemes", "alternatives", "unlowerable", "pointer"
        ) : {}
        legacy.merge(
          "operations" => plans,
          "signed_request" => detect_signed_request(plans)
        ).compact.freeze
      end

      private

      attr_reader :operations, :view, :diagnostics, :token_inference

      def operation_plan(operation)
        alternatives = Array(operation.auth)
          .group_by { |entry| entry["requirement"].to_i }
          .sort_by(&:first)
          .map { |index, entries| describe_alternative(index, entries) }

        return anonymous_plan(operation) if alternatives.empty?

        selected = alternatives.min_by { |alternative| alternative.fetch(:order) }
        schemes = token_inference.bind(selected.fetch(:schemes))
        report_selection(operation, alternatives, selected)
        validate_wire_bindings(operation, schemes)
        schemes.each { |scheme| report_scheme(operation, scheme) }

        {
          "operation_id" => operation.id,
          "role" => operation.role.to_s,
          "requirement" => selected.fetch(:index),
          "anonymous" => selected.fetch(:anonymous),
          "schemes" => schemes,
          "alternatives" => alternatives.map { |alternative| alternative.fetch(:names) }.freeze,
          "unlowerable" => unlowerable_schemes(alternatives, selected),
          "pointer" => operation.source.pointer
        }.compact.freeze
      end

      def anonymous_plan(operation)
        {
          "operation_id" => operation.id,
          "role" => operation.role.to_s,
          "anonymous" => true,
          "schemes" => [].freeze,
          "alternatives" => [].freeze,
          "pointer" => operation.source.pointer
        }.freeze
      end

      def describe_alternative(index, entries)
        schemes = entries.map { |entry| describe_scheme(entry) }
        ranks = schemes.map { |scheme| AUTH_KIND_RANK.fetch(scheme["rank_kind"], 9) }
        anonymous = schemes.any? { |scheme| scheme["kind"] == "anonymous" }
        {
          index: index,
          anonymous: anonymous,
          schemes: schemes.reject { |scheme| scheme["kind"] == "anonymous" }
            .map { |scheme| scheme.reject { |key, _| key == "rank_kind" }.freeze }.freeze,
          names: anonymous ? ["anonymous"].freeze : schemes.map { |scheme| scheme["name"] }.freeze,
          order: anonymous ? [-1, 0, 0, index].freeze :
            [ranks.count { |rank| rank >= 9 }, ranks.sum, schemes.length, index].freeze
        }
      end

      def describe_scheme(entry)
        return { "kind" => "anonymous", "rank_kind" => "anonymous" }.freeze if entry["anonymous"]

        type = entry["type"].to_s
        location = entry["in"].to_s
        wire = entry["scheme"].to_s.downcase
        kind, rank_kind = if entry["declared"] == false
                            ["undeclared", "unsupported"]
                          else
                            classify_scheme(type, wire, location)
                          end
        flow = oauth_client_credentials_flow(entry)
        if type == "oauth2" && flow
          kind = "oauth2_client_credentials"
          rank_kind = kind
        elsif type == "oauth2" && entry["flows"].is_a?(Hash)
          kind = "oauth2_interactive"
          rank_kind = kind
        end

        {
          "name" => entry["name"].to_s,
          "type" => type,
          "kind" => kind,
          "rank_kind" => rank_kind,
          "location" => location.empty? ? nil : location,
          "parameter_name" => entry["parameter_name"],
          "http_scheme" => wire.empty? ? nil : wire,
          "bearer_format" => entry["bearer_format"],
          "open_id_connect_url" => entry["open_id_connect_url"],
          "token_url" => flow && flow["tokenUrl"],
          "scopes" => auth_scopes(entry),
          "advertised_scopes" => flow.is_a?(Hash) && flow["scopes"].is_a?(Hash) ? flow["scopes"].keys.map(&:to_s).sort : [],
          "token_endpoint_auth_method" => entry["token_endpoint_auth_method"],
          "token_endpoint_auth_methods_supported" => entry["token_endpoint_auth_methods_supported"],
          "description" => entry["description"],
          "pointer" => "#/components/securitySchemes/#{view.escape(entry['name'].to_s)}"
        }.compact
      end

      def classify_scheme(type, wire, location)
        case type
        when "apiKey"
          case location
          when "query" then ["api_key_query", "api_key_query"]
          when "cookie" then ["api_key_cookie", "api_key_cookie"]
          else ["api_key", "api_key"]
          end
        when "http"
          return ["basic", "basic"] if wire == "basic"
          return ["bearer", "bearer"] if wire == "bearer"

          ["unsupported", "unsupported"]
        when "basic" then ["basic", "basic"]
        when "oauth2" then ["bearer", "bearer"]
        when "mutualTLS" then ["mutual_tls", "mutual_tls"]
        when "openIdConnect" then ["open_id_connect", "open_id_connect"]
        else ["unsupported", "unsupported"]
        end
      end

      def oauth_client_credentials_flow(entry)
        flows = entry["flows"]
        flow = flows.is_a?(Hash) ? flows["clientCredentials"] : nil
        return flow if flow.is_a?(Hash)
        return nil unless entry["flow"].to_s == "application"

        { "tokenUrl" => entry["token_url"], "scopes" => entry["scheme_scopes"] }.compact
      end

      def auth_scopes(entry)
        Array(entry["scopes"]).map(&:to_s).uniq.sort
      end

      def report_selection(operation, alternatives, selected)
        alternatives.flat_map { |alternative| alternative.fetch(:schemes).map { |scheme| [alternative, scheme] } }
          .each { |alternative, scheme| report_unlowerable_scheme(alternative, scheme, selected) }
        return if alternatives.one?

        diagnostics.add(
          "AUTH-ALTERNATIVE-001", :info,
          "#{alternatives.length} alternative security requirements are declared for #{operation.id}; compiled against #{selected.fetch(:names).join(' + ')}",
          pointer: operation.source.pointer,
          details: {
            alternatives: alternatives.map { |alternative| alternative.fetch(:names) },
            selected: selected.fetch(:names),
            order: "fewest unsupported schemes, then credential channel (header before cookie before query string), then fewest credentials, then declaration order"
          }
        )
      end

      def unlowerable_schemes(alternatives, selected)
        entries = alternatives.flat_map do |alternative|
          alternative.fetch(:schemes)
            .select { |scheme| %w[oauth2_interactive open_id_connect unsupported undeclared].include?(scheme["kind"]) }
            .map { |scheme| scheme.merge("selected" => alternative.fetch(:index) == selected.fetch(:index)).freeze }
        end
        entries.empty? ? nil : entries.freeze
      end

      def report_unlowerable_scheme(alternative, scheme, selected)
        chosen = alternative.fetch(:index) == selected.fetch(:index)
        consequence = chosen ? "the generated service sends no credential for it" : "the requirement containing it was not selected"

        case scheme["kind"]
        when "open_id_connect"
          diagnostics.add(
            "AUTH-OIDC-001", chosen ? :error : :info,
            "Security scheme #{scheme['name']} is openIdConnect: the discovery document and token validation contract are outside this specification, so #{consequence}",
            pointer: scheme["pointer"],
            details: { scheme: scheme["name"], discovery: scheme["open_id_connect_url"], selected: chosen }
          )
        when "oauth2_interactive", "unsupported"
          diagnostics.add(
            "AUTH-UNSUPPORTED-001", chosen ? :error : :info,
            "Security scheme #{scheme['name']} (type #{scheme['type'].inspect}, scheme #{scheme['http_scheme'].inspect}) has no lowering in this compiler, so #{consequence}",
            pointer: scheme["pointer"],
            details: { scheme: scheme["name"], type: scheme["type"], http_scheme: scheme["http_scheme"], selected: chosen }
          )
        when "undeclared"
          diagnostics.add(
            "AUTH-UNDECLARED-001", chosen ? :error : :warning,
            "The security requirement names #{scheme['name']}, which the document never declares under components.securitySchemes (or securityDefinitions), so its credential cannot be compiled and #{consequence}",
            pointer: scheme["pointer"],
            details: { scheme: scheme["name"], selected: chosen }
          )
        end
      end

      def report_scheme(operation, scheme)
        return if %w[oauth2_interactive open_id_connect unsupported undeclared].include?(scheme["kind"])

        validate_oauth_scheme(operation, scheme) if scheme["kind"] == "oauth2_client_credentials"
        diagnostics.add(
          "AUTH-SCHEME-001", :info,
          "#{operation.id} authenticates with #{scheme['name']} (#{scheme_summary(scheme)})",
          pointer: scheme["pointer"],
          details: scheme.reject { |key, _| key == "description" }
        )
      end

      def validate_wire_bindings(operation, schemes)
        bindings = schemes.filter_map do |scheme|
          case scheme["kind"]
          when "api_key" then ["header", scheme["parameter_name"]]
          when "basic", "bearer", "oauth2_client_credentials" then ["header", "Authorization"]
          when "api_key_query" then ["query", scheme["parameter_name"]]
          when "api_key_cookie" then ["cookie", scheme["parameter_name"]]
          end
        end
        bindings.group_by do |location, name|
          [location, location == "header" ? name.to_s.downcase : name.to_s]
        end.each do |(location, _normalized_name), duplicates|
          next if duplicates.one?

          name = duplicates.first.last
          diagnostics.add(
            "AUTH-WIRE-COLLISION-001", :error,
            "#{operation.id} requires multiple credentials in the same #{location} field #{name.inspect}",
            pointer: operation.source.pointer,
            details: { operation: operation.id, location: location, name: name }
          )
        end
        direct_cookie = bindings.any? { |location, name| location == "header" && name.to_s.casecmp?("Cookie") }
        return unless direct_cookie && bindings.any? { |location, _name| location == "cookie" }

        diagnostics.add(
          "AUTH-WIRE-COLLISION-001", :error,
          "#{operation.id} requires both a direct Cookie header and cookie authentication",
          pointer: operation.source.pointer,
          details: { operation: operation.id, location: "header", name: "Cookie" }
        )
      end

      def validate_oauth_scheme(operation, scheme)
        method = scheme["token_client_auth_method"].to_s
        unless %w[client_secret_basic client_secret_post].include?(method)
          diagnostics.add(
            "AUTH-OAUTH-CLIENT-001", :error,
            "#{operation.id} requires OAuth client credentials, but token endpoint authentication is #{method.empty? ? 'not determined' : method.inspect}",
            pointer: scheme["token_pointer"] || scheme["pointer"],
            details: { operation: operation.id, method: method, supported: %w[client_secret_basic client_secret_post] }
          )
        end

        media_type = scheme["token_media_type"].to_s
        if !media_type.empty? && !%w[application/x-www-form-urlencoded application/json].include?(media_type)
          diagnostics.add(
            "AUTH-OAUTH-CLIENT-001", :error,
            "#{operation.id} uses an unsupported OAuth token request media type #{media_type.inspect}",
            pointer: scheme["token_pointer"] || scheme["pointer"],
            details: { operation: operation.id, media_type: media_type }
          )
        end

        advertised = Array(scheme["advertised_scopes"])
        unknown = Array(scheme["scopes"]) - advertised
        return if advertised.empty? || unknown.empty?

        diagnostics.add(
          "AUTH-OAUTH-SCOPE-001", :error,
          "#{operation.id} requires OAuth scopes the selected flow does not advertise: #{unknown.join(', ')}",
          pointer: scheme["pointer"],
          details: { operation: operation.id, required: scheme["scopes"], advertised: advertised }
        )
      end

      def scheme_summary(scheme)
        case scheme["kind"]
        when "api_key" then "API key in the #{scheme['parameter_name']} header"
        when "api_key_query" then "API key in the #{scheme['parameter_name']} query parameter"
        when "api_key_cookie" then "API key in the #{scheme['parameter_name']} cookie"
        when "basic" then "HTTP Basic, RFC 7617 base64 of user:password"
        when "oauth2_client_credentials" then "OAuth2 client credentials from #{scheme['token_path'] || scheme['token_url']}"
        when "bearer" then scheme["token_url"] ? "OAuth2 client credentials from #{scheme['token_url']}" : "bearer token in Authorization"
        when "mutual_tls" then "mutual TLS with a client certificate and key"
        else scheme["kind"]
        end
      end

      def detect_signed_request(plans)
        candidates = operations.select(&:outbound?).sort_by { |operation| [operation.role.to_s, operation.id] }
        candidates.each do |operation|
          parameter = signature_parameter(operation)
          next unless parameter

          text = [parameter["description"], operation.summary].compact.join(" ")
          algorithm = signature_algorithm(text)
          next unless algorithm

          header = parameter["name"].to_s
          scheme_names = signature_scheme_names(plans[operation.id], header)
          report_conflicting_signatures(header, algorithm)
          return {
            "header" => header,
            "algorithm" => algorithm,
            "encoding" => text.match?(/base64/i) ? "base64" : "hex",
            "roles" => signed_roles(header:, algorithm:, plans:, scheme_names:),
            "pointer" => operation.source.pointer
          }.freeze
        end
        nil
      end

      def signature_parameter(operation)
        operation.parameters.find do |parameter|
          parameter.is_a?(Hash) && parameter["in"] == "header" && parameter["required"] == true &&
            [parameter["name"], parameter["description"]].compact.join(" ").match?(/signature|подпис/i)
        end
      end

      def signature_algorithm(text)
        return "hmac-sha256" if text.match?(/HMAC[-_ ]?SHA[-_ ]?256/i)
        return "hmac-sha512" if text.match?(/HMAC[-_ ]?SHA[-_ ]?512/i)

        nil
      end

      def signed_roles(header:, algorithm:, plans:, scheme_names:)
        operations.select do |operation|
          parameter = operation.outbound? && signature_parameter(operation)
          text = [parameter && parameter["description"], operation.summary].compact.join(" ")
          direct_algorithm = signature_algorithm(text)
          inherited = direct_algorithm.nil? && !(signature_scheme_names(plans[operation.id], header) & scheme_names).empty?
          parameter && parameter["name"].to_s.casecmp?(header) && (direct_algorithm == algorithm || inherited)
        end
          .flat_map { |operation| [operation.id, operation.role.to_s] }
          .uniq
          .sort
          .freeze
      end

      def signature_scheme_names(plan, header)
        return [] unless plan.is_a?(Hash)

        Array(plan["schemes"]).filter_map do |scheme|
          description = scheme["description"].to_s
          next unless description.match?(/signature|подпис/i) && description.match?(/#{Regexp.escape(header)}/i)

          scheme["name"].to_s
        end.uniq.sort
      end

      def report_conflicting_signatures(selected_header, selected_algorithm)
        conflicts = operations.filter_map do |operation|
          parameter = operation.outbound? && signature_parameter(operation)
          next unless parameter

          text = [parameter["description"], operation.summary].compact.join(" ")
          algorithm = signature_algorithm(text)
          next unless algorithm
          next if parameter["name"].to_s.casecmp?(selected_header) && algorithm == selected_algorithm

          { operation: operation.id, header: parameter["name"].to_s, algorithm: algorithm }
        end
        return if conflicts.empty?

        diagnostics.add(
          "AUTH-SIGNATURE-CONFLICT-001", :error,
          "Outbound operations require incompatible request signature headers or algorithms",
          details: { selected: { header: selected_header, algorithm: selected_algorithm }, conflicts: conflicts }
        )
      end
    end
  end
end
