# frozen_string_literal: true

require_relative "base_emitter"

module PayCompiler
  module Emission
    module RubyService
      class DefinitionsEmitter < BaseEmitter
        def emit
          emit_header
          emit_class_open
          emit_runtime_errors
          emit_constants
          emit_money_types
          emit_oauth_token_cache
          emit_callback_key_cache
        end

        private

        def emit_header
          writer << "# frozen_string_literal: true"
          writer << ""
          writer << "# Generated deterministically by PayCompiler. Do not edit by hand."
          writer << "require \"bigdecimal\""
          writer << "require \"digest\""
          writer << "require \"ipaddr\""
          writer << "require \"json\""
          writer << "require \"net/http\""
          writer << "require \"openssl\""
          writer << "require \"socket\""
          writer << "require \"time\""
          writer << "require \"timeout\""
          writer << "require \"uri\""
          writer << ""
        end

        def emit_class_open
          writer << "class Provider::#{context.provider_class}Service < Provider::BaseService"
        end

        def emit_runtime_errors
          writer << "  class TransportError < StandardError; end"
          writer << "  class ConfigurationError < StandardError; end"
          writer << "  class ResultContractError < StandardError; end"
          writer << "  class RequestError < StandardError; end"
          writer << "  class ProviderResponseError < StandardError; end"
          writer << "  class CallbackInputError < StandardError; end"
          writer << "  MAX_PROVIDER_RESPONSE_BODY_BYTES = 1_048_576"
          writer << "  MAX_PROVIDER_RESPONSE_HEADER_BYTES = 4_096"
          writer << "  TRANSPORT_EXCEPTIONS = ["
          writer << "    IOError, SystemCallError, Timeout::Error, SocketError,"
          writer << "    OpenSSL::SSL::SSLError, Net::ProtocolError,"
          writer << "    Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError"
          writer << "  ].uniq.freeze"
          writer << ""
          writer << "  ProviderHttpResponse = Data.define(:code, :body, :headers) do"
          writer << "    def each_header(&block)"
          writer << "      return enum_for(:each_header) unless block"
          writer << ""
          writer << "      headers.each(&block)"
          writer << "    end"
          writer << ""
          writer << "    def [](name)"
          writer << "      headers.find { |key, _value| key.casecmp?(name.to_s) }&.last"
          writer << "    end"
          writer << "  end"
          writer << ""
        end

        def emit_constants
          auth = context.auth
          create = context.create_operation
          status = context.status_operation

          writer.section(symbol: "configuration", source: context.provenance_for(:configuration)) do
            writer << "  PROVIDER_NAME = #{ruby(context.provider_name)}.freeze"
            writer << "  BASE_URL_ENV = #{ruby("#{context.env_prefix}_BASE_URL")}.freeze"
            # There is no separate platform config that registers a provider:
            # the address is a fact of the OpenAPI document. The variable stays
            # an override for staging or sandbox, and a document that proves no
            # server compiles a nil default, which still refuses to send.
            writer << "  DEFAULT_BASE_URL = #{ruby_or_nil(context.default_server_url)}"
            writer << "  ALLOW_INSECURE_LOOPBACK_ENV = #{ruby("#{context.env_prefix}_ALLOW_INSECURE_LOOPBACK")}.freeze"
            writer << "  ALLOWED_PROVIDER_ORIGINS = #{context.provider_origins.inspect}.freeze"
            writer << "  AUTH_PLANS = #{deep_frozen_literal(context.operation_auth_plans)}"
            writer << "  AUTH_ROLE_OPERATIONS = #{context.operation_auth_roles.inspect}.freeze"
            writer << "  AUTH_HEADER = #{ruby_or_nil(auth["header"])}"
            writer << "  AUTH_VALUE_ENV = #{ruby_or_nil(auth["env"])}"
            writer << "  AUTH_SCHEME = #{ruby_or_nil(auth["scheme"])}"
            emit_auth_constants
            writer << "  CALLBACK_SIGNATURE_HEADER = #{ruby_or_nil(context.signature_header)}"
            writer << "  CALLBACK_SIGNATURE_ALGORITHM = #{ruby_or_nil(context.signature_algorithm)}"
            writer << "  CALLBACK_SIGNATURE_ENCODING = #{ruby_or_nil(context.signature_encoding)}"
            writer << "  CALLBACK_SIGNATURE_MATERIAL = #{ruby(context.signature_material)}.freeze"
            writer << "  CALLBACK_SIGNATURE_TOLERANCE_SECONDS = #{integer_or_nil(context.signature_tolerance_seconds)}"
            writer << "  CALLBACK_INBOUND_AUTH = #{deep_frozen_literal(context.callback_inbound_auth)}"
            writer << "  CALLBACK_SECRET_ENV = #{ruby("#{context.env_prefix}_CALLBACK_SECRET")}.freeze"
            if context.signature_algorithm == "jws-rs256"
              writer << "  CALLBACK_PUBLIC_KEY_ENV = #{ruby("#{context.env_prefix}_CALLBACK_PUBLIC_KEY")}.freeze"
              writer << "  CALLBACK_JWKS_ENV = #{ruby("#{context.env_prefix}_CALLBACK_JWKS")}.freeze"
              writer << "  CALLBACK_JWKS_PATH = #{ruby_or_nil(context.callback_jwks_path)}"
            end
            writer << "  MAX_CALLBACK_BODY_BYTES = 1_048_576"
            writer << "  MAX_CALLBACK_SIGNATURE_BYTES = 16_384"
            writer << "  CREATE_METHOD = #{ruby_or_nil(create&.method)}"
            writer << "  CREATE_MEDIA_TYPE = #{ruby_or_nil(create&.request_media_type)}"
            writer << "  CREATE_OPERATION_ID = #{ruby_or_nil(create&.id)}"
            writer << "  CREATE_PATH = #{ruby_or_nil(create&.path)}"
            writer << "  CREATE_PATH_BINDINGS = #{context.path_bindings_for(:create).inspect}.freeze"
            unless context.configuration_headers.empty?
              writer << "  CONFIGURATION_HEADERS = #{context.configuration_headers.inspect}.freeze"
            end
            unless context.configuration_query.empty?
              writer << "  CONFIGURATION_QUERY = #{context.configuration_query.inspect}.freeze"
            end
            writer << "  CREATE_STATUS_PATH = #{ruby_or_nil(context.response_status_path(create))}"
            writer << "  CREATE_STATUS_DEFAULT = #{ruby_or_nil(context.response_status_default(create))}"
            writer << "  CREATE_PROVIDER_ID_PATH = #{ruby_or_nil(context.response_provider_id_path(create))}"
            writer << "  CREATE_PROVIDER_ID_TYPE = #{ruby_or_nil(context.response_provider_id_type(create))}"
            writer << "  CREATE_PLATFORM_ID_PATH = #{ruby_or_nil(context.response_platform_id_path(create))}"
            writer << "  CREATE_PLATFORM_ID_TYPE = #{ruby_or_nil(context.response_platform_id_type(create))}"
            writer << "  CREATE_AMOUNT_PATH = #{ruby_or_nil(context.response_amount_path(create))}"
            writer << "  CREATE_REQUIRE_AMOUNT = #{context.response_amount_required?(create)}"
            writer << "  CREATE_REQUIRE_PLATFORM_ID = #{context.response_platform_id_required?(create)}"
            writer << "  CREATE_REQUIRE_CURRENCY = #{context.response_currency_required?(create)}"
            writer << "  CREATE_CURRENCY_PATH = #{ruby_or_nil(context.response_currency_path(create))}"
            writer << "  CREATE_RETRY_POLICY = #{ruby(context.response_retry_policy(create))}.freeze"
            writer << "  CREATE_UNKNOWN_OUTCOME = #{deep_frozen_literal(context.response_unknown_outcome(create))}"
            writer << "  CREATE_RESPONSE_ACTIONS = #{deep_frozen_literal(context.response_actions(create))}"
            writer << "  FOLLOW_UP_STEPS = #{deep_frozen_literal(context.follow_up_steps)}"
            writer << "  STATUS_METHOD = #{ruby_or_nil(status&.method)}"
            writer << "  STATUS_MEDIA_TYPE = #{ruby_or_nil(status&.request_media_type)}"
            writer << "  STATUS_OPERATION_ID = #{ruby_or_nil(status&.id)}"
            writer << "  STATUS_PATH = #{ruby_or_nil(status&.path)}"
            writer << "  STATUS_PATH_BINDINGS = #{context.path_bindings_for(:status).inspect}.freeze"
            writer << "  STATUS_REQUEST_FIELDS = #{deep_frozen_literal(context.status_request_fields)}"
            writer << "  STATUS_REQUEST_CONTRACT = #{deep_frozen_literal(context.payload_contract_for(status))}"
            writer << "  STATUS_RESPONSE_STATUS_PATH = #{ruby_or_nil(context.response_status_path(status))}"
            writer << "  STATUS_RESPONSE_PROVIDER_ID_PATH = #{ruby_or_nil(context.response_provider_id_path(status))}"
            writer << "  STATUS_RESPONSE_PROVIDER_ID_TYPE = #{ruby_or_nil(context.response_provider_id_type(status))}"
            writer << "  STATUS_RESPONSE_PLATFORM_ID_PATH = #{ruby_or_nil(context.response_platform_id_path(status))}"
            writer << "  STATUS_RESPONSE_PLATFORM_ID_TYPE = #{ruby_or_nil(context.response_platform_id_type(status))}"
            writer << "  STATUS_RESPONSE_AMOUNT_PATH = #{ruby_or_nil(context.response_amount_path(status))}"
            writer << "  STATUS_REQUIRE_AMOUNT = #{context.response_amount_required?(status)}"
            writer << "  STATUS_REQUIRE_PLATFORM_ID = #{context.response_platform_id_required?(status)}"
            writer << "  STATUS_REQUIRE_CURRENCY = #{context.response_currency_required?(status)}"
            writer << "  STATUS_RESPONSE_CURRENCY_PATH = #{ruby_or_nil(context.response_currency_path(status))}"
            writer << "  STATUS_RESPONSE_ACTIONS = #{deep_frozen_literal(context.response_actions(status))}"
            writer << "  CALLBACK_SUPPORTED = #{context.callback?}"
            writer << "  CALLBACK_EVENT_PATH = #{ruby_or_nil(context.callback_event_path)}"
            writer << "  CALLBACK_STATUS_PATH = #{ruby_or_nil(context.callback_status_path)}"
            writer << "  CALLBACK_PROVIDER_ID_PATH = #{ruby_or_nil(context.callback_provider_id_path)}"
            writer << "  CALLBACK_DELIVERY_ID_PATH = #{ruby_or_nil(context.callback_delivery_id_path)}"
            writer << "  CALLBACK_PLATFORM_ID_PATH = #{ruby_or_nil(context.callback_platform_id_path)}"
            writer << "  CALLBACK_AMOUNT_PATH = #{ruby_or_nil(context.callback_amount_path)}"
            writer << "  CALLBACK_CURRENCY_PATH = #{ruby_or_nil(context.callback_currency_path)}"
            writer << "  CALLBACK_EVENT_TIMESTAMP_PATH = #{ruby_or_nil(context.callback_event_timestamp_path)}"
            writer << "  CALLBACK_TRANSITION_METHOD = #{ruby(context.callback_transition_method)}.freeze"
            writer << "  CALLBACK_APPROVE_METHOD = #{ruby(context.callback_transition_helpers.fetch('approve'))}.freeze"
            writer << "  CALLBACK_REJECT_METHOD = #{ruby(context.callback_transition_helpers.fetch('reject'))}.freeze"
            writer << "  CREATE_SUCCESS_CODES = #{context.success_codes(create).inspect}.freeze"
            writer << "  STATUS_SUCCESS_CODES = #{context.success_codes(status).inspect}.freeze"
            writer << "  MONEY_OPCODE = #{ruby(context.money_encoding["opcode"].to_s)}.freeze"
            writer << "  MONEY_SCALE = #{ruby(context.money_scale)}.freeze"
            writer << "  MONEY_REPRESENTATION = #{ruby(context.money_representation)}.freeze"
            writer << "  MONEY_ROUNDING = #{context.money_rounding.inspect}"
            writer << "  MONEY_DECIMAL_PLACES = #{integer_or_nil(context.money_decimal_places)}"
            writer << "  MONEY_FORMAT_UNRESOLVED = #{context.money_format_unresolved?}"
            writer << "  MONEY_OBJECT_FIELDS = #{money_object_fields_literal}"
            writer << "  MONEY_AMOUNT_REPRESENTATION = #{ruby(context.money_amount_representation)}.freeze"
            writer << "  MONEY_CURRENCY_PATH = #{ruby(context.money_currency_path)}.freeze"
            writer << "  MONEY_EXPONENT_PATH = #{ruby_or_nil(context.money_exponent_path)}"
            writer << "  MONEY_DEFAULT_EXPONENT = #{integer_or_nil(context.money_default_exponent)}"
            writer << "  MONEY_DEFAULT_CURRENCY = #{ruby_or_nil(context.money_default_currency)}"
            writer << "  PLATFORM_CURRENCY = #{ruby_or_nil(context.platform_currency)}"
            writer << "  CURRENCY_EXPONENTS = #{currency_exponents_literal}"
            writer << "  MINIMUM_AMOUNT = #{context.minimum_amount ? "BigDecimal(#{ruby(context.minimum_amount)})" : 'nil'}"
            writer << "  MINIMUM_AMOUNT_EXCLUSIVE = #{context.minimum_amount_exclusive?}"
            writer << "  MAXIMUM_AMOUNT = #{context.maximum_amount ? "BigDecimal(#{ruby(context.maximum_amount)})" : 'nil'}"
            writer << "  MAXIMUM_AMOUNT_EXCLUSIVE = #{context.maximum_amount_exclusive?}"
            writer << "  AMOUNT_MULTIPLE_OF = #{context.amount_multiple_of ? "BigDecimal(#{ruby(context.amount_multiple_of)})" : 'nil'}"
            writer << "  PHONE_PATTERN = #{context.phone_pattern ? "Regexp.new(#{ruby(context.phone_pattern)}, timeout: 0.05)" : 'nil'}"
            writer << "  EXTERNAL_ID_MAX_LENGTH = #{integer_or_nil(context.external_id_max_length)}"
            writer << "  ALLOWED_CURRENCIES = #{context.currencies.inspect}.freeze"
            writer << "  ALLOWED_RECIPIENT_TYPES = #{context.recipient_types.inspect}.freeze"
            writer << "  # The methods the platform stores nested inside the payout requisite,"
            writer << "  # from the target profile. Every other method's fields are flat on it."
            writer << "  NESTED_RECIPIENT_TYPES = #{context.nested_recipient_types.inspect}.freeze"
            writer << "  DEFAULT_RECIPIENT_TYPE = #{ruby_or_nil(context.default_recipient_type)}"
            writer << "  REQUEST_PAYLOAD_CONTRACT = #{deep_frozen_literal(context.request_payload_contract)}"
            writer << "  CALLBACK_EVENTS = #{context.callback_events.inspect}.freeze"
            writer << "  CALLBACK_EVENT_STATUS_MAP = #{context.callback_event_status_map.inspect}.freeze"
            writer << "  UNKNOWN_STATUS = \"in_progress\".freeze"
            writer << "  UNKNOWN_ERROR = \"provider_error\".freeze"
            writer << ""
          end

          emit_request_method_table
          emit_hash_constant("STATUS_MAP", context.status_map, :statuses)
          emit_hash_constant("ERROR_MAP", context.error_map, :errors)
          writer << "  # Codes the platform contract reads as a limit on this operation's amount:"
          writer << "  # refused as a validation failure whatever HTTP status carries them."
          writer << "  AMOUNT_LIMIT_CODES = #{context.error_map.keys.select { |code| Analysis::ErrorInference.amount_limit_code?(code) }.inspect}.freeze"
          emit_field_mappings
        end

        # `request_method` names a logical action, not an HTTP verb. The table
        # is the whole dispatch: create_request and check_conditions read it,
        # and an action that is not a key in it is refused by name.
        def emit_request_method_table
          writer.section(symbol: "REQUEST_METHODS", source: context.provenance_for(:create_request, fallback: context.create_operation&.source)) do
            writer << "  # Logical action => the provider operation that performs it, and the"
            writer << "  # preconditions check_conditions applies before it is performed."
            writer << "  REQUEST_METHODS = {"
            actions.actions.each do |name, action|
              writer << "    #{ruby(name)} => #{deep_frozen_literal(action)},"
            end
            writer << "  }.freeze"
            writer << "  REQUEST_METHOD_ALIASES = #{deep_frozen_literal(actions.aliases)}"
            writer << "  DEFAULT_REQUEST_METHOD = #{ruby(actions.default_action)}.freeze"
            writer << "  # Conditional requirements reconstructed from field prose and settled on"
            writer << "  # the required_if axis of decisions.lock.yml. An unsettled rule is"
            writer << "  # reported in INTEGRATION.md and enforced by nothing."
            writer << "  CONDITIONAL_REQUIREMENTS = #{deep_frozen_literal(actions.conditional_requirements)}"
            writer << "  RECIPIENT_SOURCE_PATH = #{ruby_or_nil(recipient_source_path)}"
            writer << ""
          end
        end

        # The platform field the compiled request maps onto the provider's
        # recipient object. It is read from the field mapping, never named in
        # the compiler, so no payment scheme and no provider is hard-coded here.
        def recipient_source_path
          context.field_mappings.find { |mapping| mapping.target == "recipient" }&.source
        end

        def emit_money_types
          writer << "  class MoneyInputError < ArgumentError; end"
          writer << "  class MoneyPrecisionError < MoneyInputError; end"
          writer << "  class MoneyCurrencyError < MoneyInputError; end"
          writer << ""
          writer << "  # A validated platform amount. Conversion methods either preserve it"
          writer << "  # exactly or raise before an HTTP request can be built."
          writer << "  class MoneyAmount"
          writer << "    MAX_INPUT_BYTES = 256"
          writer << "    MAX_ABS_EXPONENT = 256"
          writer << "    MAX_DECIMAL_PLACES = 256"
          writer << '    DECIMAL_SYNTAX = /\\A[+-]?(?:\\d+(?:\\.\\d*)?|\\.\\d+)(?:[eE]([+-]?\\d+))?\\z/'
          writer << ""
          writer << "    attr_reader :decimal"
          writer << ""
          writer << "    def initialize(value)"
          writer << "      raise MoneyInputError, \"amount is required\" if value.nil?"
          writer << "      raise MoneyInputError, \"binary floating-point amounts are not accepted\" if value.is_a?(Float)"
          writer << ""
          writer << "      text = value.to_s"
          writer << "      raise MoneyInputError, \"amount is required\" if text.empty?"
          writer << "      raise MoneyInputError, \"amount exceeds \#{MAX_INPUT_BYTES} bytes\" if text.bytesize > MAX_INPUT_BYTES"
          writer << "      match = DECIMAL_SYNTAX.match(text)"
          writer << "      raise MoneyInputError, \"amount is not a decimal\" unless match"
          writer << "      exponent = match[1]"
          writer << "      if exponent && Integer(exponent).abs > MAX_ABS_EXPONENT"
          writer << "        raise MoneyInputError, \"amount exponent exceeds \#{MAX_ABS_EXPONENT}\""
          writer << "      end"
          writer << ""
          writer << "      @decimal = BigDecimal(text)"
          writer << "      raise MoneyInputError, \"amount must be finite\" unless @decimal.finite?"
          writer << "      raise MoneyInputError, \"amount must be positive\" unless @decimal.positive?"
          writer << "    rescue ArgumentError => error"
          writer << "      raise if error.is_a?(MoneyInputError)"
          writer << ""
          writer << "      raise MoneyInputError, \"amount is not a decimal\""
          writer << "    end"
          writer << ""
          writer << "    def scaled_integer(factor)"
          writer << "      scaled = decimal * BigDecimal(factor.to_s)"
          writer << "      return scaled.to_i if scaled.frac.zero?"
          writer << ""
          writer << "      raise MoneyPrecisionError, \"amount is not exactly representable at factor \#{factor}\""
          writer << "    end"
          writer << ""
          writer << "    def fixed_decimal(places)"
          writer << "      width = Integer(places)"
          writer << "      raise MoneyInputError, \"decimal places must be non-negative\" if width.negative?"
          writer << "      raise MoneyInputError, \"decimal places exceed \#{MAX_DECIMAL_PLACES}\" if width > MAX_DECIMAL_PLACES"
          writer << ""
          writer << "      digits = scaled_integer(10**width).to_s.rjust(width + 1, \"0\")"
          writer << "      return digits if width.zero?"
          writer << ""
          writer << "      \"\#{digits[0...-width]}.\#{digits[-width..]}\""
          writer << "    end"
          writer << "  end"
          writer << ""
          writer << "  # Provider responses may carry zero even though outbound"
          writer << "  # money-moving requests must be strictly positive."
          writer << "  class ProviderMoneyAmount"
          writer << "    MAX_INPUT_BYTES = MoneyAmount::MAX_INPUT_BYTES"
          writer << "    MAX_ABS_EXPONENT = MoneyAmount::MAX_ABS_EXPONENT"
          writer << "    DECIMAL_SYNTAX = MoneyAmount::DECIMAL_SYNTAX"
          writer << ""
          writer << "    attr_reader :decimal"
          writer << ""
          writer << "    def initialize(value)"
          writer << "      raise MoneyInputError, \"amount is required\" if value.nil?"
          writer << "      raise MoneyInputError, \"binary floating-point amounts are not accepted\" if value.is_a?(Float)"
          writer << ""
          writer << "      text = value.to_s"
          writer << "      raise MoneyInputError, \"amount is required\" if text.empty?"
          writer << "      raise MoneyInputError, \"amount exceeds \#{MAX_INPUT_BYTES} bytes\" if text.bytesize > MAX_INPUT_BYTES"
          writer << "      match = DECIMAL_SYNTAX.match(text)"
          writer << "      raise MoneyInputError, \"amount is not a decimal\" unless match"
          writer << "      exponent = match[1]"
          writer << "      if exponent && Integer(exponent).abs > MAX_ABS_EXPONENT"
          writer << "        raise MoneyInputError, \"amount exponent exceeds \#{MAX_ABS_EXPONENT}\""
          writer << "      end"
          writer << ""
          writer << "      @decimal = BigDecimal(text)"
          writer << "      raise MoneyInputError, \"amount must be finite\" unless @decimal.finite?"
          writer << "      raise MoneyInputError, \"provider amount must not be negative\" if @decimal.negative?"
          writer << "    rescue ArgumentError => error"
          writer << "      raise if error.is_a?(MoneyInputError)"
          writer << ""
          writer << "      raise MoneyInputError, \"amount is not a decimal\""
          writer << "    end"
          writer << "  end"
          writer << ""
          writer << "  # JSON's number and string types are distinct. BigDecimal's stock JSON"
          writer << "  # extension emits a quoted value, so this wrapper writes validated"
          writer << "  # decimal digits as a JSON number without converting through Float."
          writer << "  class JsonNumber"
          writer << "    def initialize(value)"
          writer << "      raise JSON::GeneratorError, \"non-finite JSON number\" unless value.finite?"
          writer << ""
          writer << "      @text = value.to_s(\"F\").freeze"
          writer << "    end"
          writer << ""
          writer << "    def to_json(*)"
          writer << "      @text"
          writer << "    end"
          writer << "  end"
          writer << ""
        end

        # Every credential the selected security requirement asks for, and the
        # environment variable each one is provisioned in. Only names are ever
        # emitted: a generated file never contains a credential value, a
        # certificate or a private key.


        def emit_auth_constants
          credential = context.auth_credentials.find { |item| item["kind"] == "basic" && item["header"] }
          if credential
            writer << "  AUTH_USERNAME_ENV = #{ruby(credential.fetch("username_env"))}.freeze"
            writer << "  AUTH_PASSWORD_ENV = #{ruby(credential.fetch("password_env"))}.freeze"
          end

          additional = context.auth_credentials.select { |item| item["header"] }.drop(1)
          unless additional.empty?
            writer << "  # The requirement is a conjunction: these credentials travel with the"
            writer << "  # primary one on every request, they are not alternatives to it."
            writer << "  AUTH_ADDITIONAL_HEADERS = ["
            additional.each do |item|
              writer << "    { \"header\" => #{ruby(item.fetch("header"))}, \"env\" => #{ruby(item.fetch("env"))}, \"scheme\" => #{ruby_or_nil(item["scheme"])} },"
            end
            writer << "  ].freeze"
          end

          emit_credential_list_constant("AUTH_QUERY_PARAMETERS", "query")
          emit_credential_list_constant("AUTH_COOKIES", "cookie")
          emit_oauth_constants
          emit_mutual_tls_constants
          emit_request_signature_constants
        end

        def emit_credential_list_constant(name, key)
          entries = context.auth_credentials.select { |item| item[key] }
          return if entries.empty?

          writer << "  #{name} = ["
          entries.each { |item| writer << "    { \"name\" => #{ruby(item.fetch(key))}, \"env\" => #{ruby(item.fetch("env"))} }," }
          writer << "  ].freeze"
        end

        def emit_oauth_constants
          oauth = context.oauth
          return unless oauth

          writer << "  OAUTH_TOKEN_URL = #{ruby_or_nil(oauth["token_url"])}"
          writer << "  OAUTH_TOKEN_PATH = #{ruby_or_nil(oauth["token_path"])}"
          writer << "  OAUTH_TOKEN_URL_ENV = #{ruby(oauth.fetch("token_url_env"))}.freeze"
          writer << "  OAUTH_TOKEN_MEDIA_TYPE = #{ruby(oauth.fetch("token_media_type"))}.freeze"
          writer << "  OAUTH_GRANT_TYPE = #{ruby(oauth.fetch("grant_type"))}.freeze"
          writer << "  OAUTH_SCOPES = #{oauth.fetch("scopes").inspect}.freeze"
          writer << "  OAUTH_CLIENT_AUTH_METHOD = #{ruby(oauth.fetch("client_auth_method"))}.freeze"
          writer << "  OAUTH_CLIENT_ID_ENV = #{ruby(oauth.fetch("client_id_env"))}.freeze"
          writer << "  OAUTH_CLIENT_SECRET_ENV = #{ruby(oauth.fetch("client_secret_env"))}.freeze"
          writer << "  OAUTH_ACCESS_TOKEN_FIELD = #{ruby(oauth.fetch("access_token_field"))}.freeze"
          writer << "  OAUTH_EXPIRES_IN_FIELD = #{ruby(oauth.fetch("expires_in_field"))}.freeze"
          writer << "  OAUTH_TOKEN_TYPE_FIELD = #{ruby(oauth.fetch("token_type_field"))}.freeze"
          writer << "  OAUTH_TOKEN_TYPE = #{ruby(oauth.fetch("token_type"))}.freeze"
          writer << "  # Margin subtracted from the declared lifetime, so a token cannot expire"
          writer << "  # between the cache check and the provider reading the header."
          writer << "  OAUTH_EXPIRY_SKEW_SECONDS = 60"
          writer << "  # Used only when the provider answers without a lifetime at all."
          writer << "  OAUTH_DEFAULT_LIFETIME_SECONDS = 300"
        end

        def emit_mutual_tls_constants
          mutual_tls = context.mutual_tls
          return unless mutual_tls

          writer << "  # Mutual TLS. Every variable names a PATH on disk; a private key never"
          writer << "  # travels through an environment variable and never appears in a file"
          writer << "  # this compiler writes."
          writer << "  CLIENT_CERTIFICATE_ENV = #{ruby(mutual_tls.fetch("certificate_env"))}.freeze"
          writer << "  CLIENT_KEY_ENV = #{ruby(mutual_tls.fetch("key_env"))}.freeze"
          writer << "  CLIENT_KEY_PASSWORD_ENV = #{ruby(mutual_tls.fetch("key_password_env"))}.freeze"
          writer << "  CA_BUNDLE_ENV = #{ruby(mutual_tls.fetch("ca_bundle_env"))}.freeze"
        end

        def emit_request_signature_constants
          signing = context.request_signing
          return unless signing

          writer << "  # The provider requires a signature over the exact request body in"
          writer << "  # addition to the credential above. Both are sent on every request that"
          writer << "  # carries a body; neither is an alternative to the other."
          writer << "  REQUEST_SIGNATURE_HEADER = #{ruby(signing.fetch("header"))}.freeze"
          writer << "  REQUEST_SIGNATURE_DIGEST = #{ruby(signing.fetch("digest"))}.freeze"
          writer << "  REQUEST_SIGNATURE_ENCODING = #{ruby(signing.fetch("encoding"))}.freeze"
          writer << "  REQUEST_SIGNATURE_ROLES = #{signing.fetch("roles").inspect}.freeze"
          writer << "  REQUEST_SIGNATURE_SECRET_ENV = #{ruby(signing.fetch("secret_env"))}.freeze"
          writer << "  REQUEST_SIGNATURE_FALLBACK_SECRET_ENV = #{ruby(signing.fetch("fallback_secret_env"))}.freeze"
        end

        # A client-credentials token is issued per client, not per request, and
        # the token endpoint is rate-limited far harder than the API. The cache
        # therefore lives on the class and is shared by every instance.


        def emit_oauth_token_cache
          return unless context.operation_auth_plans.values.any? { |plan| plan["oauth"] }

          writer << "  OAUTH_TOKEN_LOCK = Mutex.new"
          writer << "  @oauth_tokens = {}"
          writer << ""
          writer << "  class << self"
          writer << "    def cached_oauth_token(cache_key = \"default\")"
          writer << "      OAUTH_TOKEN_LOCK.synchronize do"
          writer << "        cached = @oauth_tokens[cache_key]"
          writer << "        return cached if cached && cached.fetch(\"expires_at\") > Time.now.to_i"
          writer << ""
          writer << "        @oauth_tokens[cache_key] = yield"
          writer << "      end"
          writer << "    end"
          writer << ""
          writer << "    # Called when the provider answers 401: the cached token is either"
          writer << "    # revoked or expired earlier than it claimed, and the next request"
          writer << "    # must mint a new one instead of replaying the rejected one."
          writer << "    def reset_oauth_token!(cache_key = nil)"
          writer << "      OAUTH_TOKEN_LOCK.synchronize do"
          writer << "        cache_key ? @oauth_tokens.delete(cache_key) : @oauth_tokens.clear"
          writer << "      end"
          writer << "    end"
          writer << "  end"
          writer << ""
        end

        def emit_callback_key_cache
          return unless context.signature_algorithm == "jws-rs256"

          writer << "  CALLBACK_JWKS_LOCK = Mutex.new"
          writer << "  @callback_jwks = nil"
          writer << ""
          writer << "  class << self"
          writer << "    def cached_callback_jwks(cache_key)"
          writer << "      CALLBACK_JWKS_LOCK.synchronize do"
          writer << "        cached = @callback_jwks"
          writer << "        return cached.fetch(\"keys\") if cached && cached.fetch(\"key\") == cache_key && cached.fetch(\"expires_at\") > Time.now.to_i"
          writer << ""
          writer << "        keys = yield"
          writer << "        @callback_jwks = { \"key\" => cache_key, \"keys\" => keys, \"expires_at\" => Time.now.to_i + 300 }"
          writer << "        keys"
          writer << "      end"
          writer << "    end"
          writer << "  end"
          writer << ""
        end

        def emit_hash_constant(name, values, provenance_key)
          writer.section(symbol: name, source: context.provenance_for(provenance_key)) do
            writer << "  #{name} = {"
            values.each { |key, value| writer << "    #{ruby(key)} => #{ruby(value)}," }
            writer << "  }.freeze"
            writer << ""
          end
        end

        def emit_field_mappings
          source = context.provenance_for(:fields)
          writer.section(symbol: "FIELD_MAPPINGS", source: source) do
            context.unresolved_request_fields.each do |field|
              writer << "  # FIELD-UNMAPPED-001: #{field} has no resolved platform source and is deliberately not sent."
            end
            mappings = context.field_mappings.map do |field|
              transform = field.transform
              transform ||= "money" if field.target.split(".").last == "amount"
              transform ||= "recipient" if field.target.split(".").last == "recipient"
              { "source" => field.source, "target" => field.target, "transform" => transform }
            end
            writer << "  FIELD_MAPPINGS = #{deep_frozen_literal(mappings)}"
            writer << ""
          end
        end

        def money_object_fields_literal
          fields = context.money_object_fields
          pairs = fields.keys.sort.map { |key| "#{ruby(key)} => #{ruby(fields[key])}" }
          "{ #{pairs.join(', ')} }.freeze"
        end

        def currency_exponents_literal
          pairs = context.currency_exponents.keys.sort.map do |currency|
            "#{ruby(currency)} => #{Integer(context.currency_exponents.fetch(currency))}"
          end
          "{ #{pairs.join(', ')} }.freeze"
        end
      end
    end
  end
end
