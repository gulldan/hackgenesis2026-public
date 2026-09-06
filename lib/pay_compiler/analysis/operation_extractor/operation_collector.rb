# frozen_string_literal: true

module PayCompiler
  module Analysis
    class OperationCollector
      GENERIC_TITLE_WORDS = %w[api open rest public sandbox the payment payments].freeze
      Result = Data.define(:operations, :definition_facts)

      def initialize(document:, source_path:, diagnostics:, view:)
        @document = document
        @source_path = source_path
        @diagnostics = diagnostics
        @view = view
        @definition_facts = {}
      end

      def call
        operations = extract_paths
        operations.concat(extract_top_level_webhooks)
        operations.concat(extract_callbacks(operations))
        Result.new(operations: operations, definition_facts: definition_facts)
      end

      private

      attr_reader :document, :source_path, :diagnostics, :view, :definition_facts

      def extract_paths
        path_items.flat_map do |path, path_item|
          next [] unless path_item.is_a?(Hash)

          OperationExtractor::HTTP_METHODS.filter_map do |method|
            definition = path_item[method]
            next unless definition.is_a?(Hash)

            build_operation(
              definition,
              method: method,
              path: path,
              pointer: "#/paths/#{view.escape(path)}/#{method}",
              inherited_parameters: path_item["parameters"],
              forced_direction: nil
            )
          end
        end
      end

      def extract_top_level_webhooks
        view.object(document["webhooks"], pointer: "#/webhooks", what: "webhooks").flat_map do |name, path_item|
          next [] unless path_item.is_a?(Hash)

          OperationExtractor::HTTP_METHODS.filter_map do |method|
            definition = path_item[method]
            next unless definition.is_a?(Hash)

            build_operation(
              definition,
              method: method,
              path: "webhook://#{name}",
              pointer: "#/webhooks/#{view.escape(name)}/#{method}",
              inherited_parameters: path_item["parameters"],
              forced_direction: :inbound
            )
          end
        end
      end

      def extract_callbacks(existing_operations)
        existing_ids = existing_operations.map(&:id)
        extracted = []

        path_items.each do |path, path_item|
          OperationExtractor::HTTP_METHODS.each do |method|
            definition = path_item.is_a?(Hash) ? path_item[method] : nil
            next unless definition.is_a?(Hash)

            callbacks = view.object(
              definition["callbacks"],
              pointer: "#/paths/#{view.escape(path)}/#{method}/callbacks",
              what: "callbacks"
            )
            callbacks.each do |callback_name, callback_item|
              callback_pointer = "#/paths/#{view.escape(path)}/#{method}/callbacks/#{view.escape(callback_name)}"
              resolved_callback = view.resolve_or_self(callback_item)
              next unless resolved_callback.is_a?(Hash)

              resolved_callback.each do |expression, callback_path_item|
                next unless callback_path_item.is_a?(Hash)

                OperationExtractor::HTTP_METHODS.each do |callback_method|
                  callback_definition = callback_path_item[callback_method]
                  next unless callback_definition.is_a?(Hash)

                  operation = build_operation(
                    callback_definition,
                    method: callback_method,
                    path: "callback://#{callback_name}/#{expression}",
                    pointer: "#{callback_pointer}/#{view.escape(expression)}/#{callback_method}",
                    inherited_parameters: callback_path_item["parameters"],
                    forced_direction: :inbound
                  )
                  next if existing_ids.include?(operation.id)

                  existing_ids << operation.id
                  extracted << operation
                end
              end
            end
          end
        end

        extracted
      end

      def build_operation(definition, method:, path:, pointer:, inherited_parameters:, forced_direction:)
        explicit_id = definition["operationId"]
        id = explicit_id || generated_id(method, path)
        unless explicit_id
          diagnostics.add(
            "SPEC-OPID-001", :warning,
            "Operation #{method.upcase} #{path} has no operationId; generated #{id.inspect}",
            pointer: pointer
          )
        end

        request_schema, request_media_type = extract_request_schema(
          definition,
          pointer: pointer,
          inherited_parameters: inherited_parameters
        )
        direction, direction_provenance =
          if forced_direction
            explicit_direction(forced_direction, pointer)
          else
            infer_direction(definition, method, path, pointer)
          end
        parameters = view.list(
          inherited_parameters, pointer: "#{pointer}/parameters", what: "inherited parameters"
        ) + view.list(definition["parameters"], pointer: "#{pointer}/parameters", what: "parameters")
        definition_facts[pointer] = {
          summary: definition["summary"].to_s,
          tags: Array(definition["tags"]).map(&:to_s),
        }

        responses = view.object(
          definition["responses"], pointer: "#{pointer}/responses", what: "responses"
        ).transform_values { |response| response_contract(response) }

        Domain::HIR::Operation.new(
          id: id,
          method: method,
          path: path,
          direction: direction,
          # The role is a global decision: it depends on the other operations in
          # the document, so it cannot be settled while the list is half built.
          role: :unknown,
          summary: [definition["summary"], definition["description"]].compact.join(" — "),
          parameters: parameters.map { |parameter| view.resolve_or_self(parameter) },
          request_schema: request_schema,
          request_media_type: request_media_type,
          responses: responses,
          auth: extract_auth(definition),
          source: Domain::Source.new(path: source_path, pointer: pointer),
          provenance: [direction_provenance]
        )
      end

      def infer_direction(definition, method, path, pointer)
        score = 0
        evidence = []

        if path.match?(/webhook|callback|notification/i)
          score += 3
          evidence << "path"
        end
        if Array(definition["tags"]).any? { |tag| tag.match?(/webhook|callback|notification/i) }
          score += 2
          evidence << "tag"
        end
        if definition["operationId"].to_s.match?(/webhook|callback|notification/i)
          score += 2
          evidence << "operationId"
        end
        text = [path, definition["operationId"], definition["summary"], definition["description"], *Array(definition["tags"])].compact.join(" ")
        if text.match?(inbound_narrative)
          score += 3
          evidence << "description"
        end
        if definition.key?("security") && definition["security"] == []
          score += 1
          evidence << "anonymous endpoint"
        end
        if signature_header?(definition)
          score += 2
          evidence << "signature header"
        end
        unless OperationExtractor::INBOUND_METHODS.include?(method)
          score -= 10
          evidence << "safe method"
        end

        direction = score >= 4 ? :inbound : :outbound
        if direction == :inbound
          diagnostics.add(
            "DIR-INBOUND-001", :info,
            "Classified #{definition['operationId'] || path} as inbound (evidence: #{evidence.join(', ')})",
            pointer: pointer,
            details: { score: score, evidence: evidence }
          )
        end

        provenance = Domain::Provenance.new(
          rule: direction == :inbound ? "DIR-INBOUND-001" : "DIR-OUTBOUND-001",
          decision: direction == :inbound ? :inferred : :explicit,
          source: Domain::Source.new(path: source_path, pointer: pointer),
          evidence: { score: score, signals: evidence, result: direction }
        )
        [direction, provenance]
      end

      # "NovaPay отправляет POST-запрос" and "Fintrail POSTs to the endpoint"
      # say the provider calls the platform, but only if the sentence's subject
      # is recognised as the provider. The document already states its own name,
      # so `info.title` supplies it and every vendor reads alike.
      def inbound_narrative
        @inbound_narrative ||= begin
          info = document["info"]
          title = info.is_a?(Hash) ? info["title"].to_s : ""
          vendor = title.scan(/[[:alpha:]]{3,}/).find { |word| !GENERIC_TITLE_WORDS.include?(word.downcase) }
          subjects = ["provider", "провайдер", vendor].compact.map { |name| Regexp.escape(name) }
          /(?:#{subjects.join('|')}).{0,40}(?:send|post|call|отправ)/im
        end
      end

      def explicit_direction(direction, pointer)
        provenance = Domain::Provenance.new(
          rule: "OPENAPI-WEBHOOK",
          decision: :explicit,
          source: Domain::Source.new(path: source_path, pointer: pointer),
          evidence: { container: direction }
        )
        [direction, provenance]
      end

      def signature_header?(definition)
        Array(definition["parameters"]).any? do |parameter|
          resolved = view.resolve_or_self(parameter)
          resolved.is_a?(Hash) && resolved["in"] == "header" &&
            [resolved["name"], resolved["description"]].compact.join(" ").match?(/signature|подпис/i)
        end
      end

      def extract_request_schema(definition, pointer:, inherited_parameters: nil)
        request_pointer = "#{pointer}/requestBody"
        request_body = view.object(definition["requestBody"], pointer: request_pointer, what: "request body")
        content = schema_bearing_content(
          view.object(request_body["content"], pointer: "#{request_pointer}/content", what: "content")
        )
        media_type = MediaTypes.preferred(content)
        return [extract_swagger_request_schema(definition, inherited_parameters, pointer), nil] unless media_type

        media_pointer = "#{request_pointer}/content/#{view.escape(media_type)}"
        media = view.object(content[media_type], pointer: media_pointer, what: "media type")
        normalized = MediaTypes.normalize(media_type)
        schema = media["schema"]
        return [nil, normalized] unless schema

        resolved = view.resolve_or_self(schema)
        return [resolved, normalized] unless resolved.is_a?(Hash)

        # Examples belong to the media type in OpenAPI, while the backend needs
        # them next to the resolved schema. Preserve them in the HIR envelope so
        # fixtures are evidence-driven instead of synthesized independently.
        envelope = resolved.dup
        envelope["examples"] = media["examples"] if media.key?("examples")
        envelope["example"] = media["example"] if media.key?("example")
        [envelope, normalized]
      end

      def response_contract(response)
        resolved = view.resolve_or_self(response)
        return resolved unless resolved.is_a?(Hash)

        content = schema_bearing_content(resolved["content"])
        content.equal?(resolved["content"]) ? resolved : resolved.merge("content" => content)
      end

      # A media type entry states a contract through its schema, and nothing
      # else in it does. Vendor documents split one JSON representation across
      # two keys often enough to matter - Zuora declares every payment response
      # twice, as an `application/json` carrying only examples and an
      # `application/json; charset=utf-8` carrying the schema - and choosing
      # between the two by name alone reads the whole response as having no
      # declared shape at all: no status to poll, no provider id to correlate.
      #
      # Two entries that name the same media type describe one representation.
      # Where only one of them declares a schema, that one is the entry that
      # says something, so the other is dropped before any later stage has to
      # choose. Entries naming a genuinely different media type are left alone:
      # a schemaless `application/json` beside a described `application/xml` is
      # two representations, not one stated twice.
      def schema_bearing_content(content)
        return content unless content.is_a?(Hash) && content.size > 1

        described = content.each_with_object({}) do |(media_type, media), result|
          result[MediaTypes.normalize(media_type)] = true if media.is_a?(Hash) && !media["schema"].nil?
        end
        return content if described.empty?

        content.reject do |media_type, media|
          described[MediaTypes.normalize(media_type)] && (!media.is_a?(Hash) || media["schema"].nil?)
        end
      end

      def extract_swagger_request_schema(definition, inherited_parameters, pointer)
        return unless document["swagger"].to_s.start_with?("2.")

        parameters = view.list(
          inherited_parameters, pointer: "#{pointer}/parameters", what: "inherited parameters"
        ) + view.list(definition["parameters"], pointer: "#{pointer}/parameters", what: "parameters")
        body = parameters.reverse_each.filter_map { |parameter| view.resolve_or_self(parameter) }
          .find { |parameter| parameter.is_a?(Hash) && parameter["in"].to_s == "body" }
        return unless body.is_a?(Hash) && body.key?("schema")

        view.resolve_or_self(body["schema"])
      end

      # `security` is a list of ALTERNATIVES, and each alternative is a set of
      # schemes required TOGETHER. Flattening the list without recording which
      # alternative a scheme came from destroys exactly that difference: "an
      # API key OR basic credentials" and "an API key AND a signed request"
      # both arrive as two entries. Every entry therefore carries the index of
      # its requirement, and the whole scheme definition it was resolved from -
      # the OAuth flows and the OpenID discovery URL included, because the
      # backend cannot ask the document for them later.
      def extract_auth(definition)
        requirements = definition.key?("security") ? definition["security"] : document["security"]
        # OpenAPI 3 keeps the schemes under components; Swagger 2 keeps them at
        # the root. A requirement that names a scheme neither place declares is
        # kept and marked, not dropped: a dangling reference is a fact about
        # the document, and silently sending no credential is worse than
        # saying the document is broken.
        components = view.object(document["components"], pointer: "#/components", what: "components")
        schemes = components["securitySchemes"] || document["securityDefinitions"]
        schemes_pointer = document["securityDefinitions"] ? "#/securityDefinitions" : "#/components/securitySchemes"
        schemes = view.object(schemes, pointer: schemes_pointer, what: "security schemes")

        view.list(requirements, pointer: "#/security", what: "security requirements").each_with_index.flat_map do |requirement, index|
          next [] unless requirement.is_a?(Hash)

          # An empty Security Requirement Object is not the absence of a
          # requirement. In OpenAPI it is an explicit anonymous alternative,
          # commonly used as `[{}, { ApiKey: [] }]` to make authentication
          # optional. Keep a marker so selection can distinguish that shape
          # from `security: []` and from no inherited security at all.
          next [{ "anonymous" => true, "declared" => true, "requirement" => index }] if requirement.empty?

          requirement.map { |name, scopes| auth_entry(name, scopes, schemes, index) }
        end
      end

      def auth_entry(name, scopes, schemes, index)
        declared = schemes.is_a?(Hash) && schemes.key?(name)
        scheme = declared ? view.resolve_or_self(schemes[name]) : {}
        scheme = {} unless scheme.is_a?(Hash)
        {
          "name" => name,
          "type" => scheme["type"],
          "in" => scheme["in"],
          "parameter_name" => scheme["name"],
          "scheme" => scheme["scheme"],
          "bearer_format" => scheme["bearerFormat"],
          "open_id_connect_url" => scheme["openIdConnectUrl"],
          "flows" => scheme["flows"],
          # Swagger 2 states the flow, the token URL and the scopes on the
          # scheme itself instead of nesting them under `flows`.
          "flow" => scheme["flow"],
          "token_url" => scheme["tokenUrl"],
          "scheme_scopes" => scheme["scopes"],
          "token_endpoint_auth_method" => scheme["x-token-endpoint-auth-method"] || scheme["x-tokenEndpointAuthMethod"],
          "token_endpoint_auth_methods_supported" =>
            scheme["x-token-endpoint-auth-methods-supported"] || scheme["x-tokenEndpointAuthMethodsSupported"],
          "description" => scheme["description"],
          "scopes" => scopes,
          "declared" => declared,
          "requirement" => index,
        }.compact
      end

      def path_items
        @path_items ||= view.object(document["paths"], pointer: "#/paths", what: "paths")
      end

      def generated_id(method, path)
        normalized_path = path.gsub(/[^a-zA-Z0-9]+/, "_").gsub(/\A_|_\z/, "")
        "#{method}_#{normalized_path}"
      end
    end
  end
end
