# frozen_string_literal: true

module PayCompiler
  module Conformance
    module MockServer
      class ConstantsEmitter
        def initialize(context:, data:, output:)
          @context = context
          @data = data
          @output = output
        end

        def emit
          auth = context.auth
          machine = data.machine

          output << "  PROVIDER_NAME = #{output.ruby(context.provider_name)}"
          output << "  AUTH_HEADER = #{output.ruby_or_nil(auth["header"])}"
          output << "  AUTH_SCHEME = #{output.ruby_or_nil(auth["scheme"])}"
          output << "  AUTH_ENV = #{output.ruby_or_nil(auth["env"])}"
          output << "  DEFAULT_API_KEY = #{output.ruby(SpecTools.default_api_key(context))}"
          output << "  CALLBACK_SECRET_ENV = #{output.ruby("#{context.env_prefix}_CALLBACK_SECRET")}"
          output << "  DEFAULT_CALLBACK_SECRET = #{output.ruby(SpecTools.default_callback_secret(context))}"
          output << "  CALLBACK_INBOUND_AUTH = #{output.literal(SpecTools.inbound_auth_samples(context), 1)}.freeze"
          output << "  SIGNATURE_HEADER = #{output.ruby_or_nil(context.signature_header)}"
          output << "  SIGNATURE_ALGORITHM = #{output.ruby_or_nil(context.signature_algorithm)}"
          output << "  SIGNATURE_ENCODING = #{output.ruby_or_nil(context.signature_encoding)}"
          output << "  SIGNATURE_TOLERANCE_SECONDS = #{signature_tolerance}"
          output << "  IDEMPOTENCY_HEADER = #{output.ruby_or_nil(data.idempotency_parameter&.fetch("name", nil))}"
          output << "  IDEMPOTENCY_REQUIRED = #{data.idempotency_parameter&.fetch("required", false) == true}"
          output << "  REPLAY_CODE = #{data.replay_code || "nil"}"
          output << "  UNAUTHORIZED_CODE = #{data.error_code_for(%w[401 403], 401)}"
          output << "  VALIDATION_CODE = #{data.error_code_for(%w[422 400], 422)}"
          output << "  NOT_FOUND_CODE = #{data.error_code_for(%w[404], 404)}"
          output << "  CONFLICT_CODE = #{data.error_code_for(%w[409], 409)}"
          output << "  CONTROL_PATH = \"/__advance\""
          output << "  RECORDS_PATH = \"/__records\""
          output << "  SEED_PATH = \"/__seed\""
          output << "  ID_PREFIX = #{output.ruby(data.identifier_prefix)}"
          output << "  REQUEST_AMOUNT_PATH = #{output.ruby_or_nil(data.request_amount_path)}"
          output << "  REQUEST_REFERENCE_PATH = #{output.ruby_or_nil(data.request_reference_path)}"
          output << "  REQUEST_CURRENCY_PATH = #{output.ruby_or_nil(data.request_currency_path)}"
          output << "  STATE_SEQUENCE = #{machine["sequence"].inspect}.freeze"
          output << "  ALL_STATES = #{machine["all"].inspect}.freeze"
          output << "  INITIAL_STATE = #{output.ruby_or_nil(machine["initial"])}"
          output << "  SUCCESS_STATE = #{output.ruby_or_nil(machine["success"])}"
          output << "  FAILURE_STATE = #{output.ruby_or_nil(machine["failure"])}"
          output << "  CANCEL_STATE = #{output.ruby_or_nil(machine["cancel"])}"
          output << "  FINAL_STATES = #{data.final_states.inspect}.freeze"
          emit_callback_constants
          emit_error_constants
          output << ""
        end

        private

        attr_reader :context, :data, :output

        def signature_tolerance
          context.signature_tolerance_seconds ? Integer(context.signature_tolerance_seconds) : "nil"
        end

        def emit_callback_constants
          output << "  CALLBACK_SUPPORTED = #{context.callback?}"
          output << "  CALLBACK_EVENTS = #{context.callback_events.inspect}.freeze"
          output << "  CALLBACK_EVENT_STATUS_MAP = #{context.callback_event_status_map.inspect}.freeze"
          output << "  CALLBACK_EVENT_PATH = #{output.ruby_or_nil(context.callback_event_path)}"
          output << "  CALLBACK_STATUS_PATH = #{output.ruby_or_nil(context.callback_status_path)}"
          output << "  CALLBACK_ID_PATH = #{output.ruby_or_nil(context.callback_provider_id_path)}"
          output << "  CALLBACK_REFERENCE_PATH = #{output.ruby_or_nil(data.callback_reference_path)}"
          output << "  CALLBACK_AMOUNT_PATH = #{output.ruby_or_nil(data.callback_amount_path)}"
          output << "  CALLBACK_TEMPLATE = #{output.literal(data.callback_template, 1)}.freeze"
        end

        def emit_error_constants
          output << "  ERROR_CODE_PATH = #{output.ruby_or_nil(data.error_shape["code"])}"
          output << "  ERROR_MESSAGE_PATH = #{output.ruby_or_nil(data.error_shape["message"])}"
          output << "  ERROR_STATUS_PATH = #{output.ruby_or_nil(data.error_shape["status"])}"
          output << "  ERROR_CODES = #{output.literal(data.error_codes, 1)}.freeze"
          output << "  ERROR_BODIES = #{output.literal(data.error_bodies, 1)}.freeze"
          output << "  REASONS = {"
          data.reason_phrases.each { |code, phrase| output << "    #{code} => #{output.ruby(phrase)}," }
          output << "  }.freeze"
        end
      end
    end
  end
end
