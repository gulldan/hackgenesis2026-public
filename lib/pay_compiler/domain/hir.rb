# frozen_string_literal: true

require_relative "immutable"

module PayCompiler
  module Domain
    module HIR
      Field = Data.define(:name, :type, :required, :schema, :source, :provenance) do
        def initialize(name:, type:, required:, schema:, source:, provenance: nil)
          super(
            name: Immutable.deep_freeze(name.to_s), type:, required: !!required,
            schema: Immutable.deep_freeze(schema || {}), source:, provenance:
          )
        end
      end

      # `method` shadows Object#method. It is the HTTP verb throughout the
      # compiler and nothing ever asks an Operation for a Method object.
      Operation = Data.define(
        :id,
        :method, # rubocop:disable Lint/DataDefineOverride
        :path, :direction, :role, :summary, :parameters,
        :request_schema, :request_media_type, :responses, :auth, :source, :provenance
      ) do
        # `request_media_type` is the media type the request schema was read
        # from - `application/json` or `application/x-www-form-urlencoded` -
        # and nil when the document declares no body. The emitter serializes
        # the outgoing body by it, so it is part of the operation, not a hint.
        def initialize(id:, method:, path:, direction:, role:, summary:, parameters:, request_schema:, responses:, auth:, source:, provenance: [], request_media_type: nil)
          super(
            id: Immutable.deep_freeze(id.to_s),
            method: Immutable.deep_freeze(method.to_s.upcase),
            path: Immutable.deep_freeze(path.to_s),
            direction: direction.to_sym,
            role: role.to_sym,
            summary: Immutable.deep_freeze(summary.to_s),
            parameters: Immutable.deep_freeze(Array(parameters)),
            request_schema: Immutable.deep_freeze(request_schema),
            request_media_type: Immutable.deep_freeze(request_media_type&.to_s),
            responses: Immutable.deep_freeze(responses || {}),
            auth: Immutable.deep_freeze(Array(auth)),
            source:,
            provenance: Immutable.deep_freeze(Array(provenance))
          )
        end

        def inbound?
          direction == :inbound
        end

        def outbound?
          direction == :outbound
        end
      end

      ApiModel = Data.define(
        :provider_name, :title, :version, :servers, :transport, :operations, :schemas,
        :security_schemes, :mappings, :diagnostics, :provenance
      ) do
        def initialize(provider_name:, title:, version:, servers:, operations:, schemas:, security_schemes:, mappings:, diagnostics:, provenance:, transport: {})
          super(
            provider_name: Immutable.deep_freeze(provider_name.to_s),
            title: Immutable.deep_freeze(title.to_s),
            version: Immutable.deep_freeze(version.to_s),
            servers: Immutable.deep_freeze(Array(servers)),
            transport: Immutable.deep_freeze(transport || {}),
            operations: Immutable.deep_freeze(Array(operations)),
            schemas: Immutable.deep_freeze(schemas || {}),
            security_schemes: Immutable.deep_freeze(security_schemes || {}),
            mappings: Immutable.deep_freeze(mappings || {}),
            diagnostics: Immutable.deep_freeze(Array(diagnostics)),
            provenance: Immutable.deep_freeze(Array(provenance))
          )
        end
      end
    end
  end
end
