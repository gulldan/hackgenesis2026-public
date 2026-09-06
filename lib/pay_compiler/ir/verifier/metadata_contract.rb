# frozen_string_literal: true

require_relative "../../transport/origin"
require_relative "../../money/currency_registry"

module PayCompiler
  module IR
    class Verifier
      # Binds security- and payment-sensitive executable MIR data back to the
      # canonical metadata retained from analysis. Optimization passes may not
      # change either side independently.
      module MetadataContract
        private

        def verify_transport_plan(program, bag)
          plan = read(program.metadata, :transport)
          return if plan.nil?

          origins = read(plan, :provider_origins)
          server_urls = read(plan, :provider_server_urls)
          oauth_origins = read(plan, :oauth_origins)
          valid_origins = canonical_origin_array?(origins)
          derived = Array(server_urls).map { |url| canonical_server_origin(url) }
          derived_origins = derived.compact.uniq.sort
          valid_servers = server_urls.is_a?(Array) && server_urls == server_urls.uniq.sort &&
            !derived.include?(nil) && derived_origins == origins && (server_urls.empty? == origins.empty?)
          expected_oauth = expected_oauth_origins(program)
          valid_oauth = oauth_origins.is_a?(Hash) &&
            oauth_origins.keys.all? { |key| key.is_a?(String) } &&
            oauth_origins.keys == oauth_origins.keys.sort &&
            oauth_origins.values.all? { |origin| canonical_origin?(origin) } && oauth_origins == expected_oauth
          return if valid_origins && valid_servers && valid_oauth

          bag.add(
            "MIR-TYPE-001", :fatal,
            "MIR transport plan must bind common server URLs and OAuth endpoints to canonical HTTPS origins",
            details: {
              provider_origins: Array(origins),
              derived_provider_origins: derived_origins,
              oauth_operation_ids: oauth_origins.is_a?(Hash) ? oauth_origins.keys : [],
              expected_oauth_operation_ids: expected_oauth.keys
            }
          )
        end

        def canonical_origin_array?(origins)
          origins.is_a?(Array) && origins == origins.uniq.sort && origins.all? { |origin| canonical_origin?(origin) }
        end

        def canonical_origin?(value)
          value.is_a?(String) && Transport::Origin.parse(value).canonical == value
        rescue Transport::Invalid
          false
        end

        def canonical_server_origin(value)
          uri = URI.parse(value.to_s)
          return if uri.query || uri.fragment

          origin = Transport::Origin.parse(uri).canonical
          path = uri.path.to_s.sub(%r{/+\z}, "")
          path = "" if path == "/"
          return unless "#{origin}#{path}" == value

          origin
        rescue URI::InvalidURIError, Transport::Invalid
          nil
        end

        def expected_oauth_origins(program)
          program.procedures.flat_map(&:instructions).select { |instruction| instruction.opcode == :http_request }
            .each_with_object({}) do |instruction, expected|
              operation_id = read(instruction.arguments, :operation_id).to_s
              authorization = read(instruction.arguments, :authorization)
              Array(read(authorization, :schemes)).each do |scheme|
                next unless read(scheme, :kind).to_s == "oauth2_client_credentials"

                token_url = read(scheme, :token_url).to_s
                next if token_url.empty? || URI.parse(token_url).scheme.nil?

                origin = Transport::Origin.parse(token_url).canonical
                expected[operation_id] = nil if expected.key?(operation_id) && expected[operation_id] != origin
                expected[operation_id] ||= origin
              rescue URI::InvalidURIError, Transport::Invalid
                expected[operation_id] = nil
              end
            end.sort.to_h
        end

        # Authorization is security-sensitive executable data. The analyzer's
        # per-operation selection is retained in metadata as the canonical plan;
        # an optimizer or in-memory caller may not weaken the copy attached to an
        # HTTP instruction before emission.
        def verify_authorization_plan(program, bag)
          mappings = read(program.metadata, :mappings)
          return unless mappings.is_a?(Hash)

          plan = read(mappings, :auth_plan)
          unless plan.nil? || plan.is_a?(Hash)
            return bag.add(
              "MIR-AUTH-001", :fatal,
              "MIR authorization metadata must be an object",
              details: { actual_type: plan.class.name }
            )
          end

          http_requests(program).each do |instruction|
            operation_id = read(instruction.arguments, :operation_id).to_s
            actual = read(instruction.arguments, :authorization)
            expected = expected_authorization(plan, operation_id)
            next if !operation_id.empty? && actual == expected

            bag.add(
              "MIR-AUTH-001", :fatal,
              "MIR HTTP authorization for #{operation_id.empty? ? '(missing operation id)' : operation_id} " \
                "does not match the analyzed per-operation plan",
              details: {
                operation_id: operation_id,
                expected_schemes: authorization_scheme_names(expected),
                actual_schemes: authorization_scheme_names(actual)
              }
            )
          end
        end

        # Bind the executable request identity and response classification back
        # to the immutable HIR snapshot. Otherwise an optimizer could change the
        # endpoint or reinterpret a documented rejection as success while the
        # outer Compilation and its safety report remain unchanged.
        def verify_http_contracts(program, bag)
          operations = read(program.metadata, :operations)
          mappings = read(program.metadata, :mappings)
          return if operations.nil? && mappings.nil? # Hand-built verifier fixtures.

          unless operations.is_a?(Array) && mappings.is_a?(Hash)
            return bag.add(
              "MIR-HTTP-001", :fatal,
              "MIR HTTP verification requires canonical operations and mappings metadata"
            )
          end

          indexed = operations.each_with_object({}) do |operation, result|
            operation_id = hir_operation_value(operation, :id).to_s
            result[operation_id] = operation unless operation_id.empty?
          end
          program.procedures.each do |procedure|
            definitions = procedure.instructions.to_h { |instruction| [instruction.result.to_s, instruction] }
            procedure.instructions.select { |instruction| instruction.opcode == :http_request }.each do |request|
              operation_id = read(request.arguments, :operation_id).to_s
              operation = indexed[operation_id]
              mismatches = if operation
                             http_contract_mismatches(request, operation, mappings) +
                               status_request_body_mismatches(request, operation, mappings, definitions) +
                               configuration_parameter_mismatches(request, mappings)
                           else
                             [:operation_id]
                           end
              next if mismatches.empty?

              bag.add(
                "MIR-HTTP-001", :fatal,
                "MIR HTTP request #{operation_id.empty? ? '(missing operation id)' : operation_id} " \
                  "diverges from analyzed operation metadata",
                details: { operation_id: operation_id, divergent_fields: mismatches.map(&:to_s).uniq.sort }
              )
            end
          end
        end

        # A request parameter the program reads from configuration has to name
        # the variable the recorded decision named. A source edited after
        # lowering - a different variable, or a header nobody answered for -
        # would make the generated service send an account constant the
        # operator never agreed to, so it is a rejected program rather than an
        # optimized one.
        def configuration_parameter_mismatches(request, mappings)
          recorded = read(mappings, :parameters)
          recorded = {} unless recorded.is_a?(Hash)
          Domain::SemanticFieldClassifier::CONFIGURATION_PARAMETER_ARGUMENTS.filter_map do |argument, location|
            bound = read(request.arguments, argument)
            next unless bound.is_a?(Hash)

            scoped = read(recorded, location)
            divergent = bound.any? do |name, source|
              text = source.to_s
              text.start_with?(Domain::SemanticFieldClassifier::CONFIGURATION) &&
                read(scoped, name.to_s).to_s != text
            end
            argument if divergent
          end
        end

        def status_request_body_mismatches(request, operation, mappings, definitions)
          return [] unless hir_operation_value(operation, :role).to_sym == :status

          canonical = read(mappings, :status_request_fields)
          canonical = {} unless canonical.is_a?(Hash)
          expected = canonical.to_h do |field, source|
            value = source.to_s == "operation.provider_operation_id" ? "%provider_id" : "TODO(#{field})"
            [field.to_s, value]
          end
          body = read(request.arguments, :body)
          return body.nil? ? [] : [:body] if expected.empty?

          object = definitions[body.to_s]
          actual = read(object.arguments, :fields) if object&.opcode == :object
          actual == expected ? [] : [:body]
        end

        def http_contract_mismatches(request, operation, mappings)
          responses = hir_operation_value(operation, :responses)
          return [:responses] unless responses.is_a?(Hash)

          expected_statuses = responses.keys.map(&:to_s)
          operation_id = hir_operation_value(operation, :id).to_s
          expected_actions = expected_statuses.to_h do |status|
            [status, expected_response_action(mappings, operation_id, status)]
          end
          expected_successes = expected_statuses.select do |status|
            status.match?(/\A2\d\d\z/) || expected_actions[status] == "idempotent_success"
          end
          expected = {
            operation_id: operation_id,
            role: hir_operation_value(operation, :role),
            method: hir_operation_value(operation, :method).to_s,
            path: hir_operation_value(operation, :path).to_s,
            response_statuses: expected_statuses,
            success_statuses: expected_successes,
            response_actions: expected_actions
          }
          expected.filter_map { |field, value| field unless read(request.arguments, field) == value }
        end

        def expected_response_action(mappings, operation_id, status)
          scoped = read(mappings, :operation_errors)
          operation_mapping = read(scoped, operation_id) if scoped.is_a?(Hash)
          read(operation_mapping, status) || read(read(mappings, :errors), status) || "success"
        end

        def hir_operation_value(operation, key)
          return read(operation, key) if operation.is_a?(Hash)
          return operation.public_send(key) if operation.is_a?(Domain::HIR::Operation)

          nil
        end

        def http_requests(program)
          program.procedures.flat_map(&:instructions).select { |instruction| instruction.opcode == :http_request }
        end

        def verify_status_mapping_contract(program, bag)
          mappings = read(program.metadata, :mappings)
          return unless mappings.is_a?(Hash)

          expected = read(mappings, :statuses)
          return unless expected.is_a?(Hash)

          program.procedures.each do |procedure|
            procedure.instructions.select { |instruction| instruction.opcode == :map_status }.each do |instruction|
              next if read(instruction.arguments, :table) == expected

              bag.add(
                "MIR-STATUS-001", :fatal,
                "#{procedure.name}: executable status mapping diverges from analyzed metadata",
                details: { procedure: procedure.name, result: instruction.result }
              )
            end
          end
        end

        def verify_money_mapping_contract(program, bag)
          mappings = read(program.metadata, :mappings)
          return unless mappings.is_a?(Hash)

          mapping = read(mappings, :money)
          return unless mapping.is_a?(Hash)

          procedure = program.procedure(:create_request)
          return unless executable_create_request?(procedure)

          conversions = Array(procedure&.instructions).select do |instruction|
            MONEY_CONVERSIONS.include?(instruction.opcode)
          end
          unless canonical_currency_exponents?(mapping, conversions)
            return bag.add(
              "MIR-MONEY-002", :fatal,
              "create_request currency exponent table diverges from the reviewed currency registry",
              details: { provider: program.provider_name }
            )
          end
          expected_opcode = expected_money_opcode(mapping)
          expected_opcode = nil unless request_money_mapping?(mappings)
          if expected_opcode.nil?
            return if conversions.empty?
          elsif conversions.one? && conversions.first.opcode == expected_opcode &&
              money_static_arguments(conversions.first.arguments) == expected_money_arguments(mapping, expected_opcode) &&
              money_output_matches_mapping?(conversions.first, mapping)
            return
          end

          bag.add(
            "MIR-MONEY-002", :fatal,
            "create_request executable money encoding diverges from analyzed metadata",
            details: {
              expected_opcode: expected_opcode&.to_s,
              actual_opcodes: conversions.map { |instruction| instruction.opcode.to_s }
            }
          )
        end

        def request_money_mapping?(mappings)
          fields = read(mappings, :fields)
          fields.is_a?(Hash) && fields.values.any? do |source|
            source.to_s == Domain::SemanticFieldClassifier::AMOUNT
          end
        end

        def executable_create_request?(procedure)
          Array(procedure&.instructions).any? do |instruction|
            instruction.opcode == :http_request && read(instruction.arguments, :role)&.to_sym == :create
          end
        end

        def canonical_currency_exponents?(mapping, conversions)
          expected = Money::CurrencyRegistry.new.table(overrides: read(mapping, :recorded_exponents))
          conversions.all? { |instruction| read(instruction.arguments, :currency_exponents) == expected }
        end

        def expected_money_opcode(mapping)
          provider_representation = read(mapping, :provider_representation)&.to_sym
          provider_scale = read(mapping, :provider_scale)&.to_sym
          platform_representation = read(mapping, :platform_representation)&.to_sym
          fields = read(mapping, :object_fields)
          dynamic = read(mapping, :dynamic) == true
          factor = read(mapping, :factor)

          return :money_object if provider_representation == :object && fields.is_a?(Hash)
          return :scale_currency if provider_scale == :dynamic && provider_representation == :integer
          return :scale if factor && factor.to_i != 1
          return :round_integer if provider_representation == :integer && platform_representation == :decimal
          return :format_decimal if provider_representation == :decimal_string
          return :preserve_decimal if provider_representation == :decimal
          return :money_object if dynamic

          nil
        end

        def expected_money_arguments(mapping, opcode)
          base = {
            currency: "operation.currency",
            allowed_currencies: read(mapping, :allowed_currencies),
            format_unresolved: read(mapping, :format_unresolved),
            exact: true,
            input: "%amount"
          }
          case opcode
          when :scale
            base[:factor] = read(mapping, :factor)
          when :format_decimal
            base[:decimal_places] = read(mapping, :decimal_places)
          when :money_object
            fields = read(mapping, :object_fields) || {
              "value" => "value", "currency" => "currency", "exponent" => "exponent"
            }
            representation = (read(mapping, :amount_representation) || :integer_scaled).to_sym
            base.merge!(
              fields: fields,
              amount_representation: representation,
              decimal_places: read(mapping, :decimal_places),
              exponent: money_exponent_source(fields, representation),
              default_exponent: read(mapping, :default_exponent),
              default_currency: read(mapping, :default_currency)
            )
          end
          base.compact
        end

        def money_static_arguments(arguments)
          arguments.reject { |key, _value| key.to_sym == :currency_exponents }
        end

        def money_exponent_source(fields, representation)
          return "operation.currency" if fields.key?("exponent") || representation == :integer_minor

          nil
        end

        def money_output_matches_mapping?(instruction, mapping)
          type = instruction.type
          type.is_a?(Domain::Types::Money) &&
            type.scale == read(mapping, :provider_scale)&.to_sym &&
            type.representation == read(mapping, :provider_representation)&.to_sym
        end

        def verify_callback_transition_profile(program, bag)
          contract = read(program.metadata, :target_contract)
          return if contract.nil?
          unless contract.is_a?(Hash)
            return bag.add("MIR-CALLBACK-001", :fatal, "MIR target contract must be an object")
          end

          transition_contract = read(contract, :callback_transition)
          transition_contract = {} unless transition_contract.is_a?(Hash)
          expected_method = (read(transition_contract, :method) || Domain::TargetProfile::DEFAULT_CALLBACK_TRANSITION_METHOD).to_s
          expected_guarantees = Array(read(transition_contract, :guarantees)).map(&:to_s).sort
          callback = program.procedure(:process_callback)
          transitions = Array(callback&.instructions).select do |instruction|
            instruction.opcode == :atomic_transition
          end
          return if transitions.empty?

          transition = transitions.one? ? transitions.first : nil
          actual_method = read(transition&.arguments, :method).to_s
          actual_guarantees = Array(read(transition&.arguments, :guarantees)).map(&:to_s)
          return if actual_method == expected_method && actual_guarantees == expected_guarantees

          bag.add(
            "MIR-CALLBACK-001", :fatal,
            "process_callback transition hook diverges from the target profile",
            details: {
              expected_method: expected_method,
              actual_method: actual_method,
              expected_guarantees: expected_guarantees,
              actual_guarantees: actual_guarantees
            }
          )
        end

        def expected_authorization(plan, operation_id)
          return nil if plan.nil?

          operations = read(plan, :operations)
          selected = read(operations, operation_id) if operations.is_a?(Hash)
          selected || plan
        end

        def authorization_scheme_names(value)
          Array(read(value, :schemes)).filter_map do |scheme|
            read(scheme, :name).to_s unless read(scheme, :name).to_s.empty?
          end.sort
        end

        def read(value, key)
          return unless value.is_a?(Hash)

          value.key?(key) ? value[key] : value[key.to_s]
        end
      end
    end
  end
end
