# frozen_string_literal: true

require_relative "base_emitter"

module PayCompiler
  module Emission
    module RubyService
      class ContractsEmitter < BaseEmitter
        def emit
          emit_request_method_dispatch
          emit_check_conditions
          emit_preconditions
          emit_create_request
          emit_action_request
          emit_fetch_status
          emit_process_callback
        end

        private

        # `request_method` is the logical action, so resolving it is one table
        # lookup and one refusal. An action the specification never described is
        # named in the failure instead of being answered with a create.
        def emit_request_method_dispatch
          writer << "  def request_method_action(request_method)"
          writer << "    name = request_method.nil? ? DEFAULT_REQUEST_METHOD : request_method.to_s"
          writer << "    name = DEFAULT_REQUEST_METHOD if name.empty?"
          writer << "    REQUEST_METHODS[REQUEST_METHOD_ALIASES.fetch(name, name)]"
          writer << "  end"
          writer << ""
          writer << "  def supported_request_methods"
          writer << "    (REQUEST_METHODS.keys + REQUEST_METHOD_ALIASES.keys).sort"
          writer << "  end"
          writer << ""
          writer << "  def unsupported_request_method_failure(request_method)"
          writer << "    emit_failure("
          writer << "      :unprocessable_entity, \"provider.unsupported_request_method\","
          writer << "      request_method: safe_external_value(request_method, supported_request_methods),"
          writer << "      supported: supported_request_methods"
          writer << "    )"
          writer << "  end"
          writer << ""
        end

        def emit_check_conditions
          source = context.create_operation&.source
          writer << "  # The preconditions that belong to the selected action, in compiled"
          writer << "  # order. Cancelling an operation does not re-validate an amount that is"
          writer << "  # not being sent, and creating one does not need a provider id the"
          writer << "  # provider has not issued yet."
          writer.section(symbol: "check_conditions", source: context.provenance_for(:check_conditions, fallback: source)) do
            writer << "  def check_conditions(operation, request_method = \"create\")"
            writer << "    base_result = super(operation, request_method) if defined?(super)"
            writer << "    return base_result if failed_result?(base_result)"
            writer << ""
            writer << "    action = request_method_action(request_method)"
            writer << "    return unsupported_request_method_failure(request_method) if action.nil?"
            writer << ""
            writer << "    action.fetch(\"preconditions\").each do |precondition|"
            writer << "      failure = check_precondition(precondition, operation, action)"
            writer << "      return failure if failure"
            writer << "    end"
            writer << "    emit_success"
            emit_contract_rescues(category: :unprocessable_entity, code: "amount_invalid")
            writer << "  end"
            writer << ""
          end
        end

        # One compiled step per precondition name. Each returns a failed Result
        # or nil; an unknown name is a compiler defect, not a passed check.
        def emit_preconditions
          writer << "  def check_precondition(precondition, operation, action)"
          writer << "    case precondition"
          actions.preconditions.each do |precondition|
            writer << "    when #{ruby(precondition)} then #{precondition_method(precondition)}"
          end
          writer << "    else"
          writer << "      raise ConfigurationError, \"compiled precondition \#{precondition} has no implementation\""
          writer << "    end"
          writer << "  end"
          writer << ""
          emit_selected_recipient_helper if selected_recipient_needed?
          actions.preconditions.each { |precondition| emit_precondition(precondition) }
        end

        def precondition_method(precondition)
          case precondition
          when "payment_method", "recipient_phone", "conditional_requirements"
            "check_#{precondition}(operation, action)"
          else
            "check_#{precondition}(operation)"
          end
        end

        def selected_recipient_needed?
          (actions.preconditions & %w[payment_method recipient_phone]).any?
        end

        def emit_precondition(precondition)
          case precondition
          when "amount" then emit_amount_precondition
          when "currency" then emit_currency_precondition
          when "money_encoding" then emit_money_encoding_precondition
          when "minimum_amount" then emit_minimum_amount_precondition
          when "maximum_amount" then emit_maximum_amount_precondition
          when "amount_multiple" then emit_amount_multiple_precondition
          when "external_id" then emit_external_id_precondition
          when "payment_method" then emit_payment_method_precondition
          when "recipient_phone" then emit_recipient_phone_precondition
          when "conditional_requirements" then emit_conditional_requirements_precondition
          when "provider_operation_id" then emit_provider_operation_id_precondition
          end
        end

        def emit_amount_precondition
          writer << "  def check_amount(operation)"
          writer << "    return nil unless blank?(read_path(operation, \"amount\"))"
          writer << ""
          writer << "    emit_failure(:unprocessable_entity, \"amount_required\")"
          writer << "  end"
          writer << ""
        end

        def emit_currency_precondition
          writer << "  def check_currency(operation)"
          writer << "    return nil unless blank?(read_path(operation, \"currency\"))"
          writer << ""
          writer << "    emit_failure(:unprocessable_entity, \"currency_required\")"
          writer << "  end"
          writer << ""
        end

        def emit_money_encoding_precondition
          writer << "  def check_money_encoding(operation)"
          writer << "    encode_money(read_path(operation, \"amount\"), operation)"
          writer << "    nil"
          writer << "  rescue MoneyCurrencyError => error"
          writer << "    emit_failure(:unprocessable_entity, \"currency_not_supported\", detail: error.message)"
          writer << "  rescue MoneyPrecisionError => error"
          writer << "    emit_failure(:unprocessable_entity, \"amount_precision_invalid\", detail: error.message)"
          writer << "  rescue MoneyInputError => error"
          writer << "    emit_failure(:unprocessable_entity, \"amount_invalid\", detail: error.message)"
          writer << "  end"
          writer << ""
        end

        def emit_minimum_amount_precondition
          writer << "  def check_minimum_amount(operation)"
          writer << "    return nil unless MINIMUM_AMOUNT"
          writer << "    amount = MoneyAmount.new(read_path(operation, \"amount\")).decimal"
          writer << "    below = MINIMUM_AMOUNT_EXCLUSIVE ? amount <= MINIMUM_AMOUNT : amount < MINIMUM_AMOUNT"
          writer << "    return nil unless below"
          writer << ""
          writer << "    emit_failure(:unprocessable_entity, \"amount_too_low\", minimum: MINIMUM_AMOUNT.to_s(\"F\"))"
          writer << "  end"
          writer << ""
        end

        def emit_maximum_amount_precondition
          writer << "  def check_maximum_amount(operation)"
          writer << "    return nil unless MAXIMUM_AMOUNT"
          writer << "    amount = MoneyAmount.new(read_path(operation, \"amount\")).decimal"
          writer << "    exceeded = MAXIMUM_AMOUNT_EXCLUSIVE ? amount >= MAXIMUM_AMOUNT : amount > MAXIMUM_AMOUNT"
          writer << "    return nil unless exceeded"
          writer << ""
          writer << "    emit_failure(:unprocessable_entity, \"amount_too_high\", maximum: MAXIMUM_AMOUNT.to_s(\"F\"))"
          writer << "  end"
          writer << ""
        end

        # `%` on two BigDecimals is exact, so a declared step is enforced in the
        # provider's own decimal arithmetic rather than in binary floating
        # point, where 1500.3 is not a multiple of 0.1.
        def emit_amount_multiple_precondition
          writer << "  def check_amount_multiple(operation)"
          writer << "    return nil unless AMOUNT_MULTIPLE_OF"
          writer << "    amount = MoneyAmount.new(read_path(operation, \"amount\")).decimal"
          writer << "    return nil if (amount % AMOUNT_MULTIPLE_OF).zero?"
          writer << ""
          writer << "    emit_failure(:unprocessable_entity, \"amount_not_multiple\", multiple_of: AMOUNT_MULTIPLE_OF.to_s(\"F\"))"
          writer << "  end"
          writer << ""
        end

        def emit_external_id_precondition
          writer << "  def check_external_id(operation)"
          writer << "    external_id = read_path(operation, \"id\")"
          writer << "    return emit_failure(:unprocessable_entity, \"external_id_invalid\") if blank?(external_id)"
          writer << "    unless external_id.is_a?(String) || external_id.is_a?(Integer)"
          writer << "      return emit_failure(:unprocessable_entity, \"external_id_invalid\")"
          writer << "    end"
          writer << "    if EXTERNAL_ID_MAX_LENGTH && external_id.to_s.length > EXTERNAL_ID_MAX_LENGTH"
          writer << "      return emit_failure(:unprocessable_entity, \"external_id_invalid\")"
          writer << "    end"
          writer << ""
          writer << "    nil"
          writer << "  end"
          writer << ""
        end

        # The action named a payment method, so the operation has to carry that
        # method. Silently sending the requisite the platform happened to fill
        # in would answer a different request than the one that was made.
        def emit_payment_method_precondition
          writer << "  def check_payment_method(operation, action)"
          writer << "    expected = action[\"payment_method\"]"
          writer << "    return nil if expected.nil?"
          writer << ""
          writer << "    recipient = selected_recipient(operation, expected)"
          writer << "    return nil if recipient.is_a?(Hash) && recipient[\"type\"].to_s == expected"
          writer << ""
          writer << "    emit_failure("
          writer << "      :unprocessable_entity, \"recipient_payment_method_mismatch\","
          writer << "      request_method: expected,"
          writer << "      recipient_type: safe_external_value(recipient.is_a?(Hash) ? recipient[\"type\"] : nil, ALLOWED_RECIPIENT_TYPES)"
          writer << "    )"
          writer << "  end"
          writer << ""
        end

        def emit_selected_recipient_helper
          writer << "  def selected_recipient(operation, payment_method = nil)"
          writer << "    return nil unless RECIPIENT_SOURCE_PATH"
          writer << ""
          writer << "    normalize_recipient(read_path(operation, RECIPIENT_SOURCE_PATH), payment_method)"
          writer << "  end"
          writer << ""
        end

        # The phone that must match the compiled pattern is the one on the
        # recipient this action will send. Scanning every nested requisite
        # accepts a valid unused method and rejects a valid selected one.
        def emit_recipient_phone_precondition
          writer << "  def check_recipient_phone(operation, action)"
          writer << "    return nil unless PHONE_PATTERN"
          writer << ""
          writer << "    phone = phone_for_selected_recipient(operation, action[\"payment_method\"])"
          writer << "    return nil if !phone.nil? && PHONE_PATTERN.match?(phone.to_s)"
          writer << ""
          writer << "    emit_failure(:unprocessable_entity, \"recipient_phone_invalid\")"
          writer << "  end"
          writer << ""
          writer << "  def phone_for_selected_recipient(operation, payment_method)"
          writer << "    recipient = selected_recipient(operation, payment_method)"
          writer << "    if recipient.is_a?(Hash)"
          writer << "      phone = recipient[\"phone\"]"
          writer << "      return phone unless phone.nil?"
          writer << "    end"
          writer << ""
          writer << "    payload = build_request_payload(operation, payment_method)"
          writer << "    read_path(payload, \"recipient.phone\")"
          writer << "  end"
          writer << ""
        end

        # Conditional requirements are validated against the request the
        # provider will actually receive, because that is where the rule was
        # written. Only rules settled on the required_if axis are compiled in.
        def emit_conditional_requirements_precondition
          writer << "  def check_conditional_requirements(operation, action)"
          writer << "    return nil if CONDITIONAL_REQUIREMENTS.empty?"
          writer << ""
          writer << "    payload = build_request_payload(operation, action[\"payment_method\"])"
          writer << "    CONDITIONAL_REQUIREMENTS.each do |requirement|"
          writer << "      object = requirement.fetch(\"path\").empty? ? payload : read_path(payload, requirement.fetch(\"path\"))"
          writer << "      next unless object.is_a?(Hash)"
          writer << ""
          writer << "      variant = read_path(object, requirement.fetch(\"tag\")).to_s"
          writer << "      required = requirement.fetch(\"rule\") == \"always\" || requirement.fetch(\"variants\").include?(variant)"
          writer << "      next unless required"
          writer << "      next unless blank?(read_path(object, requirement.fetch(\"field\")))"
          writer << ""
          writer << "      return emit_failure("
          writer << "        :unprocessable_entity, \"\#{requirement.fetch('field')}_required\","
          writer << "        required_when: \"\#{requirement.fetch('tag')}=\#{variant}\","
          writer << "        decision: requirement.fetch(\"subject\")"
          writer << "      )"
          writer << "    end"
          writer << "    nil"
          writer << "  rescue MoneyInputError => error"
          writer << "    emit_failure(:unprocessable_entity, \"amount_invalid\", detail: error.message)"
          writer << "  end"
          writer << ""
        end

        def emit_provider_operation_id_precondition
          writer << "  def check_provider_operation_id(operation)"
          writer << "    provider_id = read_path(operation, \"provider_operation_id\")"
          writer << "    return emit_failure(:unprocessable_entity, \"provider_operation_id_missing\") if blank?(provider_id)"
          writer << "    return nil if valid_provider_identifier?(provider_id)"
          writer << ""
          writer << "    emit_failure(:unprocessable_entity, \"provider_operation_id_invalid\")"
          writer << "  end"
          writer << ""
        end

        def emit_create_request
          source = context.create_operation&.source
          writer << "  # request_method selects the provider operation from REQUEST_METHODS."
          writer << "  # Omitting it performs the compiled default action."
          writer.section(symbol: "create_request", source: context.provenance_for(:create_request, fallback: source)) do
            writer << "  def create_request(operation, request_method = \"create\")"
            writer << "    action = request_method_action(request_method)"
            writer << "    return unsupported_request_method_failure(request_method) if action.nil?"
            writer << "    if action.fetch(\"kind\") == \"create\" && CREATE_PATH.nil?"
            writer << "      return emit_failure(:not_implemented, \"provider.create_not_supported\")"
            writer << "    end"
            writer << ""
            writer << "    conditions = check_conditions(operation, request_method)"
            writer << "    return conditions if failed_result?(conditions)"
            if addressed_actions.empty?
              writer << "    # Every compiled action creates: the specification declares no"
              writer << "    # endpoint that addresses an operation the provider already has."
            else
              writer << "    return perform_action_request(operation, action) unless action.fetch(\"kind\") == \"create\""
            end
            writer << ""
            writer << "    payload = apply_request_payload_contract(build_request_payload(operation, action[\"payment_method\"]))"
            writer << "    path = interpolate_path(CREATE_PATH, path_bindings(operation, CREATE_PATH_BINDINGS))"
            idempotency_header = context.idempotency_header
            if idempotency_header
              writer << "    headers = { #{ruby(idempotency_header)} => deterministic_idempotency_key(read_path(operation, \"id\"), CREATE_OPERATION_ID) }"
            else
              writer << "    headers = {}"
            end
            if context.oauth_for(:create) && idempotency_header
              writer << "    response = with_reauthentication(:create) do"
              writer << "      perform_request(CREATE_METHOD, path, payload: payload, headers: headers, auth_role: :create, media_type: CREATE_MEDIA_TYPE)"
              writer << "    end"
            else
              writer << "    response = perform_request(CREATE_METHOD, path, payload: payload, headers: headers, auth_role: :create, media_type: CREATE_MEDIA_TYPE)"
            end
            if context.follow_up_steps.empty?
              writer << "    handle_provider_response("
              writer << "      response, success_codes: CREATE_SUCCESS_CODES, status_path: CREATE_STATUS_PATH,"
              writer << "      status_default: CREATE_STATUS_DEFAULT,"
              writer << "      provider_id_path: CREATE_PROVIDER_ID_PATH, platform_id_path: CREATE_PLATFORM_ID_PATH,"
              writer << "      provider_id_type: CREATE_PROVIDER_ID_TYPE, platform_id_type: CREATE_PLATFORM_ID_TYPE,"
              writer << "      amount_path: CREATE_AMOUNT_PATH, currency_path: CREATE_CURRENCY_PATH, operation: operation,"
              writer << "      require_provider_id: true, require_platform_id: CREATE_REQUIRE_PLATFORM_ID,"
              writer << "      require_amount: CREATE_REQUIRE_AMOUNT, require_currency: CREATE_REQUIRE_CURRENCY,"
              writer << "      expected_provider_id: read_path(operation, \"provider_operation_id\"),"
              writer << "      expected_platform_id: read_path(operation, \"id\"), retry_policy: CREATE_RETRY_POLICY,"
              writer << "      unknown_outcome: CREATE_UNKNOWN_OUTCOME, response_actions: CREATE_RESPONSE_ACTIONS,"
              writer << "      operation_id: CREATE_OPERATION_ID, ambiguous_success: true"
              writer << "    )"
            else
              writer << "    execute_follow_up_flow(response, operation)"
            end
            emit_contract_rescues(
              category: :unprocessable_entity,
              code: "provider.request_invalid",
              transport_code: "provider.unknown_outcome"
            )
            writer << "  end"
            writer << ""
          end
        end

        # Every logical action that is not a create addresses an operation the
        # provider already issued an id for, so one compiled procedure performs
        # all of them: the table supplies the endpoint, the path bindings and
        # the response contract.
        def addressed_actions
          @addressed_actions ||= actions.actions.values.reject { |action| action.fetch("kind") == "create" }
        end

        def emit_action_request
          addressed = addressed_actions
          return if addressed.empty?

          source = context.operation_for(:cancel)&.source || context.status_operation&.source
          writer.section(symbol: "perform_action_request", source: context.provenance_for(:create_request, fallback: source)) do
            writer << "  def perform_action_request(operation, action)"
            writer << "    provider_id = read_path(operation, \"provider_operation_id\")"
            writer << "    bindings = path_bindings(operation, action.fetch(\"path_bindings\"), provider_id: provider_id)"
            writer << "    path = interpolate_path(action.fetch(\"path\"), bindings)"
            writer << "    auth_role = action.fetch(\"auth_role\")"
            writer << "    payload = build_status_request_payload(operation, provider_id) if action.fetch(\"body\")"
            if addressed.any? { |action| context.oauth_for(action.fetch("auth_role")) }
              writer << "    response = with_reauthentication(auth_role) do"
              writer << "      perform_request(action.fetch(\"http_method\"), path, payload: payload, auth_role: auth_role, media_type: action[\"media_type\"])"
              writer << "    end"
            else
              writer << "    response = perform_request(action.fetch(\"http_method\"), path, payload: payload, auth_role: auth_role, media_type: action[\"media_type\"])"
            end
            writer << "    handle_provider_response("
            writer << "      response, success_codes: action.fetch(\"success_codes\"),"
            writer << "      status_path: action[\"status_path\"], status_default: action[\"status_default\"],"
            writer << "      provider_id_path: action[\"provider_id_path\"], provider_id_type: action[\"provider_id_type\"],"
            writer << "      platform_id_path: action[\"platform_id_path\"], platform_id_type: action[\"platform_id_type\"],"
            writer << "      amount_path: action[\"amount_path\"], currency_path: action[\"currency_path\"],"
            writer << "      require_platform_id: action[\"require_platform_id\"], require_amount: action[\"require_amount\"],"
            writer << "      require_currency: action[\"require_currency\"],"
            writer << "      provider_id_fallback: provider_id, expected_provider_id: provider_id,"
            writer << "      expected_platform_id: read_path(operation, \"id\"), operation: operation,"
            writer << "      response_actions: action.fetch(\"response_actions\"), operation_id: action.fetch(\"operation_id\")"
            writer << "    )"
            writer << "  rescue TransportError, *TRANSPORT_EXCEPTIONS => error"
            writer << "    # A cancellation that timed out may still have been applied, so it is"
            writer << "    # reported as an outcome to reconcile rather than as a plain transport"
            writer << "    # failure. Reading a status never changes one."
            writer << "    if action.fetch(\"kind\") == \"cancel\""
            writer << "      return emit_unknown_outcome("
            writer << "        operation_id: action.fetch(\"operation_id\"),"
            writer << "        provider_id: read_path(operation, \"provider_operation_id\"),"
            writer << "        platform_id: read_path(operation, \"id\"),"
            writer << "        retry_policy: \"never\","
            writer << "        outcome: { \"action\" => \"reconcile\", \"status_operation_id\" => STATUS_OPERATION_ID },"
            writer << "        detail: error.class.name"
            writer << "      )"
            writer << "    end"
            writer << "    emit_failure(:service_unavailable, \"provider.transport_error\", detail: error.class.name)"
            writer << "  end"
            writer << ""
          end
        end

        def emit_fetch_status
          source = context.status_operation&.source
          writer.section(symbol: "fetch_status", source: context.provenance_for(:fetch_status, fallback: source)) do
            writer << "  def fetch_status(operation)"
            writer << "    return emit_failure(:not_implemented, \"provider.status_not_supported\") unless STATUS_PATH"
            writer << ""
            emit_poll_snapshot_check
            writer << "    provider_id = read_path(operation, \"provider_operation_id\")"
            writer << "    return emit_failure(:unprocessable_entity, \"provider_operation_id_missing\") if blank?(provider_id)"
            writer << "    unless valid_provider_identifier?(provider_id)"
            writer << "      return emit_failure(:unprocessable_entity, \"provider_operation_id_invalid\")"
            writer << "    end"
            writer << ""
            writer << "    path = interpolate_path(STATUS_PATH, path_bindings(operation, STATUS_PATH_BINDINGS, provider_id: provider_id))"
            writer << "    payload = build_status_request_payload(operation, provider_id) unless STATUS_REQUEST_FIELDS.empty?"
            if context.oauth_for(:status)
              writer << "    response = with_reauthentication(:status) do"
              writer << "      perform_request(STATUS_METHOD, path, payload: payload, auth_role: :status, media_type: STATUS_MEDIA_TYPE)"
              writer << "    end"
            else
              writer << "    response = perform_request(STATUS_METHOD, path, payload: payload, auth_role: :status, media_type: STATUS_MEDIA_TYPE)"
            end
            emit_poll_snapshot_check
            writer << "    handle_provider_response("
            writer << "      response, success_codes: STATUS_SUCCESS_CODES, status_path: STATUS_RESPONSE_STATUS_PATH,"
            writer << "      provider_id_path: STATUS_RESPONSE_PROVIDER_ID_PATH, provider_id_type: STATUS_RESPONSE_PROVIDER_ID_TYPE,"
            writer << "      platform_id_path: STATUS_RESPONSE_PLATFORM_ID_PATH, amount_path: STATUS_RESPONSE_AMOUNT_PATH,"
            writer << "      platform_id_type: STATUS_RESPONSE_PLATFORM_ID_TYPE,"
            writer << "      require_platform_id: STATUS_REQUIRE_PLATFORM_ID, require_amount: STATUS_REQUIRE_AMOUNT,"
            writer << "      require_currency: STATUS_REQUIRE_CURRENCY,"
            writer << "      currency_path: STATUS_RESPONSE_CURRENCY_PATH, provider_id_fallback: provider_id,"
            writer << "      expected_provider_id: provider_id, expected_platform_id: read_path(operation, \"id\"),"
            writer << "      operation: operation,"
            writer << "      response_actions: STATUS_RESPONSE_ACTIONS, operation_id: STATUS_OPERATION_ID"
            writer << "    )"
            emit_contract_rescues(
              category: :bad_gateway, code: "provider.response_invalid",
              request_failure: { category: :unprocessable_entity, code: "provider.request_invalid" }
            )
            writer << "  end"
            writer << ""
          end
          emit_poll_snapshot_failure
        end

        # The guard exists only when the target profile binds the operation
        # field it has to read; without that binding the service never claims
        # to have checked one.
        def emit_poll_snapshot_check
          return unless context.poll_status_path

          writer << "    finality = poll_snapshot_failure(operation)"
          writer << "    return finality if finality"
        end

        def emit_poll_snapshot_failure
          path = context.poll_status_path
          return unless path

          writer << "  def poll_snapshot_failure(operation)"
          writer << "    status = read_path(operation, #{ruby(path)}).to_s"
          writer << "    return nil unless #{deep_frozen_literal(context.poll_final_statuses)}.include?(status)"
          writer << ""
          writer << "    emit_failure(:conflict, \"provider.operation_already_final\", current_status: status, persistence_guard_required: true)"
          writer << "  end"
          writer << ""
        end

        def emit_process_callback
          source = context.callback_operation&.source
          writer.section(symbol: "process_callback", source: context.provenance_for(:process_callback, fallback: source)) do
            writer << "  def process_callback(payload)"
            writer << "    return emit_failure(:not_implemented, \"provider.callback_not_supported\") unless CALLBACK_SUPPORTED"
            writer << ""
            writer << "    exact_body, supplied_body, callback_headers = normalize_callback(payload)"
            if context.callback_inbound_auth.any?
              writer << "    unauthorized = callback_credential_failure(callback_headers)"
              writer << "    return emit_failure(:unauthorized, unauthorized) if unauthorized"
            end
            # The signature covers raw bytes. When they are delivered, or a
            # signature arrives with a parsed body it can be re-serialized for,
            # the check runs before any field is read. A bare parsed body is
            # what the target platform delivers; whether it is processed or
            # refused is the recorded `unverified_callback` decision, defaulted
            # from the profile's callback_envelope.delivery fact.
            accept = context.callback_unverified_policy == "accept"
            indent = accept ? "  " : ""
            writer << "    body_source = exact_body.nil? ? \"parsed_json\" : \"raw_body\""
            writer << "    if CALLBACK_SIGNATURE_HEADER"
            writer << "      supplied_signature = header_value(callback_headers, CALLBACK_SIGNATURE_HEADER)"
            writer << "      if exact_body.nil? && !blank?(supplied_signature)"
            writer << "        exact_body = canonical_callback_bytes(supplied_body)"
            writer << "        body_source = \"reserialized_json\""
            writer << "      end"
            if accept
              writer << "      unless exact_body.nil?"
            else
              writer << "      return emit_failure(:unauthorized, \"provider.callback_raw_body_missing\") if exact_body.nil?"
            end
            writer << "      #{indent}return emit_failure(:unauthorized, \"provider.callback_signature_missing\") if blank?(supplied_signature)"
            writer << "      #{indent}return emit_failure(:unauthorized, \"provider.callback_signature_invalid\") unless exact_body.is_a?(String)"
            writer << "      #{indent}if exact_body.bytesize > MAX_CALLBACK_BODY_BYTES || supplied_signature.to_s.bytesize > MAX_CALLBACK_SIGNATURE_BYTES"
            writer << "      #{indent}  return emit_failure(:unauthorized, \"provider.callback_signature_invalid\")"
            writer << "      #{indent}end"
            writer << "      #{indent}return emit_failure(:unauthorized, \"provider.callback_signature_invalid\") unless valid_callback_signature?(exact_body, supplied_signature)"
            writer << "      end" if accept
            writer << "    end"
            writer << "    if exact_body && (!exact_body.is_a?(String) || exact_body.bytesize > MAX_CALLBACK_BODY_BYTES)"
            writer << "      return emit_failure(:unprocessable_entity, \"provider.callback_body_invalid\")"
            writer << "    end"
            writer << "    body = parse_callback_body(exact_body || supplied_body)"
            writer << ""
            writer << "    event = read_path(body, CALLBACK_EVENT_PATH)"
            writer << "    unless CALLBACK_EVENTS.empty? || CALLBACK_EVENTS.include?(event.to_s)"
            writer << "      return emit_failure(:unprocessable_entity, \"provider.unknown_callback_event\", event: safe_external_value(event, CALLBACK_EVENTS))"
            writer << "    end"
            writer << ""
            writer << "    event_status = CALLBACK_EVENT_STATUS_MAP[event.to_s] unless blank?(event)"
            writer << "    if !blank?(event) && event_status.nil?"
            writer << "      return emit_failure(:unprocessable_entity, \"provider.callback_event_unmapped\", event: safe_external_value(event, CALLBACK_EVENTS))"
            writer << "    end"
            writer << ""
            writer << "    provider_status = CALLBACK_STATUS_PATH ? read_path(body, CALLBACK_STATUS_PATH) : event_status"
            writer << "    if event_status && provider_status.to_s != event_status"
            writer << "      return emit_failure(:unprocessable_entity, \"provider.callback_event_status_mismatch\", event: safe_external_value(event, CALLBACK_EVENTS), provider_status: safe_external_value(provider_status, STATUS_MAP.keys))"
            writer << "    end"
            writer << "    return unknown_status_failure(provider_status) unless known_status?(provider_status)"
            writer << ""
            writer << "    provider_id = read_path(body, CALLBACK_PROVIDER_ID_PATH)"
            writer << "    return emit_failure(:unprocessable_entity, \"provider.callback_correlation_missing\") if blank?(provider_id)"
            writer << "    unless valid_provider_identifier?(provider_id)"
            writer << "      return emit_failure(:unprocessable_entity, \"provider.callback_correlation_invalid\")"
            writer << "    end"
            writer << ""
            writer << "    event_id = read_path(body, CALLBACK_DELIVERY_ID_PATH)"
            writer << "    delivery_id = event_id"
            writer << "    delivery_id = Digest::SHA256.hexdigest(exact_body || JSON.generate(body)) if blank?(delivery_id)"
            writer << "    unless valid_provider_identifier?(delivery_id)"
            writer << "      return emit_failure(:unprocessable_entity, \"provider.callback_delivery_id_invalid\")"
            writer << "    end"
            writer << "    platform_id = read_path(body, CALLBACK_PLATFORM_ID_PATH)"
            writer << "    unless blank?(platform_id) || valid_provider_identifier?(platform_id)"
            writer << "      return emit_failure(:unprocessable_entity, \"provider.callback_platform_correlation_invalid\")"
            writer << "    end"
            writer << "    provider_amount = normalize_callback_amount(read_path(body, CALLBACK_AMOUNT_PATH)) if CALLBACK_AMOUNT_PATH"
            writer << "    provider_currency = normalize_callback_currency(read_path(body, CALLBACK_CURRENCY_PATH)) if CALLBACK_CURRENCY_PATH"
            writer << "    event_timestamp = normalize_callback_metadata(read_path(body, CALLBACK_EVENT_TIMESTAMP_PATH)) if CALLBACK_EVENT_TIMESTAMP_PATH"
            writer << "    callback_audit = build_callback_audit("
            writer << "      raw_body: exact_body, body: body, headers: callback_headers,"
            writer << "      delivery_id: delivery_id, event_id: event_id, event: event, event_timestamp: event_timestamp,"
            writer << "      body_source: body_source"
            writer << "    )"
            writer << "    mapped_status = map_status(provider_status)"
            writer << "    reason = callback_rejection_reason(body, provider_status) if mapped_status == \"rejected\""
            writer << "    apply_callback_transition("
            writer << "      provider_id: provider_id, platform_id: platform_id, status: mapped_status,"
            writer << "      delivery_id: delivery_id, reason: reason, provider_amount: provider_amount,"
            writer << "      provider_currency: provider_currency, callback_audit: callback_audit"
            writer << "    )"
            emit_contract_rescues(category: :unprocessable_entity, code: "provider.callback_invalid")
            writer << "  end"
            writer << ""
          end
        end

        # The four contract methods must fail the same way. A raised exception is
        # not a Result, so a class one procedure turns into a typed failure and
        # another lets escape is a hole in the contract: the platform gets a
        # crash where its sibling call got "the operation did not go through".
        # Only the name of the failure differs, because only the name is
        # procedure specific.


        # The platform's failure code is an HTTP/domain symbol, and the i18n
        # string beside it carries which failure it was. A deployment the
        # operator configured wrong is nobody's request error: the platform side
        # is broken, which is `internal_server_error`.
        # +request_category+ and +request_code+ separate a refused outgoing body
        # from the rest, for a procedure whose other contract failures are read
        # off the response. fetch_status is the one: a status body the provider
        # would reject is our request being invalid, not its answer.
        def emit_contract_rescues(category:, code:, transport_code: "provider.transport_error",
          request_failure: nil)
          writer << "  rescue ConfigurationError => error"
          writer << "    emit_failure(:internal_server_error, \"provider.configuration_invalid\", detail: error.message)"
          writer << "  rescue ProviderResponseError => error"
          writer << "    emit_failure(:bad_gateway, \"provider.response_invalid\", detail: error.message)"
          writer << "  rescue CallbackInputError => error"
          writer << "    emit_failure(:unprocessable_entity, \"provider.callback_invalid\", detail: error.message)"
          if request_failure
            writer << "  rescue RequestError => error"
            writer << "    emit_failure(:#{request_failure.fetch(:category)}, #{ruby(request_failure.fetch(:code))}, detail: error.message)"
            writer << "  rescue MoneyInputError => error"
          else
            writer << "  rescue RequestError, MoneyInputError => error"
          end
          writer << "    emit_failure(:#{category}, #{ruby(code)}, detail: error.message)"
          writer << "  rescue TransportError, *TRANSPORT_EXCEPTIONS => error"
          if transport_code == "provider.unknown_outcome"
            writer << "    emit_unknown_outcome("
            writer << "      operation_id: CREATE_OPERATION_ID,"
            writer << "      provider_id: read_path(operation, \"provider_operation_id\"),"
            writer << "      platform_id: read_path(operation, \"id\"),"
            writer << "      retry_policy: CREATE_RETRY_POLICY, outcome: CREATE_UNKNOWN_OUTCOME, detail: error.class.name"
            writer << "    )"
          else
            writer << "    emit_failure(:service_unavailable, #{ruby(transport_code)}, detail: error.class.name)"
          end
        end
      end
    end
  end
end
