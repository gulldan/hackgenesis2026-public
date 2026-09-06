# frozen_string_literal: true

require "json"
require_relative "../analysis/error_inference"
require_relative "support"
require_relative "ruby_service/action_table"
require_relative "../conformance/verification_status"

module PayCompiler
  module Emission
    class DocumentationRenderer
      # The axes an operator can override, in the order they matter for money.
      # Every axis is a general mechanism; none of them names a provider.
      OVERRIDE_AXES = [
        ["amount_unit", "money.unit.<field>", "Whether a provider amount is written in major or minor units."],
        ["required_if", "field.required_if.<Schema>.<field>", "When a field is required because a sibling discriminator has a particular value."],
        ["field_source", "field.source.<field>", "Where a provider field the platform operation carries no counterpart for comes from: an account-level constant, or nothing at all."],
        ["signature_encoding", "webhook.signature_encoding.<operation>", "How a callback signature digest is encoded: hex_lower, hex_upper, base64 or base64url."],
        ["signature_algorithm", "webhook.signature_algorithm.<operation>", "Which algorithm verifies a callback signature."],
        ["signature_material", "webhook.signature_material.<operation>", "Which exact bytes the callback signature authenticates."],
        ["unverified_callback", "webhook.unverified_callback.<operation>", "What happens when the platform delivers a callback with no raw body to verify the signature against."],
        ["status_mapping", "status.<provider status>", "Which platform state a provider status means."],
        ["direction", "direction.<operation>", "Whether the platform calls the provider on an endpoint, or the provider calls the platform."]
      ].freeze

      ROLE_DESCRIPTIONS = {
        "create" => "Create an operation",
        "status" => "Fetch operation status",
        "callback" => "Receive provider callback",
        "cancel" => "Cancel an operation",
        "balance" => "Fetch provider balance",
        "unknown" => "Provider operation"
      }.freeze

      def initialize(context)
        @context = context
        @actions = RubyService::ActionTable.new(context)
      end

      def render
        lines = []
        lines << "# #{context.provider_name} Integration Guide"
        lines << ""
        lines << "This integration was generated deterministically by PayCompiler. The Ruby service is `#{context.service_filename}`."
        lines << ""
        emit_verification_status(lines)
        emit_configuration(lines)
        emit_operations(lines)
        emit_request_methods(lines)
        emit_gateway_config(lines)
        emit_statuses(lines)
        emit_errors(lines)
        emit_money(lines)
        emit_callback(lines)
        emit_unmapped_fields(lines)
        emit_assumptions(lines)
        emit_overrides(lines)
        emit_fail_safe_notes(lines)
        lines.join("\n") << "\n"
      end

      private

      attr_reader :context, :actions

      def emit_verification_status(lines)
        status = Conformance::VerificationStatus
        lines << "## Verification status"
        lines << ""
        lines << "| Evidence | Status | Scope |"
        lines << "| --- | --- | --- |"
        lines << "| `#{status::SELF_CONSISTENCY_KIND}` | `#{status::SELF_CONSISTENCY_STATUS}` | `conformance/run.rb` is available but is not run during generation |"
        lines << "| Independent provider certification | `#{status::INDEPENDENT_PROVIDER_CERTIFICATION}` | Requires provider-sourced sandbox captures, contract fixtures, or an official SDK oracle |"
        lines << ""
        lines << "#{status::DISCLAIMER} The generated loop is a self-consistency regression check, not proof of conformance with the live provider."
        lines << ""
      end

      def emit_configuration(lines)
        lines << "## Configuration"
        lines << ""
        lines << "All runtime credentials are read from environment variables; generated files never contain secret values."
        lines << ""
        lines << "| Variable | Required | Purpose |"
        lines << "| --- | --- | --- |"
        lines << if context.default_server_url
                   "| `#{context.env_prefix}_BASE_URL` | no | Overrides the compiled base URL " \
                     "`#{md(context.default_server_url)}`, taken from the specification's `servers` |"
                 else
                   "| `#{context.env_prefix}_BASE_URL` | yes | Provider API base URL; " \
                     "the specification declares no usable server, so nothing is compiled as a default |"
                 end
        lines << "| `#{context.env_prefix}_ALLOW_INSECURE_LOOPBACK` | no | Test-only: set to `1` to permit plaintext HTTP to localhost; non-loopback HTTP is always rejected |"
        context.configuration_bindings.each do |binding|
          lines << "| `#{binding.fetch(:variable)}` | yes | Sent unchanged as #{binding.fetch(:target)} " \
            "(decision `#{binding.fetch(:subject)}`) |"
        end
        credential_variables(lines)
        if context.signature_header && context.signature_algorithm == "jws-rs256"
          lines << "| `#{context.env_prefix}_CALLBACK_PUBLIC_KEY` | conditionally | PEM RSA public key; avoids a JWKS fetch |"
          lines << "| `#{context.env_prefix}_CALLBACK_JWKS` | conditionally | JWKS JSON; used when no PEM key is set |"
        elsif context.signature_header
          lines << "| `#{context.env_prefix}_CALLBACK_SECRET` | yes | HMAC-SHA256 callback verification secret |"
        end
        inbound_auth_variables(lines)
        lines << "| `#{context.env_prefix}_OPEN_TIMEOUT` | no | Connection timeout in seconds (default: 5) |"
        lines << "| `#{context.env_prefix}_READ_TIMEOUT` | no | Response timeout in seconds (default: 15) |"
        lines << "| `#{context.env_prefix}_WRITE_TIMEOUT` | no | Request-body write timeout in seconds (default: 15) |"
        lines << "| `#{context.env_prefix}_REQUEST_DEADLINE` | no | End-to-end request deadline in seconds (default: 35) |"
        lines << ""
        emit_declared_servers(lines)
        emit_authorization(lines)
      end

      # Registering this provider needs no platform configuration file: the
      # address comes from the document. OpenAPI marks no server as the
      # production one, so every server the document declares is listed and the
      # variable picks another of them; an origin outside this list is refused.
      def emit_declared_servers(lines)
        servers = context.provider_server_urls
        return if servers.empty?

        lines << "Servers declared by the specification, in the order the compiled allowlist holds them " \
          "(the first is the compiled default): #{servers.map { |url| "`#{md(url)}`" }.join(', ')}. " \
          "`#{context.env_prefix}_BASE_URL` may name any of them; an origin outside the list is refused."
        lines << ""
      end

      # One row per credential the selected security requirement asks for. A
      # requirement is a conjunction, so several rows can all be required at
      # once; alternatives the compiler did not take are listed below instead.
      INBOUND_AUTH_PURPOSES = {
        "username" => "HTTP Basic user id the provider sends on every callback",
        "password" => "HTTP Basic password the provider sends on every callback",
        "token" => "Bearer token the provider sends on every callback",
        "key" => "Shared API key the provider sends on every callback"
      }.freeze

      def inbound_auth_variables(lines)
        context.callback_inbound_auth.each do |credential|
          credential.fetch("env").each do |role, variable|
            lines << "| `#{variable}` | yes | #{INBOUND_AUTH_PURPOSES.fetch(role)} in `#{credential.fetch('header')}`; compared in constant time before the body is read |"
          end
        end
      end

      def credential_variables(lines)
        rows = operation_authorizations.flat_map do |_operation_id, authorization|
          authorization.fetch("credentials").flat_map do |credential|
            credential_variable_rows(credential, authorization)
          end
        end
        lines.concat(rows.uniq)
        emit_mutual_tls_variables(lines)
        emit_request_signature_variables(lines)
      end

      def credential_variable_rows(credential, authorization)
        case credential.fetch("kind")
        when "basic"
          [
            "| `#{credential['username_env']}` | conditionally | HTTP Basic user id; required with the password unless an opaque credential is used |",
            "| `#{credential['password_env']}` | conditionally | HTTP Basic password; required with the user id |",
            "| `#{credential['env']}` | conditionally | Explicit pre-encoded Basic credential; used only when both pair variables are unset |"
          ]
        when "oauth2_client_credentials"
          oauth = authorization.fetch("oauth")
          [
            "| `#{oauth['client_id_env']}` | conditionally | OAuth2 client id; required with the client secret unless a pre-issued token is used |",
            "| `#{oauth['client_secret_env']}` | conditionally | OAuth2 client secret; required with the client id |",
            "| `#{credential['env']}` | conditionally | Pre-issued access token; used only when both client variables are unset |",
            "| `#{oauth['token_url_env']}` | no | Overrides this operation's token endpoint |"
          ]
        when "api_key_query"
          ["| `#{credential['env']}` | yes | Value for the `#{md(credential['query'])}` query parameter |"]
        when "api_key_cookie"
          ["| `#{credential['env']}` | yes | Value for the `#{md(credential['cookie'])}` cookie |"]
        else
          ["| `#{credential['env']}` | yes | Value for the `#{md(credential['header'])}` authentication header |"]
        end
      end

      def emit_mutual_tls_variables(lines)
        operation_authorizations.filter_map { |_id, plan| plan["mutual_tls"] }.uniq.each do |mutual_tls|
          lines << "| `#{mutual_tls['certificate_env']}` | yes | Path to the client certificate (PEM) presented during the TLS handshake |"
          lines << "| `#{mutual_tls['key_env']}` | yes | Path to the client private key (PEM); key material is never generated |"
          lines << "| `#{mutual_tls['key_password_env']}` | no | Passphrase for an encrypted client private key |"
          lines << "| `#{mutual_tls['ca_bundle_env']}` | no | CA bundle used to validate the provider certificate |"
        end
      end

      def emit_request_signature_variables(lines)
        signing = context.request_signing
        return unless signing

        lines << "| `#{signing['secret_env']}` | yes | Secret for the `#{md(signing['header'])}` request signature (#{md(signing['algorithm'])}, #{md(signing['encoding'])}) |"
        lines << "| `#{signing['fallback_secret_env']}` | — | Used for the request signature when the variable above is unset |"
      end

      def emit_authorization(lines)
        lines << "### Authorization"
        lines << ""
        if operation_authorizations.empty?
          lines << "The specification declares no security requirement for the compiled operations."
          lines << ""
          return
        end

        operation_authorizations.each do |operation_id, authorization|
          role = authorization.fetch("role", "outbound")
          lines << "#### `#{md(operation_id)}` (#{md(role)})"
          lines << ""
          if authorization.fetch("anonymous")
            lines << "This operation selected the explicit anonymous `{}` security alternative and sends no credential."
          else
            authorization.fetch("credentials").each do |credential|
              lines << "- #{credential_sentence(credential, authorization)}"
            end
            if authorization["mutual_tls"]
              lines << "- Mutual TLS: the configured certificate and key are used only for this operation's HTTPS connection."
            end
          end
          emit_auth_alternatives(lines, authorization)
          authorization.fetch("notes").each { |note| lines << "- #{note}" }
          lines << ""
        end

        emit_request_signature_description(lines)
      end

      def emit_auth_alternatives(lines, authorization)
        alternatives = authorization.fetch("alternatives")
        return unless alternatives.length > 1

        rendered = alternatives.map do |names|
          names.empty? ? "`anonymous {}`" : "`#{names.join(' + ')}`"
        end.join(", ")
        lines << "The provider declares #{alternatives.length} alternative security requirements (#{rendered}). The compiler sends only the selected alternative for this operation."
      end

      def emit_request_signature_description(lines)
        signing = context.request_signing
        return unless signing

        roles = signing.fetch("roles").map { |role| "`#{md(role)}`" }.join(", ")
        lines << "Requests for #{roles} also carry `#{md(signing['header'])}`: the #{md(signing['encoding'])} `#{md(signing['algorithm'])}` of the exact transmitted body bytes (the empty byte string for a bodyless request)."
        lines << ""
      end

      def credential_sentence(credential, authorization)
        case credential.fetch("kind")
        when "basic"
          "`#{md(credential['scheme_name'])}`: HTTP Basic. `Authorization: Basic <base64(user:password)>`, encoded per RFC 7617 at request time."
        when "oauth2_client_credentials"
          oauth = authorization.fetch("oauth")
          scopes = Array(oauth["scopes"])
          endpoint = oauth["token_path"] || oauth["token_url"]
          method = oauth.fetch("client_auth_method")
          "`#{md(credential['scheme_name'])}`: OAuth2 `client_credentials` via `#{md(method)}` at `#{md(endpoint)}`. The token cache is isolated by endpoint, client id, and exact scope set.#{scopes.empty? ? '' : " Required scopes: `#{scopes.join(' ')}`."}"
        when "bearer"
          "`#{md(credential['scheme_name'])}`: static bearer token in `Authorization: Bearer <token>`."
        when "api_key_query"
          "`#{md(credential['scheme_name'])}`: API key in the `#{md(credential['query'])}` query parameter."
        when "api_key_cookie"
          "`#{md(credential['scheme_name'])}`: API key in the `#{md(credential['cookie'])}` cookie."
        when "open_id_connect"
          "`#{md(credential['scheme_name'])}`: OpenID Connect. The token must be obtained out of band; see the note below."
        else
          "`#{md(credential['scheme_name'])}`: API key in the `#{md(credential['header'])}` header."
        end
      end

      def operation_authorizations
        @operation_authorizations ||= context.operation_auth_plans.sort_by { |operation_id, _plan| operation_id }
      end

      def emit_operations(lines)
        lines << "## Operations"
        lines << ""
        lines << "| Role | Operation | Direction | Method | Path | Purpose | Idempotency |"
        lines << "| --- | --- | --- | --- | --- | --- | --- |"
        if context.operations.empty?
          lines << "| — | — | — | — | — | No operations were emitted | — |"
        else
          context.operations.each do |operation|
            idempotency = if operation.role == "create"
                            context.idempotency_header ? "deterministic `#{context.idempotency_header}`" : "not declared; no automatic retry"
                          else
                            "—"
                          end
            lines << "| #{md(operation.role)} | `#{md(operation.id)}` | #{md(operation.direction)} | `#{md(operation.method)}` | `#{md(operation.path)}` | #{ROLE_DESCRIPTIONS.fetch(operation.role, ROLE_DESCRIPTIONS['unknown'])} | #{idempotency} |"
          end
        end
        lines << ""
      end

      # `request_method` is the second argument of `create_request` and
      # `check_conditions`. It names the logical action, not the HTTP verb, so
      # the table below is the contract between the platform and this service.
      def emit_request_methods(lines)
        lines << "## Request methods"
        lines << ""
        lines << "`create_request(operation, request_method)` and `check_conditions(operation, request_method)` dispatch on the logical action below. `request_method` is not an HTTP method: it names the action the platform wants performed. Omitting it performs `#{md(actions.default_action)}`."
        lines << ""
        digs = context.provider_operation_key_path.map { |segment| ":#{md(segment)}" }.join(", ")
        lines << "A successful `create_request` returns the normalized provider identifier where the target profile says the platform reads it: `provider_operation_key = payload.dig(#{digs})`. The raw provider response is never handed out. The same payload also keeps `provider_operation_id`, `status`, `amount` and `currency` flat, which is what the reconciliation path reads."
        lines << ""
        form_operations = actions.actions.values.filter_map { |action| action["operation_id"] if action["media_type"] == MediaTypes::FORM }.uniq
        unless form_operations.empty?
          lines << "Request bodies for #{form_operations.map { |id| "`#{md(id)}`" }.join(', ')} are sent as `application/x-www-form-urlencoded` with bracket-nested members (`card[number]=…`, `items[0]=…`), as the specification declares; every other body is JSON. Responses are parsed as JSON in all cases."
          lines << ""
        end
        lines << "| `request_method` | Performs | Provider operation | HTTP | Path | Preconditions |"
        lines << "| --- | --- | --- | --- | --- | --- |"
        actions.actions.each do |name, action|
          preconditions = Array(action["preconditions"]).map { |item| "`#{md(item)}`" }.join(", ")
          lines << "| `#{md(name)}` | #{md(action['purpose'])} | `#{md(action['operation_id'] || 'not compiled')}` | " \
            "`#{md(action['http_method'] || '—')}` | `#{md(action['path'] || '—')}` | #{preconditions} |"
        end
        lines << ""
        unless actions.aliases.empty?
          rendered = actions.aliases.map { |from, to| "`#{md(from)}` → `#{md(to)}`" }.join(", ")
          lines << "Accepted aliases: #{rendered}."
          lines << ""
        end
        lines << "An unknown `request_method` is refused with `provider.unsupported_request_method` and the list of compiled actions; it never falls through to a create."
        unless actions.payment_methods.empty?
          lines << ""
          lines << "The provider declares #{actions.payment_methods.map { |method| "`#{md(method)}`" }.join(', ')} as payment methods, so each is an action of its own. A payment-method action verifies that the operation carries that method, sends that requisite rather than whichever one the platform hash happened to hold first, and fails with `recipient_payment_method_mismatch` when the operation carries another."
          lines << ""
          lines << requisite_layout_sentence
        end
        lines << ""
      end

      # The platform registers one gateway per payment method and dispatches on
      # its payment_method, the case owner's request_method. The specification
      # cannot carry the platform's gateway ids, so the block is a derived
      # proposal with an explicit place for the real values, not a generated fact.
      def emit_gateway_config(lines)
        return unless context.create_operation

        kind = gateway_kind
        family = kind == "payout" ? "WITHDRAW" : "DEPOSIT"
        lines << "## ProviderGateway config"
        lines << ""
        lines << "The platform registers a gateway per payment method, and `request_method` is that gateway's `payment_method`. The specification does not carry the platform's gateway ids, so the values below are derived from it (`<method>_#{md(kind)}` over `#{md(gateway_currency)}`) and are a proposal: TODO confirm them with the platform team before the gateway is enabled."
        lines << ""
        lines << "```json"
        gateway_methods.each do |method|
          lines << JSON.generate("external_method" => "#{method}_#{kind}", "gateway" => "#{gateway_currency}_#{method.upcase}_#{family}")
        end
        lines << "```"
        lines << ""
      end

      def gateway_methods
        actions.payment_methods.empty? ? ["default"] : actions.payment_methods
      end

      def gateway_currency
        (context.money_default_currency || context.platform_currency || "XXX").to_s
      end

      # Whether the create operation pays out or takes a payment, read from its
      # own words; the platform's WITHDRAW/DEPOSIT gateway family follows.
      def gateway_kind
        create = context.create_operation
        text = [create.id, create.path].join(" ").downcase
        text.match?(/payout|withdraw|transfer|disburs|remit/) ? "payout" : "payment"
      end

      # Where each method's requisite is read from on the platform operation.
      # The layout is the target profile's fact, not the specification's.
      def requisite_layout_sentence
        nested = context.nested_recipient_types
        flat = context.recipient_types - nested
        rendered = ->(methods) { methods.map { |method| "`#{md(method)}`" }.join(", ") }
        return "The platform stores every requisite flat on `payout_requisite`, so each method's fields are read from it directly." if nested.empty?

        sentence = "The platform stores #{rendered.call(nested)} nested under its own key in `payout_requisite`, " \
          "so those fields are read as `payout_requisite[\"#{md(nested.first)}\"][\"<field>\"]`."
        return sentence if flat.empty?

        "#{sentence} #{rendered.call(flat)} is stored flat on `payout_requisite` itself, " \
          "e.g. `payout_requisite[\"<field>\"]`, and is tagged with the `request_method` that named it."
      end

      def emit_statuses(lines)
        lines << "## Status mapping"
        lines << ""
        lines << "| Provider status | Platform status |"
        lines << "| --- | --- |"
        if context.status_map.empty?
          lines << "| *(none resolved)* | `in_progress` fail-safe; runtime response is rejected as unknown |"
        else
          context.status_map.each { |source, target| lines << "| `#{md(source)}` | `#{md(target)}` |" }
        end
        lines << ""
      end

      def emit_errors(lines)
        lines << "## Error mapping"
        lines << ""
        lines << "The global table is a fallback. Each outbound operation uses its own HTTP action table; a create 409 that is `idempotent_success` does not become a cancel 409."
        lines << ""
        lines << "| Provider code / HTTP status | Platform error |"
        lines << "| --- | --- |"
        if context.error_map.empty?
          lines << "| *(unknown)* | `provider_error` |"
        else
          context.error_map.each { |source, target| lines << "| `#{md(source)}` | `#{md(target)}` |" }
          lines << "| *(unknown)* | `provider_error` |"
        end
        lines << ""
        declared = context.error_map.keys.reject { |source| source.match?(/\A\d+\z/) }
        unless declared.empty?
          lines << "Provider codes (#{declared.map { |code| "`#{md(code)}`" }.join(', ')}) were read from the declared error vocabulary by keyword, a best-effort reading reported as `ERROR-CODE-001` in `diagnostics.json`; the per-operation HTTP tables below take precedence. On a rejection callback the provider's own code is handed to the platform's reject helper unchanged."
          lines << ""
        end
        emit_amount_limit_reading(lines)
        emit_operation_errors(lines)
      end

      # The platform reading of a provider amount-limit code, stated because it
      # is a contract fact the specification does not carry, together with the
      # one case where the compiled service deliberately does not follow it.
      def emit_amount_limit_reading(lines)
        codes = context.error_map.keys.select { |source| Analysis::ErrorInference.amount_limit_code?(source) }
        return if codes.empty?

        lines << "#{codes.map { |code| "`#{md(code)}`" }.join(', ')} #{codes.one? ? 'is read' : 'are read'} as a limit " \
          "on this operation - an amount outside the allowed range, or a per-operation maximum. The operation is " \
          "rejected as a validation failure (`unprocessable_entity`, `provider.reject`) whatever HTTP status carries " \
          "the code, and is never handed to a human for review."
        lines << ""
        lines << "The one exception is a money-moving 5xx: the request may still have created the operation, so it " \
          "keeps returning `provider.unknown_outcome` for reconciliation rather than declaring the operation rejected."
        lines << ""
      end

      # Only an outbound operation that declares error responses carries a table
      # of its own; the rest fall back to the global one above. Listing an
      # operation with nothing to show, or the inbound callback that issues no
      # request at all, documents a table the service does not have.
      def emit_operation_errors(lines)
        scoped = context.operations.filter_map do |operation|
          actions = context.operation_error_maps[operation.id.to_s]
          next if operation.direction.to_s != "outbound" || actions.nil? || actions.empty?

          [operation.id.to_s, actions]
        end
        return if scoped.empty?

        lines << "Per-operation HTTP actions:"
        lines << ""
        scoped.sort_by(&:first).each do |operation_id, actions|
          rendered = actions.sort_by(&:first).map { |status, action| "`#{md(status)}` → `#{md(action)}`" }.join(", ")
          lines << "- `#{md(operation_id)}`: #{rendered}"
        end
        lines << ""
      end

      def emit_money(lines)
        lines << "## Money conversion"
        lines << ""
        lines << "Operation amounts are parsed with `BigDecimal`, validated against the runtime currency, and encoded as `#{md(context.money_representation)}`. Integer and fixed-width output must be exactly representable; the request is rejected before HTTP instead of rounding or using binary floating point."
        lines << ""
        lines << "Minimum operation amount: `#{md(context.minimum_amount || 'not declared')}` in platform units#{context.minimum_amount_exclusive? ? ' (exclusive)' : ''}."
        lines << "Maximum operation amount: `#{md(context.maximum_amount || 'not declared')}` in platform units#{context.maximum_amount_exclusive? ? ' (exclusive)' : ''}."
        lines << "Operation amount step: `#{md(context.amount_multiple_of || 'not declared')}` in platform units."
        lines << ""
      end

      def emit_callback(lines)
        lines << "## Callback handling"
        lines << ""
        unless context.callback?
          lines << "The provider specification has no supported inbound callback operation. `process_callback` returns a typed `not_implemented` failure; status polling remains available when declared."
          lines << ""
          return
        end

        if context.signature_header
          lines << "Callbacks are signed with `#{md(context.signature_header)}`: `#{md(context.signature_algorithm || 'unresolved algorithm')}` over `#{md(context.signature_material)}`, `#{md(context.signature_encoding || 'unresolved encoding')}` encoded."
          lines << ""
          lines << callback_delivery_paragraph
        elsif context.callback_inbound_auth.empty?
          lines << "No callback signature header was resolved. Review the diagnostics and source map before enabling callbacks in production."
        end
        emit_inbound_auth(lines)
        helpers = context.callback_transition_helpers
        lines << "A final status is applied through the platform's own helpers, `#{md(helpers.fetch('approve'))}(provider_operation_id)` and `#{md(helpers.fetch('reject'))}(provider_operation_id, reason)`, where `reason` is the provider's error code (`error.code`) when the callback carries one and the provider status otherwise. A non-final status changes nothing and is acknowledged with success. `process_callback` returns no `result[:status]` for the platform to act on. The helper names come from the target profile (`contract.callback_transition.helpers`)."
        lines << ""
        lines << "A platform that defines `#{md(context.callback_transition_method)}(provider_operation_id:, platform_operation_id:, platform_status:, delivery_id:, reason:, callback_audit:)` gets the whole transition handed to it instead (`contract.callback_transition.method`). That hook must run as one atomic transaction with delivery deduplication and a terminal-state latch and return the Result contract (`failed?` returning a boolean); Hash results are not accepted. A platform with neither the hook nor the helpers fails with `provider.callback_transition_not_configured`; an invalid return fails with `provider.callback_transition_invalid_result`. The generated service never falls back to a process-local cache."
        if context.callback_amount_path || context.callback_currency_path
          paths = [context.callback_amount_path, context.callback_currency_path].compact.map { |path| "`#{md(path)}`" }
          lines << "The callback contract documents monetary field#{paths.length == 1 ? '' : 's'} #{paths.join(' and ')}. The hook receives each documented value as `provider_amount` and/or `provider_currency`: amount is an exact canonical decimal string and currency is uppercase. These are provider-wire values, not converted platform units. The same atomic transaction must compare them with the expected values stored when the operation was created. Undocumented monetary keywords are not invented."
        end
        lines << "The hook receives `callback_audit` with the delivery id, documented event id/event timestamp when present, `body_bytes`, `body_sha256`, `body_source` (`raw_body`, `reserialized_json` or `parsed_json`) and verified signature metadata. Neither the raw callback body nor the raw signature is exposed. Durable audit storage and the compare-and-transition transaction remain the platform adapter's responsibility."
        lines << ""
      end

      # What the platform hands `process_callback` decides what can be
      # verified. The profile states the delivery form; the recorded
      # `unverified_callback` decision states what a parsed delivery gets.
      def callback_delivery_paragraph
        header = md(context.signature_header)
        subject = md(callback_operation_id)
        verified = "Whenever the delivery carries the raw request bytes - `process_callback` given the raw JSON String, or a Hash with `raw_body` and `headers` - the signature is verified over those bytes before any field is read. A signature header handed over with a parsed body and no raw bytes is checked against the canonical re-serialization of that body: a forgery never passes, and a body the provider serialized differently is refused with `provider.callback_signature_invalid`."
        if context.callback_unverified_policy == "accept"
          "The platform hands `process_callback` the already-parsed JSON body (target profile fact `callback_envelope.delivery: parsed_json`), which is processed as the platform's authenticated call: the webhook controller that owns the raw bytes is where `#{header}` has to be verified, and `SAFETY.md` keeps that residual as a WARN. #{verified} Record `webhook.unverified_callback.#{subject}` as `reject` to refuse parsed deliveries instead."
        else
          "A parsed JSON body with no raw bytes is refused with `provider.callback_raw_body_missing`, because `webhook.unverified_callback.#{subject}` is recorded as `reject`. #{verified} Record `accept` to process parsed deliveries as the platform's authenticated call."
        end
      end

      # Transport credentials authenticate the sender, not the message. Saying
      # so here is the whole point: the operator who reads this table must know
      # that a leaked credential is a forged notification, not merely a leak.
      def emit_inbound_auth(lines)
        credentials = context.callback_inbound_auth
        return if credentials.empty?

        described = credentials.map do |credential|
          variables = credential.fetch("env").values.map { |name| "`#{md(name)}`" }.join(" and ")
          "#{credential.fetch('scheme').tr('_', ' ')} in `#{md(credential.fetch('header'))}` from #{variables}"
        end
        lines << "The callback operation declares inbound authentication: #{described.join('; ')}. Every credential is compared in constant time before any byte of the body is parsed. A delivery without the credential fails with `provider.callback_credential_missing`, a wrong one with `provider.callback_credential_invalid`, both as a typed `unauthorized` failure; an unset variable is an `internal_server_error` carrying `provider.configuration_invalid`, never an authentication failure."
        if context.signature_header
          lines << "Both the transport credential and the body signature must verify: neither alone admits a delivery."
        else
          lines << "Residual risk: a transport credential proves the sender holds a shared secret, not that these bytes are the ones the provider sent. Nothing here binds the credential to the body, so anyone who captures one delivery - from a log, a proxy, or a retry queue - can replay any payload under the same credential. Reconcile through `fetch_status` before releasing money, and ask the provider for a body-signing scheme."
        end
      end

      # Provider request fields the compilation found no platform source for.
      # The compiler sends none of them and invents none of them; this is the
      # place the operator writes the mapping down. A field the provider also
      # declares required blocks release until the answer exists.
      def emit_unmapped_fields(lines)
        fields = context.unresolved_request_fields
        return if fields.empty?

        required = Array(context.request_payload_contract["required"]).map(&:to_s)
        lines << "## Unmapped provider fields"
        lines << ""
        lines << "The specification declares these create-request fields and the platform operation carries no counterpart, so the compiler sends none of them rather than guessing a value. Each is also a `# FIELD-UNMAPPED-001` comment above `FIELD_MAPPINGS` in `#{md(context.service_filename)}`. A field the provider requires is asked about by `paycompiler resolve --spec <spec> --provider #{md(context.provider_slug)}` on the `field_source` axis; record the answer in `decisions.lock.yml` under the subject below."
        lines << ""
        lines << "| Provider field | Required | Where the mapping is recorded |"
        lines << "| --- | --- | --- |"
        fields.each do |field|
          mandatory = required.include?(field.to_s)
          place = if mandatory
                    "`field.source.#{md(field)}` — `FIELD-REQUIRED-UNMAPPED-001` blocks release until it is answered"
                  else
                    "nothing is asked: the specification leaves the field optional and it is not sent"
                  end
          lines << "| `#{md(field)}` | #{mandatory ? 'yes' : 'no'} | #{place} |"
        end
        lines << ""
      end

      # Everything the compiler read out of prose or out of a naming convention
      # rather than out of the document's structure. A best-effort reading that
      # is not written down here is a guess, which is the one thing a payment
      # integration must not contain.
      def emit_assumptions(lines)
        lines << "## Assumptions"
        lines << ""
        lines << "Structure was compiled; the readings below were inferred. Each names the axis that overrides it in `decisions.lock.yml`."
        lines << ""
        lines << "| Axis | Subject | Reading | Evidence |"
        lines << "| --- | --- | --- | --- |"
        assumption_rows.each { |row| lines << row }
        lines << ""
        recorded = actions.assumptions
        if recorded.empty?
          lines << "No decision was taken on a best-effort basis: every reading above follows from the specification's own structure or vocabulary."
        else
          lines << "The compiler took #{recorded.length} best-effort decision#{recorded.length == 1 ? '' : 's'} on its own. Each is reported as `DECISION-ASSUMED-001` in `diagnostics.json` and is replaced the moment the same subject carries an answer in `decisions.lock.yml`:"
          lines << ""
          recorded.sort_by { |entry| Support.read(entry, :subject).to_s }.each do |entry|
            lines << "- `#{md(Support.read(entry, :subject))}` = `#{md(Support.read(entry, :value))}` — #{md(Support.read(entry, :rationale))}."
          end
        end
        lines << ""
      end

      def assumption_rows
        rows = []
        rows << money_assumption_row
        rows.concat(conditional_requirement_rows)
        rows.concat(signature_assumption_rows)
        rows << status_assumption_row
        rows.compact
      end

      def money_assumption_row
        money = context.money || {}
        provenance = Support.read(money, :provenance, default: {}) || {}
        evidence = Support.read(provenance, :evidence, default: {}) || {}
        decision = Support.read(provenance, :decision, default: "inferred").to_s
        signal = Support.read(evidence, :signal).to_s
        reading = "#{md(Support.read(money, :provider_scale, default: 'unresolved'))} units as " \
          "#{md(context.money_representation)}, factor #{md(money['factor'] || 'unresolved')}"
        source = if assumed_subject?(/\Amoney\.unit\./)
                   "assumed by the compiler"
                 elsif decision == "explicit"
                   signal.empty? ? "stated by the specification" : "stated by the specification (#{md(signal)})"
                 else
                   "inferred from the request schema"
                 end
        "| `amount_unit` | `money.unit.#{md(money['request_field'] || 'amount')}` | #{reading} | #{source} |"
      end

      def conditional_requirement_rows
        requirements = actions.raw_conditional_requirements
        if requirements.empty?
          return ["| `required_if` | — | no conditional requirement was reconstructed | the request schema declares its required fields outright |"]
        end

        requirements.map do |requirement|
          variants = Array(Support.read(requirement, :variants, default: [])).map(&:to_s)
          rule = Support.read(requirement, :rule, default: "unresolved").to_s
          decision = Support.read(requirement, :decision, default: "unresolved").to_s
          reading = case rule
                    when "documented" then "required when #{md(Support.read(requirement, :tag))} is #{variants.map { |value| "`#{md(value)}`" }.join(' or ')}"
                    when "always" then "required for every variant"
                    when "never" then "never required"
                    else "not enforced: the decision is open"
                    end
          evidence = case decision
                     when "recorded" then "answered in decisions.lock.yml"
                     when "assumed" then "read from the field description; no oneOf and no discriminator are declared"
                     else "read from the field description and left open"
                     end
          "| `required_if` | `#{md(Support.read(requirement, :subject))}` | #{reading} | #{evidence} |"
        end
      end

      def signature_assumption_rows
        return ["| `signature_encoding` | — | no callback signature is compiled | the specification declares no signature header |"] unless context.signature_header

        [
          "| `signature_encoding` | `webhook.signature_encoding.#{md(callback_operation_id)}` | `#{md(context.signature_encoding || 'unresolved')}` | " \
            "#{assumed_subject?(/\Awebhook\.signature_encoding\./) ? 'assumed by the compiler' : 'stated by the specification'} |",
          "| `signature_material` | `webhook.signature_material.#{md(callback_operation_id)}` | `#{md(context.signature_material || 'unresolved')}` | " \
            "#{assumed_subject?(/\Awebhook\.signature_material\./) ? 'assumed by the compiler' : 'stated by the specification'} |",
          "| `unverified_callback` | `webhook.unverified_callback.#{md(callback_operation_id)}` | `#{md(context.callback_unverified_policy)}` | " \
            "#{assumed_subject?(/\Awebhook\.unverified_callback\./) ? 'assumed by the compiler' : 'recorded by an operator'} |"
        ]
      end

      # OpenAPI has no place to declare what a provider status means to a
      # platform, so the mapping is always read from the provider's own status
      # vocabulary against the three platform states.
      def status_assumption_row
        unresolved = context.status_map.count { |_source, target| target.to_s == "unresolved" }
        reading = if context.status_map.empty?
                    "no provider status is mapped"
                  else
                    "#{context.status_map.length} status#{context.status_map.length == 1 ? '' : 'es'} mapped#{unresolved.zero? ? '' : ", #{unresolved} left unresolved"}"
                  end
        "| `status_mapping` | `status.<provider status>` | #{reading} | " \
          "the specification declares no provider-to-platform table; the mapping follows the provider's status vocabulary |"
      end

      def callback_operation_id
        context.callback_operation&.id || "callback"
      end

      def assumed_subject?(pattern)
        actions.assumptions.any? { |entry| Support.read(entry, :subject).to_s.match?(pattern) }
      end

      # The overrides file is a mechanism, not a place to special-case a
      # provider: every axis below is derived from a question the compiler
      # asked about this specification, and nothing in it names a vendor.
      def emit_overrides(lines)
        lines << "## Overrides"
        lines << ""
        lines << "Decisions the specification does not settle are recorded in a single `decisions.lock.yml`, produced and re-read by `paycompiler resolve --spec <spec> --provider #{md(context.provider_slug)}` and applied with `--lock decisions.lock.yml`. Each answer is keyed by a stable question id, so it survives regeneration; an answer recorded for a different specification digest is reported as stale instead of being applied."
        lines << ""
        lines << "| Axis | Subject | Decides |"
        lines << "| --- | --- | --- |"
        OVERRIDE_AXES.each do |axis, subject, purpose|
          lines << "| `#{md(axis)}` | `#{md(subject)}` | #{md(purpose)} |"
        end
        lines << ""
        lines << "```yaml"
        lines << "version: 1"
        lines << "provider: \"#{md(context.provider_slug)}\""
        lines << "spec_sha256: \"#{md(context.spec_digest.to_s[0, 64])}\""
        lines << "answers:"
        lines << "  <question id>:"
        lines << "    subject: \"money.unit.amount\"   # axis amount_unit"
        lines << "    value: \"minor\""
        lines << "    spec_sha256: \"<the digest above>\""
        lines << "```"
        lines << ""
        lines << "`paycompiler compile --lock decisions.lock.yml --check` fails when an answer is missing or stale, so an integration cannot be promoted on a decision nobody made."
        lines << ""
      end

      def emit_fail_safe_notes(lines)
        lines << "## Fail-safe behavior"
        lines << ""
        lines << "- Unknown provider statuses from callbacks return `provider.unknown_status`; uninterpretable status-poll responses return `provider.response_invalid`. Neither path approves or rejects an operation."
        lines << "- Unknown provider or HTTP errors map to `provider_error`."
        lines << "- A missing provider operation ID blocks status polling."
        emit_poll_snapshot_note(lines)
        lines << "- Provider HTTP calls use bounded connect/read/write timeouts and disable Net::HTTP automatic retries (`max_retries: 0`)."
        lines << "- A timeout, money-moving HTTP 5xx, or accepted create/follow-up response that cannot be safely interpreted returns `provider.unknown_outcome` with platform/provider correlation, provider request/correlation response IDs when available, `retry_policy: never`, and the compiled reconciliation target. The host must durably record this result and reconcile before any resend."
        lines << "- `persistent_dispatch_claim: false` and `at_most_once_guarantee: false` are intentional: the generated process does not pretend to provide durable dispatch semantics."
        lines << "- A configured callback signature must validate before any operation transition."
        lines << "- Callback event and status must agree; delivery deduplication and final-state monotonicity are delegated to the atomic platform transition."
        lines << "- See `INTEGRATION_RECEIPT.md` and `#{context.source_map_filename}` for unresolved decisions and source provenance."
        lines << ""
      end

      # Documented only where it is compiled: the guard exists when the target
      # profile binds the operation's status field, and not otherwise.
      def emit_poll_snapshot_note(lines)
        path = context.poll_status_path
        return unless path

        final = context.poll_final_statuses.map { |status| "`#{md(status)}`" }.join(", ")
        lines << "- `fetch_status` reads `operation.#{md(path)}` before the request and again before interpreting the response. " \
          "A snapshot already in #{final} returns `provider.operation_already_final` with `current_status` " \
          "instead of a provider status that could reopen a settled operation. An operation snapshot is not a database lock: the platform " \
          "still has to reject writes that change an already terminal status, which is why `PAY-FINAL-001` stays a WARN for polling."
      end

      def md(value)
        Support.markdown(value)
      end
    end
  end
end
