# frozen_string_literal: true

require "uri"

require_relative "document_view"

module PayCompiler
  module Analysis
    class TokenEndpointInference
      def initialize(document:, view:, security_schemes:)
        @document = document
        @view = view
        @security_schemes = security_schemes
      end

      def bind(schemes)
        issuer = nil
        schemes.map do |scheme|
          next scheme unless %w[bearer oauth2_client_credentials].include?(scheme["kind"])

          if scheme["kind"] == "bearer"
            issuer = discover_token_operation if issuer.nil?
            source = issuer == false ? nil : issuer
            next scheme if scheme["token_url"].nil? && source.nil?
          else
            source = matching_token_operation(scheme["token_url"])
          end

          merged = scheme.merge("kind" => "oauth2_client_credentials", "grant_type" => "client_credentials")
            .merge(source || {})
          merged.merge("token_client_auth_method" => token_client_auth_method(merged)).freeze
        end.freeze
      end

      private

      attr_reader :document, :view, :security_schemes

      def matching_token_operation(token_url)
        discovered = discover_token_operations
        return discovered.first if discovered.one?
        return nil if token_url.to_s.empty?

        token_path = URI(token_url.to_s).path
        discovered.find { |candidate| candidate["token_path"] == token_path }
      rescue URI::InvalidURIError
        nil
      end

      def discover_token_operation
        discover_token_operations.first || false
      end

      def discover_token_operations
        return @discover_token_operations if defined?(@discover_token_operations)

        paths = document["paths"]
        return @discover_token_operations = [].freeze unless paths.is_a?(Hash)

        candidates = paths.flat_map do |path, item|
          next [] unless item.is_a?(Hash)

          item.filter_map do |method, definition|
            next unless method.to_s.casecmp?("post") && definition.is_a?(Hash)

            token_issuance(path, method, definition)
          end
        end
        @discover_token_operations = candidates.sort_by do |candidate|
          [candidate.fetch("token_path"), candidate.fetch("token_method")]
        end.freeze
      end

      def token_issuance(path, method, definition)
        request_body = view.resolve_or_self(definition["requestBody"] || {})
        content = request_body.is_a?(Hash) ? request_body["content"] : nil
        return nil unless content.is_a?(Hash)

        media_type = %w[application/x-www-form-urlencoded application/json].find { |key| content.key?(key) } ||
          content.keys.map(&:to_s).sort.first
        media = view.object(
          content[media_type],
          pointer: "#/paths/#{view.escape(path)}/#{method}/requestBody/content/#{view.escape(media_type)}",
          what: "media type"
        )
        schema = view.resolve_or_self(media["schema"] || {})
        properties = schema.is_a?(Hash) ? schema["properties"] : nil
        return nil unless properties.is_a?(Hash)
        return nil unless client_credentials_request?(properties)

        fields = token_response_fields(definition)
        return nil unless fields

        {
          "token_path" => path.to_s,
          "token_method" => method.to_s.upcase,
          "token_media_type" => media_type.to_s,
          "token_operation_id" => definition["operationId"].to_s,
          "token_pointer" => "#/paths/#{view.escape(path.to_s)}/#{method.to_s.downcase}",
          "token_client_auth_method" => discovered_client_auth_method(definition, schema)
        }.merge(fields)
      end

      def discovered_client_auth_method(definition, schema)
        properties = schema["properties"].is_a?(Hash) ? schema["properties"] : {}
        body_secret = properties.key?("client_id") && properties.key?("client_secret")
        basic = Array(extract_token_security(definition)).any? do |scheme|
          scheme["type"].to_s == "basic" ||
            (scheme["type"].to_s == "http" && scheme["scheme"].to_s.casecmp?("basic"))
        end
        return "ambiguous" if body_secret && basic
        return "client_secret_post" if body_secret
        return "client_secret_basic" if basic

        nil
      end

      def extract_token_security(definition)
        requirements = definition.key?("security") ? definition["security"] : document["security"]
        schemes = security_schemes
        if schemes.empty?
          schemes = view.object(
            document["securityDefinitions"],
            pointer: "#/securityDefinitions",
            what: "security definitions"
          )
        end
        Array(requirements).flat_map do |requirement|
          next [] unless requirement.is_a?(Hash)

          requirement.keys.filter_map do |name|
            resolved = view.resolve_or_self(schemes[name]) if schemes.is_a?(Hash)
            resolved if resolved.is_a?(Hash)
          end
        end
      end

      def token_client_auth_method(scheme)
        explicit = scheme["token_endpoint_auth_method"].to_s
        supported = Array(scheme["token_endpoint_auth_methods_supported"]).map(&:to_s).uniq
        return explicit unless explicit.empty?
        return supported.first if supported.one?
        return "ambiguous" if supported.length > 1

        discovered = scheme["token_client_auth_method"].to_s
        return discovered unless discovered.empty?

        nil
      end

      def client_credentials_request?(properties)
        grant = view.resolve_or_self(properties["grant_type"] || {})
        stated = grant.is_a?(Hash) ? [grant["const"], *Array(grant["enum"])].compact.map(&:to_s) : []
        return true if stated.include?("client_credentials")

        properties.key?("client_id") && properties.key?("client_secret")
      end

      def token_response_fields(definition)
        (definition["responses"] || {}).sort_by { |status, _| status.to_s }.each do |status, response|
          next unless status.to_s.match?(/\A2\d\d\z/)

          schema = view.resolve_or_self(response_schema(view.resolve_or_self(response)))
          properties = schema.is_a?(Hash) ? schema["properties"] : nil
          next unless properties.is_a?(Hash)

          access = %w[access_token accessToken token].find { |name| properties.key?(name) }
          next unless access

          token_type = view.resolve_or_self(properties["token_type"] || properties["tokenType"] || {})
          token_type_value = if token_type.is_a?(Hash)
                               choices = Array(token_type["enum"])
                               token_type["const"] || (choices.one? ? choices.first : nil)
                             end
          return {
            "access_token_field" => access,
            "expires_in_field" => %w[expires_in expiresIn expires].find { |name| properties.key?(name) },
            "token_type_field" => %w[token_type tokenType].find { |name| properties.key?(name) },
            "token_type_value" => token_type_value&.to_s
          }.compact
        end
        nil
      end

      def response_schema(response)
        view.body_schema(response, what: "response").first
      end
    end
  end
end
