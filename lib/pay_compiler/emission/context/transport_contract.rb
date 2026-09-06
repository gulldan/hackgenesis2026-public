# frozen_string_literal: true

require_relative "../../transport/origin"

module PayCompiler
  module Emission
    module ContextParts
      class TransportContract
        attr_reader :provider_origins, :provider_server_urls, :default_server_url, :oauth_origins

        # An origin the compiler could not prove and an origin it could prove
        # are different facts, and only the first one is reported by
        # WIRE-SERVER-SCOPE-001. Neither is a reason to withhold the artifacts:
        # the allowlist is compiled into the service, so an empty one is a
        # service that refuses every base URL it is configured with. Refusing to
        # emit would hide the report that says which servers disagreed.
        def initialize(raw:)
          plan = Support.plain(raw || {})
          unless plan.is_a?(Hash)
            raise InvalidCompilation, "MIR transport plan must be an object"
          end

          @provider_origins = canonical_origin_array(plan["provider_origins"], "provider_origins")
          @provider_server_urls = Array(plan["provider_server_urls"]).map(&:to_s).uniq.sort.freeze
          # The document's first server, kept apart from the sorted canonical list.
          declared = plan["default_server_url"]
          @default_server_url = declared.nil? ? @provider_server_urls.first : declared.to_s.freeze
          @oauth_origins = canonical_oauth_origins(plan["oauth_origins"])
          freeze
        end

        def oauth_origin(operation_id)
          oauth_origins[operation_id.to_s]
        end

        private

        def canonical_origin_array(value, name)
          origins = Array(value).map(&:to_s)
          unless origins == origins.uniq.sort && origins.all? { |origin| canonical_origin?(origin) }
            raise InvalidCompilation, "MIR transport #{name} must contain sorted canonical HTTPS origins"
          end

          origins.freeze
        end

        def canonical_oauth_origins(value)
          entries = value || {}
          unless entries.is_a?(Hash)
            raise InvalidCompilation, "MIR transport oauth_origins must be an object"
          end

          normalized = entries.to_h { |operation_id, origin| [operation_id.to_s, origin.to_s] }
          unless normalized.keys == normalized.keys.sort && normalized.values.all? { |origin| canonical_origin?(origin) }
            raise InvalidCompilation, "MIR transport oauth_origins must map sorted operation ids to canonical HTTPS origins"
          end

          Domain::Immutable.deep_freeze(normalized)
        end

        def canonical_origin?(value)
          Transport::Origin.parse(value).canonical == value
        rescue Transport::Invalid
          false
        end
      end
    end
  end
end
