# frozen_string_literal: true

module PayCompiler
  module IR
    class Lowerer
      class LoweringSupport
        attr_reader :money, :status_map

        def initialize(hir, profile:, currency_registry:)
          @hir = hir
          @profile = profile
          @money = hir.mappings.fetch(:money)
          @status_map = hir.mappings.fetch(:statuses)
          @platform_money = Money::PlatformType.from_profile(profile)
          @currency_registry = currency_registry
          @response_path_resolver = ResponsePathResolver.new(hir)
        end

        def final_statuses
          (profile&.statuses || {}).select { |_name, kind| %w[final_success final_failure].include?(kind.to_s) }.keys.map(&:to_s).sort
        end

        # Where the platform keeps the operation's current status, bound by the
        # target profile like every other operation field. A profile that binds
        # no status field gets no poll snapshot guard: a guard reading a path
        # nobody promised to supply is a safety claim that can never fire.
        def status_path
          binding = (profile&.operation || {})["status"]
          path = binding.is_a?(Hash) ? binding["path"].to_s : ""
          path.empty? ? nil : path
        end

        def follow_up_steps
          flow = hir.mappings[:flow]
          return [] unless flow.is_a?(Hash) && flow[:placement].to_s == "create_request"

          Array(flow[:steps])
        end

        def success_statuses(operation)
          operation.responses.keys.map(&:to_s).select do |status|
            status.match?(/\A2\d\d\z/) || response_action(operation, status) == "idempotent_success"
          end
        end

        def response_actions(operation)
          operation.responses.each_with_object({}) do |(status, _response), result|
            key = status.to_s
            result[key] = response_action(operation, key) || "success"
          end
        end

        def response_action(operation, status)
          scoped = hir.mappings[:operation_errors]
          operation_mapping = scoped[operation.id] || scoped[operation.id.to_sym] if scoped.is_a?(Hash)
          action = operation_mapping[status] || operation_mapping[status.to_sym] if operation_mapping.is_a?(Hash)
          action || hir.mappings.fetch(:errors)[status]
        end

        def unknown_outcome_contract(provider_id: nil)
          status = hir.operations.find { |operation| operation.role == :status }
          {
            action: status ? "reconcile" : "manual_review",
            status_operation_id: status&.id,
            provider_id: provider_id,
            persistent_dispatch_claim: false,
            at_most_once_guarantee: false,
            residual_risk: "the provider may have accepted the request before the transport failed"
          }.compact
        end

        def build_request_fields(amount_ref)
          hir.mappings.fetch(:fields).each_with_object({}) do |(provider_field, platform_field), fields|
            fields[provider_field] = if platform_field == Domain::SemanticFieldClassifier::AMOUNT
                                       amount_ref
                                     elsif platform_field == Domain::SemanticFieldClassifier::IDENTIFIER
                                       "%platform_id"
                                     elsif platform_field == Domain::SemanticFieldClassifier::UNRESOLVED
                                       "TODO(#{provider_field})"
                                     else
                                       platform_field
                                     end
          end
        end

        def request_uses_money?
          fields = hir.mappings[:fields]
          fields.is_a?(Hash) && fields.value?(Domain::SemanticFieldClassifier::AMOUNT)
        end

        def status_request_fields
          fields = hir.mappings[:status_request_fields]
          return {} unless fields.is_a?(Hash)

          fields.to_h do |provider_field, platform_field|
            value = platform_field.to_s == "operation.provider_operation_id" ? "%provider_id" : "TODO(#{provider_field})"
            [provider_field.to_s, value]
          end
        end

        # The credentials the request actually carries. `security` is a list of
        # alternatives, so only the requirement the analyzer selected is lowered;
        # lowering all of them would put two mutually exclusive credentials on
        # one request. A scheme that does not travel in a header - mutual TLS, an
        # API key in the query string - contributes no header here.
        def request_headers(operation, idempotency_key: nil)
          headers = {}
          selected_auth(operation).each do |auth|
            name = credential_header(auth)
            headers[name] = "$credential.#{auth['name']}" if name
          end
          configuration_parameters(operation, "header").each do |name, source|
            # A credential the security requirement already binds is never
            # overwritten by a constant: the request must carry one value for
            # the header, and the compiled credential is the one it carries.
            next if headers.keys.any? { |bound| bound.to_s.casecmp?(name) }

            headers[name] = source
          end
          header = idempotency_header(operation) if idempotency_key
          headers[header] = idempotency_key if header
          headers
        end

        # The account constants the operator sourced from configuration, for
        # the parameters this operation actually declares. An answer is
        # recorded once per location and name; binding it only where the
        # specification asks for it keeps a constant one endpoint needs off
        # every other request.
        def configuration_parameters(operation, location)
          recorded = hir.mappings[:parameters]
          scoped = recorded.is_a?(Hash) ? (recorded[location] || recorded[location.to_sym]) : nil
          return {} unless scoped.is_a?(Hash) && !scoped.empty?

          Array(operation.parameters).each_with_object({}) do |parameter, selected|
            next unless parameter.is_a?(Hash) && parameter["in"].to_s == location

            name = parameter["name"].to_s
            source = scoped[name]
            selected[name] = source if source
          end
        end

        def selected_auth(operation)
          plan = operation_auth_plan(operation)
          return Array(plan["schemes"]) if plan.is_a?(Hash)

          entries = Array(operation.auth)
          requirement = entries.map { |entry| entry["requirement"].to_i }.min
          entries.select { |entry| entry["requirement"].to_i == requirement.to_i }
        end

        def credential_header(auth)
          kind = auth["kind"].to_s
          return auth["parameter_name"] if kind == "api_key"
          return "Authorization" if %w[basic bearer oauth2_client_credentials].include?(kind)
          return nil unless kind.empty?

          case auth["type"]
          when "apiKey" then auth["in"].nil? || auth["in"] == "header" ? auth["parameter_name"] : nil
          when "http" then %w[basic bearer].include?(auth["scheme"].to_s.downcase) ? "Authorization" : nil
          when "oauth2" then "Authorization"
          end
        end

        def operation_auth_plan(operation)
          plan = hir.mappings[:auth_plan]
          return nil unless plan.is_a?(Hash)

          operations = plan["operations"] || plan[:operations]
          selected = operations[operation.id] || operations[operation.id.to_sym] if operations.is_a?(Hash)
          selected || plan
        end

        def path_parameters(operation)
          names = operation.path.scan(/\{([^}]+)\}/).flatten.uniq
          return {} if names.empty?

          provider_name = operation.role == :status ? provider_identifier_parameter(names) : nil
          configured = configuration_parameters(operation, "path")
          names.to_h do |name|
            # The provider identifier the platform already carries wins: a
            # recorded constant answers a segment nothing was bound to, it does
            # not replace a binding the contract makes.
            source = name == provider_name ? "%provider_id" : configured[name] || "operation.#{name}"
            [name, source]
          end
        end

        def query_parameters(operation)
          configuration_parameters(operation, "query")
        end

        def provider_identifier_parameter(names)
          names.find { |name| name.match?(/(?:payout|payment|transfer|deposit|transaction|provider).*id|id.*(?:payout|payment|transfer|deposit|transaction|provider)/i) } ||
            names.one? && names.first
        end

        # The provider names its own idempotency header, and the spelling is not
        # standardised: "Idempotency-Key" and "Idempotence-Key" are both in the
        # field. Binding the declared name here is what keeps the backend from
        # sending a header the provider ignores.
        def idempotency_header(operation)
          parameter = operation.parameters.find do |candidate|
            candidate.is_a?(Hash) &&
              candidate["name"].to_s.match?(IDEMPOTENCY_PARAMETER) &&
              (candidate["in"].nil? || candidate["in"].to_s == "header")
          end
          parameter && parameter["name"].to_s
        end

        def response_paths(operation)
          response_path_resolver.call(operation, success_statuses: success_statuses(operation))
        end

        def response_identifier_types(operation, paths)
          response_path_resolver.identifier_types(
            operation,
            success_statuses: success_statuses(operation),
            paths: paths
          )
        end

        def callback_event_statuses(webhook)
          Array(webhook[:events]).each_with_object({}) do |event, mapping|
            state = event.to_s.split(/[.:]/).last.to_s
            mapping[event.to_s] = state if status_map.key?(state)
          end.freeze
        end

        def callback_transition_contract
          contract = profile&.contract
          raw = contract.is_a?(Hash) ? contract["callback_transition"] : nil
          raw = {} unless raw.is_a?(Hash)
          helpers = raw["helpers"].is_a?(Hash) ? raw["helpers"] : {}
          defaults = Domain::TargetProfile::DEFAULT_CALLBACK_HELPERS
          {
            method: raw.fetch("method", Domain::TargetProfile::DEFAULT_CALLBACK_TRANSITION_METHOD).to_s,
            approve: helpers.fetch("approve", defaults.fetch("approve")).to_s,
            reject: helpers.fetch("reject", defaults.fetch("reject")).to_s,
            guarantees: Array(raw["guarantees"]).map(&:to_s).sort
          }
        end

        # The single money conversion `create_request` performs, or nil when the
        # provider takes the platform amount unchanged.
        #
        # Every constant the conversion needs comes from the money mapping: the
        # width of a decimal string, the field names of a money object, where its
        # exponent and currency come from at run time. The backend reads the
        # instruction and never re-derives any of it from raw schemas, so a value
        # that is not on the instruction is a value the backend cannot invent.
        def money_conversion
          return money_object_conversion if money[:provider_representation] == :object && money[:object_fields]

          if money[:provider_scale] == :dynamic && money[:provider_representation] == :integer
            return instruction(
              "%provider_amount", :scale_currency,
              money_conversion_arguments(input: "%amount"),
              provider_money_type,
              provenance: money[:provenance]
            )
          end
          if money[:factor] && money[:factor].to_i != 1
            return instruction(
              "%provider_amount", :scale,
              money_conversion_arguments(input: "%amount", factor: money[:factor]),
              provider_money_type,
              provenance: money[:provenance]
            )
          end
          if money[:provider_representation] == :integer && money[:platform_representation] == :decimal
            return instruction(
              "%provider_amount", :round_integer,
              money_conversion_arguments(input: "%amount"),
              provider_money_type,
              provenance: money[:provenance]
            )
          end
          if money[:provider_representation] == :decimal_string
            return instruction(
              "%provider_amount", :format_decimal,
              money_conversion_arguments(input: "%amount", decimal_places: money[:decimal_places]).compact,
              provider_money_type,
              provenance: money[:provenance]
            )
          end
          if money[:provider_representation] == :decimal
            return instruction(
              "%provider_amount", :preserve_decimal,
              money_conversion_arguments(input: "%amount"),
              provider_money_type,
              provenance: money[:provenance]
            )
          end
          return unless money[:dynamic]

          money_object_conversion
        end

        def money_object_conversion
          fields = money[:object_fields] || DEFAULT_MONEY_OBJECT_FIELDS
          representation = money[:amount_representation] || :integer_scaled
          arguments = {
            input: "%amount",
            fields: fields,
            amount_representation: representation,
            decimal_places: money[:decimal_places],
            exponent: money_exponent_source(fields, representation),
            default_exponent: money[:default_exponent],
            currency: MONEY_CURRENCY_SOURCE,
            default_currency: money[:default_currency],
            allowed_currencies: money[:allowed_currencies],
            currency_exponents: currency_exponents,
            format_unresolved: money[:format_unresolved],
            exact: true
          }.compact
          instruction("%provider_amount", :money_object, arguments, provider_money_type, provenance: money[:provenance])
        end

        # An object that carries its own exponent member, and an object whose
        # integer value counts minor units, both need one at run time; an object
        # whose value is already a major-unit decimal needs none, and saying so is
        # what keeps the backend from inventing an `exponent` key the provider
        # never declared.
        def money_exponent_source(fields, representation)
          return MONEY_CURRENCY_SOURCE if fields.key?("exponent") || representation == :integer_minor

          nil
        end

        def money_conversion_arguments(**arguments)
          {
            currency: MONEY_CURRENCY_SOURCE,
            allowed_currencies: money[:allowed_currencies],
            currency_exponents: currency_exponents,
            format_unresolved: money[:format_unresolved],
            exact: true
          }.merge(arguments).compact
        end

        def currency_exponents
          @currency_exponents ||= currency_registry.table(overrides: money[:recorded_exponents])
        end

        def platform_money_type
          if platform_money
            return Domain::Types::Money.new(
              currency: platform_money.currency,
              scale: platform_money.scale,
              representation: platform_money.representation
            )
          end

          Domain::Types::Money.new(
            currency: money[:currency],
            scale: :major,
            representation: :decimal
          )
        end

        def provider_money_type
          Domain::Types::Money.new(
            currency: platform_money_type.currency,
            scale: money[:provider_scale],
            representation: money[:provider_representation]
          )
        end

        def instruction(result, opcode, arguments, type, effects: [], provenance: nil)
          Instruction.new(result: result, opcode: opcode, arguments: arguments, type: type, effects: effects, provenance: provenance)
        end

        private

        attr_reader :hir, :profile, :platform_money, :currency_registry, :response_path_resolver
      end
    end
  end
end
