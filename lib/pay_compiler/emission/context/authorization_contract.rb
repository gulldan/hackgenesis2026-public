# frozen_string_literal: true

module PayCompiler
  module Emission
    module ContextParts
      class AuthorizationContract
        ENV_SUFFIX = {
          "api_key" => "API_KEY",
          "api_key_query" => "API_KEY",
          "api_key_cookie" => "API_KEY",
          "basic" => "API_KEY",
          "bearer" => "ACCESS_TOKEN",
          "oauth2_client_credentials" => "ACCESS_TOKEN",
          "open_id_connect" => "ACCESS_TOKEN"
        }.freeze

        attr_reader :auth,
          :auth_credentials,
          :oauth,
          :mutual_tls,
          :request_signing,
          :auth_notes,
          :operation_auth_plans,
          :operation_auth_roles

        def initialize(raw_plan:, operations:, mir:, env_prefix:, transport:)
          @operations = operations
          @mir = mir
          @env_prefix = env_prefix
          @transport = transport
          build(raw_plan)
          freeze
        end

        def authorization_for(role)
          key = operation_auth_roles.fetch(role.to_s, role.to_s)
          operation_auth_plans.fetch(key) { anonymous_authorization }
        end

        def auth_credentials_for(role)
          authorization_for(role).fetch("credentials")
        end

        def oauth_for(role)
          authorization_for(role)["oauth"]
        end

        private

        attr_reader :operations, :mir, :env_prefix, :transport

        def build(raw_plan)
          plan = Support.plain(raw_plan || {})
          plan = {} unless plan.is_a?(Hash)
          raw_operations = plan["operations"].is_a?(Hash) ? plan["operations"] : {}
          operation_plans = operation_plan_inputs(plan, raw_operations)
          prepare_auth_envs(operation_plans.values.flat_map { |entry| Array(entry["schemes"]) })
          @operation_auth_plans = Domain::Immutable.deep_freeze(operation_plans.to_h do |role, operation_plan|
            [role, build_operation_authorization(operation_plan)]
          end)
          @operation_auth_roles = Domain::Immutable.deep_freeze(operations.each_with_object({}) do |operation, roles|
            next unless %w[create status cancel follow_up].include?(operation.role)
            next unless @operation_auth_plans.key?(operation.id)

            roles[operation.role] = operation.id
          end)

          primary = authorization_for(:create)
          if primary.fetch("credentials").empty? && operation_auth_roles.key?("status")
            primary = authorization_for(:status)
          end
          if primary.fetch("credentials").empty? && @operation_auth_plans.empty?
            primary = build_operation_authorization(plan.merge("schemes" => legacy_auth_schemes))
          end
          @auth_credentials = primary.fetch("credentials")
          @auth = primary.fetch("auth")
          @oauth = primary["oauth"]
          @mutual_tls = primary["mutual_tls"]
          @request_signing = build_request_signing(plan["signed_request"])
          @auth_notes = @operation_auth_plans.values.flat_map { |entry| entry.fetch("notes") }.uniq.freeze
        end

        def anonymous_authorization
          {
            "anonymous" => true,
            "unsupported_schemes" => [].freeze,
            "credentials" => [].freeze,
            "auth" => {}.freeze,
            "oauth" => nil,
            "mutual_tls" => nil,
            "alternatives" => [].freeze,
            "notes" => [].freeze
          }.freeze
        end

        def operation_plan_inputs(legacy, raw_operations)
          inputs = {}
          selected = operations.select do |operation|
            operation.direction == "outbound" &&
              (%w[create status follow_up cancel].include?(operation.role) || raw_operations.key?(operation.id))
          end
          selected.each do |operation|
            # OpenAPI: `security` on an operation replaces the document-level
            # requirement, and its absence inherits it. Only an operation that
            # declared one keeps a plan of its own - the lowered plan for an
            # operation that declared none is an anonymous placeholder, and
            # preferring it is how a cancel at a provider that documents one
            # API key and omits `security:` ends up sent with no credential.
            #
            # ponytail: `security: []` (deliberately anonymous) reaches this
            # method indistinguishable from an absent requirement, so it
            # inherits too. Record the declaration on the operation if a
            # provider ever needs an anonymous cancel beside an authenticated
            # create; today no corpus specification has one.
            declared = !Array(operation.auth).empty?
            lowered = declared ? mir_authorization_for(operation) : {}
            operation_plan = lowered.empty? ? (declared ? raw_operations[operation.id] : nil) : lowered
            if operation_plan.nil? || operation_plan.empty?
              operation_schemes = legacy_auth_schemes(operation)
              operation_plan = { "schemes" => operation_schemes } unless operation_schemes.empty?
            end
            operation_plan = legacy if operation_plan.nil? || operation_plan.empty?
            inputs[operation.id] = operation_plan.merge(
              "operation_id" => operation.id,
              "role" => operation.role.to_s
            )
          end
          inputs
        end

        def mir_authorization_for(operation)
          return {} unless mir.available?

          instruction = mir.request_for_operation_id(operation.id, strict: false)
          raw = instruction && Support.read(mir.arguments(instruction), :authorization, default: nil)
          plain = Support.plain(raw || {})
          plain.is_a?(Hash) ? plain : {}
        end

        def build_operation_authorization(plan)
          schemes = Array(plan["schemes"]).grep(Hash).sort_by { |scheme| scheme["name"].to_s }
          credentials = build_auth_credentials(schemes)
          unsupported = schemes.select do |scheme|
            %w[oauth2_interactive open_id_connect unsupported undeclared].include?(scheme["kind"])
          end.map { |scheme| scheme["name"].to_s }.freeze
          selected_names = schemes.map { |scheme| scheme["name"] }
          unlowerable = Array(plan["unlowerable"]).reject { |scheme| selected_names.include?(scheme["name"]) }
          {
            "operation_id" => plan["operation_id"],
            "role" => plan["role"],
            "anonymous" => plan["anonymous"] == true,
            "unsupported_schemes" => unsupported,
            "credentials" => credentials,
            "auth" => primary_auth(credentials),
            "oauth" => build_oauth(schemes, credentials, plan["operation_id"]),
            "mutual_tls" => build_mutual_tls(schemes),
            "alternatives" => Array(plan["alternatives"]).map { |names| Array(names).map(&:to_s).freeze }.freeze,
            "notes" => build_auth_notes(schemes + unlowerable).freeze
          }.freeze
        end

        def prepare_auth_envs(schemes)
          unique = schemes.grep(Hash).uniq { |scheme| [scheme["kind"].to_s, scheme["name"].to_s] }
          @auth_env_names = unique.group_by { |scheme| ENV_SUFFIX[scheme["kind"].to_s] }
            .each_with_object({}) do |(suffix, group), names|
              next unless suffix

              group.sort_by { |scheme| scheme["name"].to_s }.each_with_index do |scheme, index|
                qualified = "#{env_prefix}_#{Support.snake_case(scheme['name'].to_s).upcase}_#{suffix}"
                names[[scheme["kind"].to_s, scheme["name"].to_s]] =
                  index.zero? ? "#{env_prefix}_#{suffix}" : qualified
              end
            end.freeze
        end

        def legacy_auth_schemes(operation = nil)
          raw = operation&.auth
          raw ||= [operation_for(:create), operation_for(:status)].compact.map(&:auth).find { |value| present?(value) }
          entries = legacy_auth_entries(Support.plain(raw || {}))
          requirements = entries.filter_map { |entry| entry["requirement"] }
          entries.select! { |entry| entry["requirement"] == requirements.min } unless requirements.empty?
          entries.filter_map { |entry| normalize_legacy_auth_scheme(entry) }
        end

        def legacy_auth_entries(raw)
          return raw.grep(Hash) if raw.is_a?(Array)
          return [] unless raw.is_a?(Hash) && !raw.empty?
          return [raw] if raw.keys.any? { |key| %w[name type kind scheme parameter_name].include?(key.to_s) }

          raw.filter_map do |name, definition|
            definition.merge("scheme_name" => name.to_s) if definition.is_a?(Hash)
          end
        end

        def normalize_legacy_auth_scheme(value)
          type = Support.read(value, :type, :kind, default: "").to_s
          wire = Support.read(value, :scheme, default: "").to_s.downcase
          bearer = wire == "bearer" || type.downcase == "oauth2" || type.downcase.include?("bearer") ||
            Support.read(value, :bearer, default: false)
          location = Support.read(value, :in, :location, default: "header").to_s
          kind = Support.read(value, :kind, default: "").to_s
          if kind.empty?
            kind = if bearer
                     "bearer"
                   elsif wire == "basic" || type.casecmp?("basic")
                     "basic"
                   elsif type.casecmp?("mutualTLS")
                     "mutual_tls"
                   elsif type.casecmp?("apiKey") && location == "query"
                     "api_key_query"
                   elsif type.casecmp?("apiKey") && location == "cookie"
                     "api_key_cookie"
                   else
                     "api_key"
                   end
          end
          {
            "name" => Support.read(value, :scheme_name, :name, default: "credential").to_s,
            "type" => type,
            "kind" => kind,
            "location" => location,
            "parameter_name" => Support.read(
              value, :parameter_name, :header, :header_name, :name, default: nil
            )&.to_s,
            "http_scheme" => wire.empty? ? nil : wire
          }.compact
        end

        def build_auth_credentials(schemes)
          used = []
          schemes.sort_by { |scheme| scheme["name"].to_s }
            .filter_map { |scheme| build_auth_credential(scheme, used) }.freeze
        end

        def build_auth_credential(scheme, used)
          kind = scheme["kind"].to_s
          return nil unless ENV_SUFFIX.key?(kind)
          return nil if kind.start_with?("api_key") && scheme["parameter_name"].to_s.empty?

          env = @auth_env_names&.fetch([kind, scheme["name"].to_s], nil) ||
            unique_auth_env(ENV_SUFFIX.fetch(kind), scheme, used)
          used << env unless used.include?(env)
          credential = {
            "scheme_name" => scheme["name"].to_s,
            "type" => scheme["type"].to_s,
            "kind" => kind,
            "env" => env
          }
          case kind
          when "api_key" then credential["header"] = scheme["parameter_name"].to_s
          when "api_key_query" then credential["query"] = scheme["parameter_name"].to_s
          when "api_key_cookie" then credential["cookie"] = scheme["parameter_name"].to_s
          when "basic"
            credential["header"] = "Authorization"
            credential["scheme"] = "Basic"
            root = env.delete_suffix("_API_KEY")
            credential["username_env"] = "#{root}_USERNAME"
            credential["password_env"] = "#{root}_PASSWORD"
          else
            credential["header"] = "Authorization"
            credential["scheme"] = "Bearer"
          end
          credential.freeze
        end

        def unique_auth_env(suffix, scheme, used)
          qualified = "#{env_prefix}_#{Support.snake_case(scheme['name'].to_s).upcase}_#{suffix}"
          name = ["#{env_prefix}_#{suffix}", qualified].find { |candidate| !used.include?(candidate) }
          name ||= "#{qualified}_#{used.length}"
          used << name
          name
        end

        def primary_auth(credentials)
          credential = credentials.find { |item| item["header"] }
          return {}.freeze unless credential

          {
            "type" => credential["type"].to_s.downcase,
            "header" => credential["header"],
            "scheme" => credential["scheme"],
            "env" => credential["env"],
            "kind" => credential["kind"]
          }.compact.freeze
        end

        def build_oauth(schemes, credentials, operation_id)
          scheme = schemes.find { |item| item["kind"] == "oauth2_client_credentials" }
          return nil unless scheme

          credential = credentials.find { |item| item["scheme_name"] == scheme["name"].to_s }
          root = credential.fetch("env").delete_suffix("_ACCESS_TOKEN")
          {
            "scheme_name" => scheme["name"].to_s,
            "token_url" => scheme["token_url"],
            "token_path" => scheme["token_path"],
            "token_origin" => transport.oauth_origin(operation_id),
            "token_method" => (scheme["token_method"] || "POST").to_s,
            "token_media_type" => (scheme["token_media_type"] || "application/x-www-form-urlencoded").to_s,
            "grant_type" => (scheme["grant_type"] || "client_credentials").to_s,
            "scopes" => Array(scheme["scopes"]).map(&:to_s).freeze,
            "access_token_field" => (scheme["access_token_field"] || "access_token").to_s,
            "expires_in_field" => (scheme["expires_in_field"] || "expires_in").to_s,
            "token_type_field" => (scheme["token_type_field"] || "token_type").to_s,
            "token_type" => (scheme["token_type_value"] || "Bearer").to_s,
            "client_auth_method" => scheme.fetch("token_client_auth_method").to_s,
            "client_id_env" => "#{root}_CLIENT_ID",
            "client_secret_env" => "#{root}_CLIENT_SECRET",
            "token_url_env" => "#{root}_OAUTH_TOKEN_URL",
            "static_token_env" => credential&.fetch("env")
          }.compact.freeze
        end

        def build_mutual_tls(schemes)
          scheme = schemes.find { |item| item["kind"] == "mutual_tls" }
          return nil unless scheme

          {
            "scheme_name" => scheme["name"].to_s,
            "certificate_env" => "#{env_prefix}_CLIENT_CERT",
            "key_env" => "#{env_prefix}_CLIENT_KEY",
            "key_password_env" => "#{env_prefix}_CLIENT_KEY_PASSWORD",
            "ca_bundle_env" => "#{env_prefix}_CA_BUNDLE"
          }.freeze
        end

        def build_request_signing(raw)
          signing = Support.plain(raw || {})
          return nil unless signing.is_a?(Hash)

          header = signing["header"].to_s
          algorithm = signing["algorithm"].to_s
          digest = algorithm[/sha\d+/i]
          return nil if header.empty? || digest.nil?

          {
            "header" => header,
            "algorithm" => algorithm,
            "digest" => digest.upcase,
            "encoding" => signing["encoding"].to_s == "base64" ? "base64" : "hex",
            "roles" => Array(signing["roles"]).map(&:to_s).freeze,
            "secret_env" => "#{env_prefix}_REQUEST_SIGNING_SECRET",
            "fallback_secret_env" => "#{env_prefix}_CALLBACK_SECRET"
          }.freeze
        end

        def build_auth_notes(schemes)
          schemes.filter_map do |scheme|
            case scheme["kind"]
            when "open_id_connect"
              outcome = if scheme["selected"] == false
                          "It is not the requirement this integration was compiled against."
                        else
                          "Obtain the token out of band and provision it as `#{env_prefix}_ACCESS_TOKEN`."
                        end
              "`#{scheme['name']}` is an OpenID Connect scheme. Its token endpoint is published in the discovery document at #{scheme['open_id_connect_url']}, which this compiler does not fetch, so acquiring a token is a manual step. #{outcome}"
            when "unsupported"
              outcome = scheme["selected"] == false ?
                "it is not the requirement this integration was compiled against" : "no credential is sent for it"
              "`#{scheme['name']}` (type `#{scheme['type']}`#{scheme['http_scheme'] ? ", scheme `#{scheme['http_scheme']}`" : ''}) has no lowering in this compiler and #{outcome}."
            when "undeclared"
              "`#{scheme['name']}` is required by the specification but never declared under `components.securitySchemes`. Nothing can be provisioned for it; the provider will answer 401 until the specification is corrected."
            when "api_key_query"
              "`#{scheme['name']}` travels in the `#{scheme['parameter_name']}` query parameter. Query strings are logged by proxies and stored in access logs; prefer a header alternative if the provider offers one."
            when "mutual_tls"
              "`#{scheme['name']}` is mutual TLS. The client certificate and private key are read from files whose paths are configured above; their contents never appear in a generated file."
            end
          end
        end

        def operation_for(role)
          operations.find { |operation| operation.role == role.to_s }
        end

        def present?(value)
          !(value.nil? || value == {} || value == [])
        end
      end
    end
  end
end
