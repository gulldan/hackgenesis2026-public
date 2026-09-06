# frozen_string_literal: true

require "forwardable"
require_relative "schema_examples"
require_relative "support"
require_relative "../domain/immutable"
require_relative "../money/amount"
require_relative "../money/currency_registry"

module PayCompiler
  module Emission
    class InvalidCompilation < ArgumentError; end

    Operation = Struct.new(
      :id,
      :method,
      :path,
      :direction,
      :role,
      :request_schema,
      :request_media_type,
      :responses,
      :parameters,
      :auth,
      :source,
      keyword_init: true
    )

    FieldMapping = Struct.new(:source, :target, :transform, :source_info, keyword_init: true)
  end
end

require_relative "context/mir_reader"
require_relative "context/schema_navigator"
require_relative "context/money_contract"
require_relative "context/normalizer"
require_relative "context/request_contract"
require_relative "context/response_contract"
require_relative "context/callback_contract"
require_relative "context/authorization_contract"
require_relative "context/transport_contract"

module PayCompiler
  module Emission
    class Context
      extend Forwardable

      MONEY_OPCODES = ContextParts::MoneyContract::OPCODES
      DEFAULT_PROVIDER_OPERATION_KEY_PATH = %w[result id].freeze
      PROVIDER_OPERATION_KEY_SEGMENT = /\A[a-z_][a-z0-9_]*\z/

      PROVENANCE_RULES = {
        "money" => %w[MONEY-UNIT],
        "statuses" => %w[STATUS-MAP STATUS- MAP-STATUS],
        "webhook" => %w[SEC-WEBHOOK DIR-INBOUND CORR-],
        "process_callback" => %w[DIR-INBOUND SEC-WEBHOOK],
        "check_conditions" => %w[TYPE-DISCRIM MONEY-UNIT],
        "configuration" => %w[AUTH- DIR-OUTBOUND]
      }.freeze

      attr_reader :provider_name,
        :provider_slug,
        :provider_class,
        :env_prefix,
        :source_path,
        :spec_digest,
        :operations,
        :schemas,
        :status_map,
        :error_map,
        :operation_error_maps,
        :money,
        :unresolved_request_fields,
        :webhook,
        :field_mappings,
        :diagnostics,
        :provenance,
        :metadata

      attr_reader :provider_origins, :provider_server_urls, :default_server_url, :payment_method_aliases

      def_delegators :@money_contract,
        :money_encoding,
        :currency_exponents,
        :minimum_amount,
        :minimum_amount_exclusive?,
        :maximum_amount,
        :maximum_amount_exclusive?,
        :amount_multiple_of,
        :money_scale,
        :money_representation,
        :money_decimal_places,
        :money_rounding,
        :money_object_fields,
        :money_amount_representation,
        :money_currency_path,
        :money_exponent_path,
        :money_default_exponent,
        :money_default_currency,
        :platform_currency,
        :fixture_currency,
        :money_format_unresolved?,
        :money_width_unresolved?,
        :encode_money,
        :decode_money,
        :amount_pattern,
        :currencies

      def_delegators :@request_contract,
        :phone_pattern,
        :external_id_max_length,
        :recipient_types,
        :default_recipient_type,
        :request_payload_contract,
        :payload_contract_for

      def_delegators :@response_contract,
        :follow_up_steps,
        :configuration_parameters,
        :path_bindings_for,
        :idempotency_header,
        :response_status_path,
        :response_status_default,
        :response_provider_id_path,
        :response_provider_id_type,
        :response_platform_id_path,
        :response_platform_id_type,
        :response_amount_path,
        :response_amount_required?,
        :response_platform_id_required?,
        :response_currency_required?,
        :response_currency_path,
        :response_retry_policy,
        :response_unknown_outcome,
        :success_codes,
        :response_actions,
        :response_pairs,
        :status_request_fields,
        :poll_final_statuses,
        :poll_status_path

      def_delegators :@callback_contract,
        :signature_header,
        :signature_algorithm,
        :signature_encoding,
        :signature_material,
        :signature_tolerance_seconds,
        :callback_unverified_policy,
        :callback_transition_helpers,
        :callback_inbound_auth,
        :callback_jwks_path,
        :callback_status_path,
        :callback_provider_id_path,
        :callback_event_path,
        :callback_delivery_id_path,
        :callback_platform_id_path,
        :callback_amount_path,
        :callback_currency_path,
        :callback_event_timestamp_path,
        :callback_events,
        :callback_event_status_map,
        :callback_transition_method

      def_delegators :@authorization_contract,
        :auth,
        :auth_credentials,
        :oauth,
        :mutual_tls,
        :request_signing,
        :auth_notes,
        :operation_auth_plans,
        :operation_auth_roles,
        :auth_credentials_for,
        :oauth_for

      def initialize(compilation, strict_mir: false)
        initialize_identity(compilation)
        hir = Support.read(compilation, :hir, default: nil)
        mir = ContextParts::MirReader.new(
          Support.read(compilation, :mir, default: nil),
          required: strict_mir
        )
        validate_mir_identity!(mir) if strict_mir
        backend = strict_mir ? mir.metadata : nil
        @schemas = immutable(Support.plain(
          strict_mir ? required_backend_component(backend, :schemas, Hash) : Support.read(hir, :schemas, default: {})
        ))
        @metadata = immutable(Support.redact_sensitive(Support.plain(
          Support.read(compilation, :metadata, default: {})
        )))
        @provenance = immutable(Support.redact_sensitive(Support.plain(
          Support.read(compilation, :provenance, default: {})
        )))
        @target_contract = immutable(Support.plain(
          Support.read(mir.metadata, :target_contract, default: {}) || {}
        ))

        normalizer = ContextParts::Normalizer.new(mir: mir, money_opcodes: MONEY_OPCODES)
        raw_operations = if strict_mir
                           required_backend_component(backend, :operations, Array)
                         else
                           Support.read(compilation, :operations, default: [])
                         end
        @operations = normalizer.operations(raw_operations)
        mappings = if strict_mir
                     required_backend_component(backend, :mappings, Hash)
                   else
                     Support.read(compilation, :mappings, default: {})
                   end
        @status_map = if strict_mir
                        immutable(mir.status_map)
                      else
                        normalizer.mapping(Support.read(mappings, :statuses, :status, default: {}), :status)
                      end
        @error_map = normalizer.mapping(Support.read(mappings, :errors, :error, default: {}), :error)
        @operation_error_maps = immutable(operation_error_maps_from(mappings))
        @money = normalizer.money(Support.read(mappings, :money, default: {}))
        @webhook = normalizer.webhook(Support.read(mappings, :webhook, default: {}))
        @field_mappings, @unresolved_request_fields = normalizer.fields(
          Support.read(mappings, :fields, default: {})
        )
        @diagnostics = normalizer.diagnostics(
          Support.read(compilation, :diagnostics, default: []),
          unresolved: unresolved_request_fields,
          create_operation: create_operation
        )

        raw_transport = if mir.available?
                          Support.read(mir.metadata, :transport, default: nil)
                        else
                          Support.read(hir, :transport, default: nil)
                        end
        @transport_contract = ContextParts::TransportContract.new(raw: raw_transport)
        @provider_origins = @transport_contract.provider_origins
        @provider_server_urls = @transport_contract.provider_server_urls
        @default_server_url = @transport_contract.default_server_url

        schema = ContextParts::SchemaNavigator.new(@schemas)
        @money_contract = ContextParts::MoneyContract.new(
          money: money,
          mir: mir,
          schema: schema,
          create_operation: create_operation,
          diagnostics: diagnostics,
          normalizer: normalizer
        )
        @request_contract = ContextParts::RequestContract.new(schema: schema, create_operation: create_operation)
        # Which payment methods the platform stores nested inside the payout
        # requisite rather than flat on it. Only the target profile knows; a
        # provider specification describes its own wire shape, never the
        # platform's storage.
        @nested_requisite_methods = immutable(Support.plain(profile_fact(
          compilation, :payout_requisite, :nested_methods
        )))
        # Platform gateway method names that select a provider payment method
        # (p2p is the platform's word for a card payout), a platform fact too.
        aliases = Support.plain(profile_fact(compilation, :payout_requisite, :method_aliases))
        @payment_method_aliases = immutable(aliases.is_a?(Hash) ? aliases.transform_keys(&:to_s).transform_values(&:to_s) : {})
        @response_contract = ContextParts::ResponseContract.new(
          operations: operations,
          mir: mir,
          schema: schema,
          normalizer: normalizer,
          field_mappings: field_mappings,
          status_operation: status_operation,
          error_map: error_map,
          operation_error_maps: operation_error_maps
        )
        @callback_contract = ContextParts::CallbackContract.new(
          mir: mir,
          schema: schema,
          operation: callback_operation,
          webhook: webhook,
          metadata: metadata,
          status_map: status_map,
          env_prefix: env_prefix,
          provider_identifier_fields: @response_contract.provider_identifier_fields
        )
        @authorization_contract = ContextParts::AuthorizationContract.new(
          raw_plan: Support.read(mappings, :auth_plan, default: nil),
          operations: operations,
          mir: mir,
          env_prefix: env_prefix,
          transport: @transport_contract
        )
        freeze_members
      end

      # Where the platform reads the provider's operation id out of a create
      # payload. It stores the identifier itself, so the service has to hand it
      # over at the path the target profile fixes; nothing here is provider
      # specific. Fixture compilations that carry no lowered target contract
      # fall back to the shipped profile's path so they still emit.
      def provider_operation_key_path
        result = Support.read(@target_contract, :result, default: {})
        path = Array(Support.read(result, :provider_operation_key, default: nil)).map(&:to_s)
        return DEFAULT_PROVIDER_OPERATION_KEY_PATH if path.empty?
        unless path.all? { |segment| PROVIDER_OPERATION_KEY_SEGMENT.match?(segment) }
          raise InvalidCompilation, "target profile result.provider_operation_key path is invalid"
        end

        path.freeze
      end

      def service_filename
        "#{provider_slug}_service.rb"
      end

      def source_map_filename
        "#{service_filename}.map.json"
      end

      def create_operation
        operation_for(:create)
      end

      def status_operation
        operation_for(:status)
      end

      def callback_operation
        operation_for(:callback)
      end

      def callback?
        !callback_operation.nil?
      end

      def operation_for(role)
        operations.find { |operation| operation.role == role.to_s }
      end

      # The payment methods whose requisite the platform stores nested under
      # the method's own name, narrowed to the vocabulary this specification
      # declares. Everything else the platform keeps flat on the requisite
      # hash. A profile that says nothing leaves every declared method
      # eligible, and the shape of the value decides as it always did.
      def nested_recipient_types
        return recipient_types unless @nested_requisite_methods.is_a?(Array)

        (recipient_types & @nested_requisite_methods).freeze
      end

      # Whether the platform stores +type+'s requisite under its own key. A
      # provider that declares no payment-method vocabulary names no key the
      # profile could match, so there the shape of the value decides - which is
      # the same rule the emitted `normalize_recipient` applies.
      def nests_requisite?(type)
        recipient_types.empty? || nested_recipient_types.include?(type.to_s)
      end

      def provenance_for(key, fallback: nil)
        direct = Support.read(provenance, key, key.to_s, default: nil)
        Support.plain(direct || provenance_by_rule(key) || fallback || {})
      end

      # Account-level constants the operator sourced from configuration, keyed
      # by environment variable, with the one sample value every generated
      # check (RSpec, conformance harness) configures for them.
      def configuration_values
        configuration_bindings.to_h { |binding| [binding.fetch(:variable), binding.fetch(:sample)] }
      end

      # The account constants that travel outside the request body, name =>
      # environment variable. They are constants of the integration, so the
      # generated service sends each one on every provider request it makes.
      #
      # ponytail: one table for the whole service rather than one per
      # operation; split it per role if a provider ever needs an account
      # constant on one endpoint that another endpoint rejects.
      def configuration_headers
        configuration_parameters_in("header")
      end

      def configuration_query
        configuration_parameters_in("query")
      end

      # The same constants with what each one is for: the environment variable,
      # the sample value, where on the request the value goes and the decision
      # subject that put it there. One list, so the integration guide and the
      # generated checks cannot disagree about which variables exist.
      def configuration_bindings
        body = field_mappings.filter_map do |field|
          variable = Domain::SemanticFieldClassifier.configuration_variable(field.source)
          next unless variable

          { variable: variable, sample: "configured-#{field.target}",
            target: "request field `#{field.target}`", subject: "field.source.#{field.target}" }
        end
        parameters = configuration_parameters.map do |location, name, variable|
          { variable: variable, sample: "configured-#{name}",
            target: "#{location} parameter `#{name}`", subject: "field.source.#{location}.#{name}" }
        end
        (body + parameters).uniq { |binding| binding.fetch(:variable) }
      end

      private

      def configuration_parameters_in(location)
        configuration_parameters
          .select { |entry| entry.first == location }
          .to_h { |_location, name, variable| [name, variable] }
      end

      def operation_error_maps_from(mappings)
        raw = Support.read(mappings, :operation_errors, default: {})
        return {} unless raw.is_a?(Hash)

        raw.each_with_object({}) do |(operation_id, actions), result|
          next unless actions.is_a?(Hash)

          result[operation_id.to_s] = actions.each_with_object({}) do |(status, action), scoped|
            next if status.to_s.empty? || action.to_s.empty?

            scoped[status.to_s] = action.to_s
          end.freeze
        end
      end

      def initialize_identity(compilation)
        @provider_name = Support.read(compilation, :provider_name).to_s.strip
        raise InvalidCompilation, "compilation.provider_name must not be empty" if @provider_name.empty?

        @provider_slug = Support.snake_case(@provider_name)
        raise InvalidCompilation, "provider_name must contain an ASCII letter or digit" if @provider_slug.empty?

        @provider_class = Support.class_name(@provider_name)
        @env_prefix = @provider_slug.upcase
        @source_path = Support.read(compilation, :source_path)&.to_s&.dup
        @spec_digest = Support.read(compilation, :spec_digest)&.to_s&.dup
      end

      def validate_mir_identity!(mir)
        program = mir.program
        unless program.is_a?(IR::Program)
          raise InvalidCompilation, "production emission requires an IR::Program"
        end
        return if program.provider_name == provider_name

        raise InvalidCompilation,
          "MIR provider #{program.provider_name.inspect} does not match compilation provider #{provider_name.inspect}"
      end

      def required_backend_component(backend, name, type)
        sentinel = Object.new
        value = Support.read(backend, name, default: sentinel)
        if value.equal?(sentinel) || !value.is_a?(type)
          raise InvalidCompilation,
            "MIR metadata must contain #{name} as #{type} for production emission"
        end

        value
      end

      def provenance_by_rule(key)
        prefixes = PROVENANCE_RULES[key.to_s]
        return nil if prefixes.nil? || !provenance.is_a?(Array)

        record = provenance.find do |entry|
          rule = Support.read(entry, :rule, default: "").to_s
          prefixes.any? { |prefix| rule.start_with?(prefix) }
        end
        return nil unless record

        source = Support.read(record, :source, default: {}) || {}
        {
          "pointer" => Support.read(source, :pointer, default: nil),
          "path" => Support.read(source, :path, default: nil),
          "rule" => Support.read(record, :rule, default: nil),
          "decision" => Support.read(record, :decision, default: nil)
        }.compact
      end

      def immutable(value)
        Domain::Immutable.deep_freeze(value)
      end

      # One reading of the target profile's operation table, e.g. the layout
      # the platform stores payout_requisite in. Absent for a compilation that
      # carries no profile, which is what the pre-profile defaults cover.
      def profile_fact(compilation, field, key)
        operation = Support.read(Support.read(compilation, :profile, default: nil), :operation, default: {})
        Support.read(Support.read(operation, field, default: {}), key, default: nil)
      end

      def freeze_members
        %i[
          @provider_name @provider_slug @provider_class @env_prefix @source_path @spec_digest
          @operations @status_map @error_map @money @unresolved_request_fields @webhook
          @field_mappings @diagnostics @provenance @metadata @nested_requisite_methods @payment_method_aliases
          @provider_origins @provider_server_urls @default_server_url
        ].each { |name| immutable(instance_variable_get(name)) }
        freeze
      end
    end
  end
end
