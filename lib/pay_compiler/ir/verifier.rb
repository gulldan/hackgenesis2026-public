# frozen_string_literal: true

require "bigdecimal"
require_relative "verifier/metadata_contract"

module PayCompiler
  module IR
    # Structural and type verification of a lowered program.
    #
    # The verifier is the contract every optimization pass has to honour: it
    # runs on the lowered MIR and again on the optimized MIR, and a pass that
    # cannot keep it happy is a compiler bug, not a faster program. It checks
    #
    #   * definition before use, and no dangling reference after a pass deleted
    #     an instruction (`%response.status` counts as a use of `%response`);
    #   * single assignment - a value is defined exactly once;
    #   * payment type discipline - Money keeps its currency across a unit
    #     conversion, comparison operands are the same type, and nothing but a
    #     declared conversion opcode may change a Money, Id or Status type;
    #   * every procedure ends in a known terminator;
    #   * every HTTP status declared by the specification reaches a switch arm,
    #     and every switch keeps its `_` fallback.
    class Verifier
      include MetadataContract

      Result = Data.define(:diagnostics) do
        def success?
          diagnostics.none?(&:error?)
        end
      end

      REQUIRED_PROCEDURES = %i[check_conditions create_request process_callback fetch_status].freeze
      TERMINATOR_OPCODES = %i[return switch].freeze
      DEFAULT_SWITCH_ARM = "_"
      MONEY_CONVERSIONS = %i[scale scale_currency round_integer format_decimal preserve_decimal money_object].freeze
      MONEY_OBJECT_ROLES = %w[value currency exponent].freeze
      REQUIRED_MONEY_OBJECT_ROLES = %w[value currency].freeze
      AMOUNT_REPRESENTATIONS = %i[integer_scaled integer_minor integer_major decimal_string decimal].freeze
      RESPONSE_PATH_KEYS = %i[status provider_id platform_id amount currency].freeze
      RESPONSE_IDENTIFIER_KEYS = %i[provider_id platform_id].freeze
      RESPONSE_IDENTIFIER_TYPES = %w[string integer].freeze
      RESPONSE_PATH_ROLES = %i[create status follow_up].freeze
      CALLBACK_AUDIT_KEYS = %i[
        delivery_id event_id event event_timestamp body_bytes body_sha256 signature inbound_auth
      ].freeze
      HMAC_SIGNATURE_ENCODINGS = %w[hex_lower hex_upper base64 base64url].freeze
      INBOUND_AUTH_SCHEMES = %w[basic bearer api_key].freeze
      # An identifier family has no permitted conversion opcode at all.
      TYPE_CONVERSIONS = { money: MONEY_CONVERSIONS, status: %i[map_status] }.freeze
      COMPARISONS = %i[compare_gte compare_gt compare_lte compare_lt compare_eq compare_ne].freeze

      def call(program)
        bag = Diagnostics::Bag.new
        verify_procedure_set(program, bag)
        verify_transport_plan(program, bag)
        verify_http_contracts(program, bag)
        verify_authorization_plan(program, bag)
        verify_status_mapping_contract(program, bag)
        verify_money_mapping_contract(program, bag)
        verify_callback_transition_profile(program, bag)
        program.procedures.each { |procedure| verify_procedure(procedure, bag) }
        Result.new(diagnostics: bag.to_a)
      end

      private

      def verify_procedure_set(program, bag)
        present = program.procedures.map(&:name)
        (REQUIRED_PROCEDURES - present).each do |missing|
          bag.add("MIR-TYPE-001", :fatal, "MIR is missing required procedure #{missing}")
        end
        duplicated = present.tally.select { |_name, count| count > 1 }.keys.sort
        duplicated.each do |name|
          bag.add("MIR-TYPE-001", :fatal, "MIR declares procedure #{name} more than once")
        end
      end

      def verify_procedure(procedure, bag)
        definitions = {}
        procedure.instructions.each do |instruction|
          instruction.references.each do |reference|
            next if definitions.key?(base(reference))

            bag.add(
              "MIR-TYPE-001", :fatal,
              "#{procedure.name}: #{instruction.opcode} uses undefined value #{reference}",
              details: { procedure: procedure.name, opcode: instruction.opcode, reference: reference }
            )
          end

          if instruction.result
            if definitions.key?(instruction.result)
              bag.add("MIR-TYPE-001", :fatal, "#{procedure.name}: value #{instruction.result} is defined more than once")
            end
            definitions[instruction.result] = instruction
          end
          verify_instruction_type(procedure, instruction, definitions, bag)
          verify_no_implicit_conversion(procedure, instruction, definitions, bag)
        end

        verify_callback_contract(procedure, definitions, bag) if procedure.name == :process_callback
        verify_terminator(procedure, definitions, bag)
        verify_http_coverage(procedure, bag)
      end

      def verify_terminator(procedure, definitions, bag)
        terminator = procedure.terminator
        unless terminator && TERMINATOR_OPCODES.include?(terminator.opcode)
          return bag.add(
            "MIR-TERM-001", :fatal,
            "#{procedure.name}: procedure does not end in a known terminator (#{terminator&.opcode.inspect})",
            details: { procedure: procedure.name, expected: TERMINATOR_OPCODES.map(&:to_s) }
          )
        end

        terminator.references.each do |reference|
          next if definitions.key?(base(reference))

          bag.add(
            "MIR-TERM-001", :fatal,
            "#{procedure.name}: terminator uses undefined value #{reference}",
            details: { procedure: procedure.name, reference: reference }
          )
        end

        return unless terminator.opcode == :switch
        return if terminator.targets.keys.map(&:to_s).include?(DEFAULT_SWITCH_ARM)

        bag.add(
          "MIR-COVERAGE-002", :fatal,
          "#{procedure.name}: switch has no #{DEFAULT_SWITCH_ARM} fallback arm",
          details: { procedure: procedure.name, covered: terminator.targets.keys.map(&:to_s) }
        )
      end

      def verify_instruction_type(procedure, instruction, definitions, bag)
        case instruction.opcode
        when *MONEY_CONVERSIONS
          verify_money_conversion(procedure, instruction, definitions, bag)
        when :guard_final_snapshot
          args = instruction.arguments
          # The path is a target-profile binding, so the verifier checks its
          # shape rather than one profile's spelling of it. A guard with no
          # terminal status could never fire and must not be lowered at all.
          valid = args[:path].is_a?(String) && args[:path].start_with?("operation.") &&
            args[:final_statuses].is_a?(Array) && !args[:final_statuses].empty? &&
            args[:final_statuses].all? { |status| status.is_a?(String) && !status.empty? } &&
            %w[before_request before_result].include?(args[:phase]) && instruction.effects.include?(:control)
          type_error(procedure, instruction, "invalid poll snapshot finality contract", bag) unless valid
        when :map_status
          input = definitions[base_definition_key(instruction.arguments[:input])]
          return if input&.type.is_a?(Domain::Types::Status) && instruction.type.is_a?(Domain::Types::Status)

          type_error(procedure, instruction, "map_status requires Status input and output", bag)
        when :derive_status
          verify_status_derivation(procedure, instruction, definitions, bag)
        when :byte_size
          verify_byte_size(procedure, instruction, bag)
        when :assert_event_status_agreement
          verify_event_status_agreement(procedure, instruction, definitions, bag)
        when :guard
          predicate = definitions[base_definition_key(instruction.arguments[:predicate])]
          return if predicate.nil? || predicate.type == Domain::Types::BOOLEAN

          type_error(procedure, instruction, "guard predicate #{instruction.arguments[:predicate]} is #{predicate.type}, not Boolean", bag)
        when *COMPARISONS
          left = definitions[base_definition_key(instruction.arguments[:left])]
          right = definitions[base_definition_key(instruction.arguments[:right])]
          return unless left && right
          return if left.type == right.type

          type_error(procedure, instruction, "comparison operands have different types: #{left.type} and #{right.type}", bag)
        end
      end

      def verify_byte_size(procedure, instruction, bag)
        input = instruction.arguments[:input]
        return if input.is_a?(String) && !input.empty? && instruction.type == Domain::Types::INTEGER

        type_error(procedure, instruction, "byte_size requires a byte-string input and Integer output", bag)
      end

      def verify_event_status_agreement(procedure, instruction, definitions, bag)
        event = definitions[base_definition_key(instruction.arguments[:event])]
        status = definitions[base_definition_key(instruction.arguments[:status])]
        allowed = instruction.arguments[:allowed_events]
        table = instruction.arguments[:table]
        valid_event = event&.type.is_a?(Domain::Types::Scalar) && event.type.name == :event
        valid_status = status&.type.is_a?(Domain::Types::Status)
        valid_allowed = allowed.is_a?(Array) && !allowed.empty? &&
          allowed.all? { |value| value.is_a?(String) && !value.empty? } && allowed.uniq == allowed
        valid_table = table.is_a?(Hash) && !table.empty? && table.all? do |event_name, status_name|
          event_name.is_a?(String) && !event_name.empty? && status_name.is_a?(String) && !status_name.empty?
        end
        valid_mapping = valid_allowed && valid_table && allowed.sort == table.keys.sort
        valid_mapping &&= (table.values - status.type.values.map(&:to_s)).empty? if valid_status && valid_table
        valid_result = instruction.type == Domain::Types::RESULT && %i[control raises].all? do |effect|
          instruction.effects.include?(effect)
        end
        return if valid_event && valid_status && valid_mapping && valid_result

        type_error(
          procedure, instruction,
          "assert_event_status_agreement requires an explicit closed event-to-status table bounded by its Status input",
          bag
        )
      end

      def verify_callback_contract(procedure, definitions, bag)
        transitions = procedure.instructions.select { |instruction| instruction.opcode == :atomic_transition }
        return if transitions.empty?

        unless transitions.one?
          return type_error(
            procedure, transitions.first,
            "process_callback must contain exactly one atomic_transition",
            bag
          )
        end

        transition = transitions.first
        verify_callback_audit(procedure, transition, definitions, bag)
        verify_callback_signature(procedure, transition, bag)
        verify_callback_inbound_auth(procedure, transition, bag)
        verify_callback_agreement_presence(procedure, definitions, bag)
      end

      # Transport credentials on the inbound callback prove the sender holds a
      # shared secret. The audit the platform stores must name exactly the
      # credentials the procedure actually compares, or the receipt claims an
      # authentication that never ran.
      def verify_callback_inbound_auth(procedure, transition, bag)
        lowered = procedure.instructions
          .select { |instruction| instruction.opcode == :verify_inbound_auth }
          .map { |instruction| inbound_auth_contract(instruction) }
        headers = lowered.map { |entry| entry&.fetch(:header)&.downcase }
        valid = lowered.all? && headers.uniq.length == headers.length &&
          transition.arguments.dig(:audit, :inbound_auth) == (lowered.empty? ? nil : lowered)
        return if valid

        type_error(
          procedure, transition,
          "callback inbound authentication audit must exactly match the lowered verify_inbound_auth contracts",
          bag
        )
      end

      def inbound_auth_contract(instruction)
        arguments = instruction.arguments
        scheme = arguments[:scheme].to_s
        header = arguments[:header_name]
        return nil unless INBOUND_AUTH_SCHEMES.include?(scheme)
        return nil unless header.is_a?(String) && !header.empty?
        return nil unless arguments[:header] == "payload.headers[#{header.inspect}]"
        return nil unless (%i[crypto raises] - instruction.effects).empty?

        { scheme: scheme, header: header }
      end

      def verify_callback_audit(procedure, transition, definitions, bag)
        audit = transition.arguments[:audit]
        valid_shape = audit.is_a?(Hash) && %i[delivery_id body_bytes body_sha256].all? { |key| audit.key?(key) }
        valid_shape &&= (audit.keys - CALLBACK_AUDIT_KEYS).empty? && !audit.key?(:raw_body)
        body_size = definitions[base_definition_key(audit[:body_bytes])] if audit.is_a?(Hash)
        body_digest = definitions[base_definition_key(audit[:body_sha256])] if audit.is_a?(Hash)
        valid_size = body_size&.opcode == :byte_size && body_size.type == Domain::Types::INTEGER &&
          body_size.arguments[:input] == "payload.raw_body"
        valid_digest = body_digest&.opcode == :digest && body_digest.arguments[:algorithm].to_s == "sha256" &&
          body_digest.arguments[:input] == "payload.raw_body"
        return if valid_shape && valid_size && valid_digest

        type_error(
          procedure, transition,
          "atomic_transition audit must contain MIR-derived body_bytes/body_sha256 and must not retain raw_body",
          bag
        )
      end

      def verify_callback_signature(procedure, transition, bag)
        verifications = procedure.instructions.select { |instruction| instruction.opcode == :verify_signature }
        audit_signature = transition.arguments.dig(:audit, :signature)
        valid = if verifications.empty?
                  audit_signature.nil?
                elsif verifications.one?
                  signature_contract_valid?(verifications.first, audit_signature)
                else
                  false
                end
        return if valid

        type_error(
          procedure, transition,
          "callback signature audit must exactly match one executable verify_signature contract",
          bag
        )
      end

      def signature_contract_valid?(verification, audit_signature)
        arguments = verification.arguments
        algorithm = arguments[:algorithm].to_s
        encoding = arguments[:encoding].to_s
        header_name = arguments[:header_name]
        material = arguments[:material].to_s
        unresolved = [algorithm, encoding, material].include?("unresolved")
        valid_algorithm = if unresolved
                            %w[unresolved hmac-sha256].include?(algorithm) &&
                              (HMAC_SIGNATURE_ENCODINGS + ["unresolved"]).include?(encoding)
                          elsif algorithm == "hmac-sha256"
                            HMAC_SIGNATURE_ENCODINGS.include?(encoding)
                          else
                            algorithm == "jws-rs256" && encoding == "jws_compact"
                          end
        valid_material = %w[raw_body timestamp.raw_body unresolved].include?(material)
        valid_material &&= %w[hmac-sha256 unresolved].include?(algorithm) if material == "timestamp.raw_body"
        tolerance = arguments[:tolerance]
        valid_tolerance = if unresolved
                            true
                          elsif material == "timestamp.raw_body"
                            algorithm == "hmac-sha256" && tolerance.is_a?(Integer) && tolerance.positive?
                          else
                            tolerance.nil?
                          end
        valid_header = header_name.is_a?(String) && !header_name.empty? &&
          arguments[:header] == "payload.headers[#{header_name.inspect}]"
        valid_audit = audit_signature.is_a?(Hash) &&
          audit_signature == { header: header_name, algorithm: algorithm, encoding: encoding }
        valid_algorithm && valid_material && valid_tolerance && valid_header && valid_audit &&
          arguments[:body] == "payload.raw_body" && verification.type == Domain::Types::BOOLEAN &&
          %i[crypto raises].all? { |effect| verification.effects.include?(effect) }
      end

      def verify_callback_agreement_presence(procedure, definitions, bag)
        event = definitions["%provider_event"]
        status = definitions["%provider_status"]
        return unless event && status&.opcode == :extract

        assertions = procedure.instructions.select { |instruction| instruction.opcode == :assert_event_status_agreement }
        return if assertions.one?

        type_error(
          procedure, status,
          "callbacks carrying both event and status require exactly one explicit event/status agreement contract",
          bag
        )
      end

      def verify_status_derivation(procedure, instruction, definitions, bag)
        input = definitions[base_definition_key(instruction.arguments[:input])]
        table = instruction.arguments[:table]
        output = instruction.type
        valid_input = input&.type.is_a?(Domain::Types::Scalar) && input.type.name == :event
        valid_table = table.is_a?(Hash) && !table.empty? && table.all? do |event, status|
          !event.to_s.empty? && !status.to_s.empty?
        end
        valid_output = output.is_a?(Domain::Types::Status)
        valid_values = valid_output && valid_table && (table.values.map(&:to_s) - output.values.map(&:to_s)).empty?
        return if valid_input && valid_table && valid_values

        type_error(
          procedure, instruction,
          "derive_status requires an Event input and a non-empty event table bounded by its Status output",
          bag
        )
      end

      def verify_money_conversion(procedure, instruction, definitions, bag)
        input = definitions[base_definition_key(instruction.arguments[:input])]
        unless input&.type.is_a?(Domain::Types::Money)
          return type_error(procedure, instruction, "money transform requires Money input", bag)
        end
        unless instruction.type.is_a?(Domain::Types::Money)
          return type_error(procedure, instruction, "money transform must produce Money, got #{instruction.type}", bag)
        end
        unless input.type.currency == instruction.type.currency
          return bag.add(
            "MIR-TYPE-002", :fatal,
            "#{procedure.name}: #{instruction.opcode} changes currency from #{input.type.currency} to #{instruction.type.currency}",
            details: { procedure: procedure.name, opcode: instruction.opcode, result: instruction.result }
          )
        end

        verify_allowed_money_currencies(procedure, instruction, bag)
        verify_money_encoding(procedure, instruction, bag)
      end

      def verify_allowed_money_currencies(procedure, instruction, bag)
        raw = Array(instruction.arguments[:allowed_currencies])
        allowed = raw.map(&:to_s)
        canonical = allowed.all? { |currency| currency.match?(/\A[A-Z]{3}\z/) } && allowed.uniq == allowed
        unless canonical
          return bag.add(
            "MIR-TYPE-002", :fatal,
            "#{procedure.name}: provider currency allowlist must contain unique uppercase three-letter codes",
            details: { procedure: procedure.name, opcode: instruction.opcode, allowed_currencies: allowed }
          )
        end
        return if allowed.empty? || allowed.include?(instruction.type.currency.to_s.upcase)

        # The nominal currency comes from the target profile, which names the
        # platform's usual currency; the operation carries its own at run time,
        # and the generated check_conditions already refuses one the provider
        # does not accept. Report the mismatch, do not call the program broken.
        bag.add(
          "MONEY-CURRENCY-001", :warning,
          "#{procedure.name}: provider accepts #{allowed.join(', ')}, which excludes the profile's #{instruction.type.currency}",
          details: {
            procedure: procedure.name,
            opcode: instruction.opcode,
            result: instruction.result,
            nominal_currency: instruction.type.currency,
            allowed_currencies: allowed
          }
        )
      end

      # A money conversion has to state the whole wire encoding, because the
      # backend reads it off the instruction and has nowhere else to look. A
      # `money_object` without field names, or a decimal string without a
      # width, is an instruction the backend can only complete by guessing.
      def verify_money_encoding(procedure, instruction, bag)
        arguments = instruction.arguments
        verify_exact_money_contract(procedure, instruction, arguments, bag)
        case instruction.opcode
        when :scale
          factor = decimal_operand(arguments[:factor])
          money_encoding_gap(procedure, instruction, "scale states no finite positive factor", bag) unless factor&.positive?
        when :scale_currency
          money_encoding_gap(procedure, instruction, "scale_currency states no currency exponent table", bag) unless currency_exponent_encoding?(arguments)
        when :format_decimal
          places = arguments[:decimal_places]
          unless (places.nil? && currency_exponent_encoding?(arguments)) || bounded_exponent?(places)
            money_encoding_gap(procedure, instruction, "format_decimal states neither bounded decimal_places nor a currency exponent table", bag)
          end
        when :money_object
          verify_money_object(procedure, instruction, arguments, bag)
        end
      end

      def verify_exact_money_contract(procedure, instruction, arguments, bag)
        money_encoding_gap(procedure, instruction, "money encoding is not marked exact", bag) unless arguments[:exact] == true
        unless arguments[:currency].is_a?(String) && !arguments[:currency].empty?
          money_encoding_gap(procedure, instruction, "money encoding states no currency source", bag)
        end
        unless valid_currency_exponent_table?(arguments[:currency_exponents], instruction.type.currency)
          money_encoding_gap(
            procedure, instruction,
            "money encoding has no canonical exponent for nominal Money<#{instruction.type.currency},...>", bag
          )
        end
      end

      def verify_money_object(procedure, instruction, arguments, bag)
        fields = arguments[:fields]
        unless fields.is_a?(Hash) && REQUIRED_MONEY_OBJECT_ROLES.all? { |role| fields.key?(role) }
          return type_error(procedure, instruction, "money_object states no value/currency field names", bag)
        end

        unknown = fields.keys.map(&:to_s) - MONEY_OBJECT_ROLES
        unless unknown.empty?
          return type_error(procedure, instruction, "money_object names unknown object roles: #{unknown.sort.join(', ')}", bag)
        end

        representation = arguments[:amount_representation]
        unless AMOUNT_REPRESENTATIONS.include?(representation)
          return type_error(procedure, instruction, "money_object states an unknown amount representation #{representation.inspect}", bag)
        end

        places = arguments[:decimal_places]
        if representation == :decimal_string &&
            !((places.nil? && currency_exponent_encoding?(arguments)) || bounded_exponent?(places))
          money_encoding_gap(procedure, instruction, "money_object carries a decimal string without a bounded width source", bag)
        end
        return unless scaled_money_object?(fields, representation)
        return unless arguments[:exponent].nil? && arguments[:default_exponent].nil?

        money_encoding_gap(procedure, instruction, "money_object states neither an exponent source nor a declared exponent", bag)
      end

      def scaled_money_object?(fields, representation)
        fields.key?("exponent") || %i[integer_scaled integer_minor].include?(representation)
      end

      def currency_exponent_encoding?(arguments)
        arguments[:currency].is_a?(String) && !arguments[:currency].empty? &&
          valid_currency_exponent_table?(arguments[:currency_exponents])
      end

      def valid_currency_exponent_table?(table, nominal_currency = nil)
        return false unless table.is_a?(Hash) && !table.empty?

        valid = table.all? do |currency, exponent|
          currency.is_a?(String) && currency.match?(/\A[A-Z]{3}\z/) && bounded_exponent?(exponent)
        end
        valid && (nominal_currency.nil? || table.key?(nominal_currency.to_s))
      end

      def bounded_exponent?(value)
        value.is_a?(Integer) && value.between?(0, 9)
      end

      def decimal_operand(value)
        decimal = BigDecimal(value.to_s)
        decimal if decimal.finite?
      rescue ArgumentError, TypeError
        nil
      end

      def money_encoding_gap(procedure, instruction, message, bag)
        bag.add(
          "MIR-MONEY-001", :fatal,
          "#{procedure.name}: #{message}",
          details: { procedure: procedure.name, opcode: instruction.opcode, result: instruction.result }
        )
      end

      # Money, Id and Status are nominal payment types: only a declared
      # conversion opcode may produce one from an operand of a different type of
      # the same family. Anything else is an implicit coercion.
      def verify_no_implicit_conversion(procedure, instruction, definitions, bag)
        family = type_family(instruction.type)
        return unless family
        return if TYPE_CONVERSIONS.fetch(family, []).include?(instruction.opcode)

        instruction.references.each do |reference|
          operand = definitions[base(reference)]
          next unless operand
          next unless type_family(operand.type) == family
          next if operand.type == instruction.type

          bag.add(
            "MIR-TYPE-002", :fatal,
            "#{procedure.name}: #{instruction.opcode} implicitly converts #{operand.type} to #{instruction.type}",
            details: { procedure: procedure.name, opcode: instruction.opcode, result: instruction.result, operand: reference }
          )
        end
      end

      def verify_http_coverage(procedure, bag)
        requests = procedure.instructions.select { |instruction| instruction.opcode == :http_request }
        return if requests.empty?

        requests.each { |request| verify_response_paths(procedure, request, bag) }
        unless procedure.terminator.opcode == :switch
          return bag.add(
            "MIR-COVERAGE-001", :fatal,
            "#{procedure.name}: an HTTP response must be dispatched by a switch terminator",
            details: { procedure: procedure.name, terminator: procedure.terminator.opcode.to_s }
          )
        end

        requests[0...-1].each { |request| verify_intermediate_http_coverage(procedure, request, bag) }
        requests.each_cons(2) { |previous, request| verify_http_sequence(procedure, previous, request, bag) }
        requests.each { |request| verify_transport_ambiguity_policy(procedure, request, bag) } if procedure.name == :create_request

        http = requests.last
        switched = base_definition_key(procedure.terminator.arguments[:value])
        unless switched == http.result
          bag.add(
            "MIR-COVERAGE-001", :fatal,
            "#{procedure.name}: switch dispatches #{switched.inspect}, not the final HTTP response #{http.result}",
            details: { procedure: procedure.name, expected: http.result, actual: switched }
          )
        end

        declared = Array(http.arguments[:response_statuses]).map(&:to_s)
        covered = procedure.terminator.targets.keys.map(&:to_s)
        missing = declared - covered
        return if missing.empty?

        bag.add(
          "MIR-COVERAGE-001", :fatal,
          "#{procedure.name}: response statuses are not handled: #{missing.join(', ')}",
          details: { declared: declared, covered: covered }
        )
      end

      def verify_response_paths(procedure, request, bag)
        return unless RESPONSE_PATH_ROLES.include?(request.arguments[:role]&.to_sym)

        paths = request.arguments[:response_paths]
        valid = paths.is_a?(Hash) && RESPONSE_PATH_KEYS.all? { |key| paths.key?(key) }
        if valid
          role = request.arguments[:role]&.to_sym
          status_path = paths[:status]
          status_default = request.arguments[:response_status_default]
          status_contract =
            if status_path.nil?
              role == :create && status_default == "in_progress"
            else
              status_path.is_a?(String) && !status_path.empty? && status_default.nil?
            end
          valid &&= status_contract
          valid &&= RESPONSE_PATH_KEYS.drop(1).all? do |key|
            paths[key].nil? || (paths[key].is_a?(String) && !paths[key].empty?)
          end
        end
        if valid
          verify_response_identifier_contract(procedure, request, paths, bag)
          return
        end

        bag.add(
          "MIR-TYPE-001", :fatal,
          "#{procedure.name}: HTTP request #{request.result} has no complete response-path contract",
          details: { procedure: procedure.name, response: request.result, operation_id: request.arguments[:operation_id] }
        )
      end

      def verify_response_identifier_contract(procedure, request, paths, bag)
        role = request.arguments[:role]&.to_sym
        types = request.arguments[:response_identifier_types]
        unless types.is_a?(Hash) && RESPONSE_IDENTIFIER_KEYS.all? { |key| types.key?(key) }
          return bag.add(
            "MIR-RESPONSE-ID-TYPE-001", :fatal,
            "#{procedure.name}: HTTP request #{request.result} has no complete response identifier type contract",
            pointer: response_contract_pointer(request),
            details: { procedure: procedure.name.to_s, operation_id: request.arguments[:operation_id].to_s }
          )
        end

        RESPONSE_IDENTIFIER_KEYS.each do |key|
          path = paths[key]
          type = types[key]
          next if path.nil? && type.nil?
          next if !path.nil? && RESPONSE_IDENTIFIER_TYPES.include?(type)

          bag.add(
            "MIR-RESPONSE-ID-TYPE-001", :fatal,
            "#{procedure.name}: response #{key} at #{path.inspect} has unsupported JSON type #{type.inspect}",
            pointer: response_contract_pointer(request),
            details: {
              procedure: procedure.name.to_s,
              operation_id: request.arguments[:operation_id].to_s,
              role: role.to_s,
              identifier: key.to_s,
              path: path,
              type: type,
              allowed_types: RESPONSE_IDENTIFIER_TYPES
            }
          )
        end
      end

      def response_contract_pointer(request)
        source = request.provenance&.source
        pointer = source&.pointer.to_s
        pointer.empty? ? nil : "#{pointer}/responses"
      end

      def verify_intermediate_http_coverage(procedure, request, bag)
        declared = Array(request.arguments[:response_statuses]).map(&:to_s)
        handled = (request.arguments[:response_actions] || {}).keys.map(&:to_s)
        success = Array(request.arguments[:success_statuses]).map(&:to_s)
        missing = declared - handled
        invalid_success = success - declared
        return if !success.empty? && missing.empty? && invalid_success.empty?

        bag.add(
          "MIR-COVERAGE-001", :fatal,
          "#{procedure.name}: intermediate HTTP response #{request.result} has incomplete handling",
          details: {
            response: request.result,
            declared: declared,
            handled: handled,
            success: success,
            missing: missing,
            invalid_success: invalid_success
          }
        )
      end

      def verify_http_sequence(procedure, previous, request, bag)
        prerequisite = base_definition_key(request.arguments[:prerequisite_response])
        statuses = Array(request.arguments[:prerequisite_success_statuses]).map(&:to_s)
        return if prerequisite == previous.result && !statuses.empty?

        bag.add(
          "MIR-COVERAGE-001", :fatal,
          "#{procedure.name}: HTTP request #{request.result} is not gated by successful #{previous.result}",
          details: { response: request.result, prerequisite: prerequisite, expected: previous.result, success_statuses: statuses }
        )
      end

      def verify_transport_ambiguity_policy(procedure, request, bag)
        policy = request.arguments[:retry_policy].to_s
        outcome = request.arguments[:unknown_outcome]
        action = outcome[:action].to_s if outcome.is_a?(Hash)
        status_operation = outcome[:status_operation_id].to_s if outcome.is_a?(Hash)
        valid = policy == "never" && %w[reconcile manual_review].include?(action)
        valid &&= !status_operation.empty? if action == "reconcile"
        return if valid

        bag.add(
          "MIR-COVERAGE-001", :fatal,
          "#{procedure.name}: money-moving HTTP request #{request.result} does not declare a no-retry unknown-outcome policy",
          details: {
            response: request.result,
            retry_policy: policy,
            unknown_outcome_action: action,
            status_operation_id: status_operation
          }
        )
      end

      def type_family(type)
        case type
        when Domain::Types::Money then :money
        when Domain::Types::Status then :status
        when Domain::Types::Identifier then :identifier
        end
      end

      def base(reference)
        reference.split(".", 2).first
      end

      def base_definition_key(value)
        value.is_a?(String) ? base(value) : value
      end

      def type_error(procedure, instruction, message, bag)
        bag.add(
          "MIR-TYPE-001", :fatal,
          "#{procedure.name}: #{message}",
          details: { procedure: procedure.name, opcode: instruction.opcode, result: instruction.result }
        )
      end
    end
  end
end
