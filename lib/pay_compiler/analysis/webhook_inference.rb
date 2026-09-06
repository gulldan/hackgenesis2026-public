# frozen_string_literal: true

require_relative "document_view"

module PayCompiler
  module Analysis
    class WebhookInference
      def initialize(operations:, view:, diagnostics:)
        @operations = operations
        @view = view
        @diagnostics = diagnostics
      end

      def call(events: [])
        callback = operations.find { |operation| operation.inbound? && operation.role == :callback }
        return { supported: false }.freeze unless callback

        signature_parameter = callback.parameters.find do |parameter|
          parameter.is_a?(Hash) && parameter["in"] == "header" &&
            [parameter["name"], parameter["description"]].compact.join(" ").match?(/signature|подпис/i)
        end
        algorithm_text = [signature_parameter&.dig("description"), callback.summary].compact.join(" ")
        algorithm = signature_algorithm(algorithm_text)
        encoding = signature_encoding(algorithm_text, algorithm)
        tolerance = signature_tolerance_seconds(algorithm_text)
        material = signature_material(algorithm_text, algorithm)
        effective_tolerance = algorithm == "jws-rs256" ? nil : tolerance

        report_signature_requirement(
          callback, signature_parameter, algorithm, encoding, material, effective_tolerance
        ) if signature_parameter
        inbound_auth = resolve_inbound_authorization(
          callback, signature_parameter, algorithm, encoding, material, effective_tolerance
        )
        validate_signature_freshness(callback, algorithm, tolerance)

        callback_schema = view.resolve_or_self(callback.request_schema)
        required = Array(callback_schema.is_a?(Hash) ? callback_schema["required"] : nil)
        paths = callback_field_paths(callback.request_schema)
        provider_key = preferred_path(paths, %w[payout_id payment_id deposit_id transfer_id id], prefer_data: true)
        platform_key = preferred_path(paths, %w[external_id merchant_reference order_id reference])
        delivery_key = preferred_delivery_path(paths, provider_key)
        status_key = preferred_path(paths, %w[status state])
        event_key = preferred_path(paths, %w[event event_type type])
        amount_key = preferred_amount_path(paths)
        currency_key = preferred_path(paths, %w[currency currency_code ccy], prefer_data: true, prefer_money: true)
        timestamp_key = preferred_path(
          paths,
          %w[occurred_at event_timestamp timestamp completed_at created_at updated_at settled_at]
        )
        report_provider_only_correlation(callback, provider_key, platform_key, required)

        {
          supported: true,
          operation_id: callback.id,
          signature_header: signature_parameter&.dig("name"),
          signature_algorithm: algorithm,
          signature_encoding: encoding,
          signature_material: algorithm == "jws-rs256" ? "raw_body" : material,
          signature_tolerance_seconds: effective_tolerance,
          inbound_auth: inbound_auth,
          jwks_path: jwks_path(algorithm_text),
          provider_correlation_key: provider_key,
          platform_correlation_key: platform_key,
          delivery_key: delivery_key,
          status_key: status_key,
          event_key: event_key,
          amount_key: amount_key,
          currency_key: currency_key,
          timestamp_key: timestamp_key,
          events: events.map(&:to_s).uniq.sort.freeze
        }.freeze
      end

      private

      attr_reader :operations, :view, :diagnostics

      def signature_algorithm(text)
        return "hmac-sha256" if text.match?(/HMAC[-_ ]?SHA[-_ ]?256/i)
        return "jws-rs256" if text.match?(/\bRS256\b/i)

        "unresolved"
      end

      # An OpenAPI Security Requirement Object is a conjunction, and the array
      # of them is a disjunction. The generated handler enforces exactly one
      # conjunction, so a requirement is lowered only when every concrete
      # scheme in it has an executable form, and the alternatives are lowered
      # only when they all reduce to the same credential set - turning a real
      # OR into an AND would reject deliveries the provider is allowed to send.
      def resolve_inbound_authorization(callback, signature_parameter, algorithm, encoding, material, tolerance)
        requirements = Array(callback.auth)
          .group_by { |entry| entry["requirement"].to_i }
          .transform_values { |entries| entries.reject { |entry| entry["anonymous"] } }
          .reject { |_index, entries| entries.empty? }
        lowered = requirements.to_h do |index, entries|
          [index, inbound_credentials(entries, signature_parameter, algorithm, encoding, material, tolerance)]
        end
        lowered = lowered.transform_values { nil } if lowered.values.compact.uniq.length > 1
        unsupported = lowered.filter_map do |index, credentials|
          next if credentials

          { requirement: index, schemes: requirements.fetch(index).map { |entry| inbound_scheme_description(entry) } }
        end
        report_unsupported_inbound_authorization(callback, unsupported)
        return [].freeze unless unsupported.empty?

        lowered.values.compact.first || [].freeze
      end

      def inbound_credentials(entries, signature_parameter, algorithm, encoding, material, tolerance)
        signatures = 0
        credentials = []
        entries.each do |entry|
          if executable_signature_scheme?(entry, signature_parameter, algorithm, encoding, material, tolerance)
            signatures += 1
            next
          end

          credential = transport_credential(entry, signature_parameter)
          return nil unless credential

          credentials << credential
        end
        return nil if signatures > 1
        # One environment variable per credential kind and one credential per
        # header: a second scheme of either would silently share the first.
        return nil unless credentials.map { |item| item["scheme"] }.uniq.length == credentials.length
        return nil unless credentials.map { |item| item["header"].downcase }.uniq.length == credentials.length

        credentials.sort_by { |item| item["scheme"] }.freeze
      end

      # HTTP basic, HTTP bearer and an apiKey header are shared secrets the
      # generated handler can compare in constant time against configuration.
      # OAuth2, OpenID Connect, mutual TLS and HTTP digest are not: they need a
      # token introspection call, a TLS peer certificate or a challenge the
      # handler never issued.
      def transport_credential(entry, signature_parameter)
        return nil if entry["declared"] == false

        header, scheme =
          if entry["type"].to_s == "http" && %w[basic bearer].include?(entry["scheme"].to_s.downcase)
            ["Authorization", entry["scheme"].to_s.downcase]
          elsif entry["type"].to_s == "apiKey" && entry["in"].to_s == "header"
            [entry["parameter_name"].to_s, "api_key"]
          end
        return nil if header.to_s.empty?
        # The signature header carries a digest of the body, not a credential
        # to compare literally; it is verified by the signature contract.
        return nil if signature_parameter && header.casecmp?(signature_parameter["name"].to_s)

        { "scheme" => scheme, "header" => header, "security_scheme" => entry["name"].to_s }.freeze
      end

      def report_unsupported_inbound_authorization(callback, unsupported)
        return if unsupported.empty?

        diagnostics.add(
          "AUTH-INBOUND-UNSUPPORTED-001", :error,
          "#{callback.id} declares inbound authentication that the generated callback handler cannot enforce",
          pointer: callback.source.pointer,
          details: {
            unsupported_requirements: unsupported,
            supported_contract: "one security requirement combining HTTP basic, HTTP bearer and apiKey header credentials with at most one verified signature header",
            consequence: "generation is blocked instead of accepting a callback after checking only part of an AND requirement"
          }
        )
      end

      def executable_signature_scheme?(entry, signature_parameter, algorithm, encoding, material, tolerance)
        return false unless entry["declared"] != false
        return false unless entry["type"].to_s == "apiKey" && entry["in"].to_s == "header"
        return false unless signature_parameter
        return false unless entry["parameter_name"].to_s.casecmp?(signature_parameter["name"].to_s)

        supported_signature_contract?(algorithm, encoding) &&
          supported_signature_material?(algorithm, material, tolerance)
      end

      def supported_signature_contract?(algorithm, encoding)
        (algorithm == "hmac-sha256" && %w[hex_lower hex_upper base64 base64url].include?(encoding)) ||
          (algorithm == "jws-rs256" && encoding == "jws_compact")
      end

      def supported_signature_material?(algorithm, material, tolerance)
        if algorithm == "hmac-sha256"
          return tolerance.is_a?(Integer) && tolerance.positive? if material == "timestamp.raw_body"

          material == "raw_body" && tolerance.nil?
        else
          algorithm == "jws-rs256" && material == "raw_body" && tolerance.nil?
        end
      end

      def inbound_scheme_description(entry)
        {
          name: entry["name"].to_s,
          type: entry["type"].to_s,
          scheme: entry["scheme"].to_s,
          location: entry["in"].to_s,
          parameter_name: entry["parameter_name"].to_s,
          declared: entry["declared"] != false
        }
      end

      def validate_signature_freshness(callback, algorithm, tolerance)
        return unless algorithm == "jws-rs256" && tolerance

        diagnostics.add(
          "SEC-WEBHOOK-FRESHNESS-UNSUPPORTED-001", :error,
          "#{callback.id} requires a #{tolerance}-second freshness window, but the generated RS256 JWS verifier does not inspect a signed timestamp",
          pointer: callback.source.pointer,
          details: {
            algorithm: algorithm,
            tolerance_seconds: tolerance,
            consequence: "the freshness claim is omitted from MIR and generation is blocked"
          }
        )
      end

      def report_signature_requirement(callback, parameter, algorithm, encoding, material, tolerance)
        executable = supported_signature_contract?(algorithm, encoding) &&
          supported_signature_material?(algorithm, material, tolerance)
        # A contract the specification states in full is a fact to record, not
        # a warning to act on; only a gap in it blocks the release.
        message = if executable
                    "#{parameter['name']} is verified with #{algorithm} / #{encoding} over #{material}, as the specification states"
                  else
                    "Webhook verification requires an explicit executable algorithm, digest encoding, and signed byte material for #{parameter['name']}"
                  end
        diagnostics.add(
          "SEC-WEBHOOK-001", executable ? :info : :error, message,
          pointer: callback.source.pointer,
          details: {
            header: parameter["name"], algorithm: algorithm, encoding: encoding,
            material: material, tolerance_seconds: tolerance
          }.compact
        )
      end

      def report_provider_only_correlation(callback, provider_key, platform_key, required)
        return unless provider_key && (!platform_key || !required.include?(platform_key))

        diagnostics.add(
          "CORR-001", :info,
          "Callback correlation uses provider key #{provider_key}; platform key #{platform_key || 'is absent'} is not required",
          pointer: callback.source.pointer,
          details: { provider_key: provider_key, platform_key: platform_key }
        )
      end

      def signature_tolerance_seconds(text)
        match = text.to_s.match(/(?:older\s+than|within|no\s+more\s+than)\s+(\d+)\s*(seconds?|minutes?|hours?)/i)
        return unless match

        multiplier = { "second" => 1, "minute" => 60, "hour" => 3600 }.fetch(match[2].downcase.delete_suffix("s"))
        Integer(match[1], 10) * multiplier
      end

      def signature_encoding(text, algorithm)
        return "jws_compact" if algorithm == "jws-rs256"
        return "base64url" if text.match?(/base64url|url-?safe base ?64/i)
        return "base64" if text.match?(/base ?64/i)
        return "hex_upper" if text.match?(/upper[- ]?case hex/i)
        return "hex_lower" if text.match?(/lower[- ]?case hex/i)
        "unresolved"
      end

      def signature_material(text, algorithm)
        return "raw_body" if algorithm == "jws-rs256"

        raw_body = text.match?(/raw\s+(?:request\s+)?(?:body|bytes)|exact\s+(?:request\s+)?body\s+bytes|точных\s+байтов\s+тела\s+(?:http-?)?запроса/i)
        timestamp_body = text.match?(/(?:<t>|timestamp|unix\s+(?:timestamp|ts)).{0,80}\..{0,80}(?:raw\s+(?:request\s+)?body|exact\s+(?:request\s+)?body\s+bytes)/i)
        return "timestamp.raw_body" if timestamp_body
        return "raw_body" if raw_body

        "unresolved"
      end

      def callback_field_paths(schema, prefix = [], seen = [])
        resolved = view.resolve_or_self(schema)
        return [] unless resolved.is_a?(Hash)

        identity = schema.is_a?(Hash) && schema["$ref"] ? schema["$ref"] : resolved.object_id
        return [] if seen.include?(identity)

        next_seen = seen + [identity]
        paths = []
        properties = resolved["properties"]
        if properties.is_a?(Hash)
          properties.each do |name, child|
            path = prefix + [name.to_s]
            paths << path.join(".")
            paths.concat(callback_field_paths(child, path, next_seen))
          end
        end
        %w[allOf oneOf anyOf].each do |composition|
          Array(resolved[composition]).each { |child| paths.concat(callback_field_paths(child, prefix, next_seen)) }
        end
        paths.uniq
      end

      def preferred_path(paths, names, prefer_data: false, prefer_money: false)
        candidates = paths.select { |path| names.include?(path.split(".").last) }
        candidates.min_by do |path|
          segments = path.split(".")
          semantic = segments.last == "id" ? 1 : 0
          data = prefer_data && segments.include?("data") ? 0 : 1
          money = prefer_money && segments.include?("money") ? 0 : 1
          [semantic, data, money, names.index(segments.last), segments.length, path]
        end
      end

      def preferred_amount_path(paths)
        candidates = paths.select do |path|
          segments = path.split(".")
          %w[amount sum].include?(segments.last) ||
            (segments.last == "value" && segments[0...-1].any? { |segment| %w[money amount].include?(segment) })
        end
        candidates.min_by do |path|
          segments = path.split(".")
          leaf_of_money_object = segments.length > 1 && %w[money amount].include?(segments[-2])
          [
            leaf_of_money_object ? 0 : 1,
            segments.include?("data") ? 0 : 1,
            segments.intersect?(%w[money amount]) ? 0 : 1,
            %w[amount value sum].index(segments.last),
            segments.length,
            path,
          ]
        end
      end

      def preferred_delivery_path(paths, provider_path)
        explicit = preferred_path(paths, %w[event_id notification_id delivery_id message_id nonce])
        return explicit if explicit

        paths.select { |path| path.split(".").last == "id" && path != provider_path }
          .min_by { |path| [path.split(".").length, path] }
      end

      def jwks_path(text)
        operation = operations.find do |candidate|
          candidate.outbound? && candidate.method == "GET" && candidate.path.match?(%r{(?:\A|/)jwks(?:\z|[/?])}i)
        end
        documented = text[
          %r{/[A-Za-z0-9._~!$&'()*+,;=:@%/-]*jwks[A-Za-z0-9._~!$&'()*+,;=:@%/-]*}i
        ]&.sub(/[.,;:]+\z/, "")
        operation&.path || documented
      end
    end
  end
end
