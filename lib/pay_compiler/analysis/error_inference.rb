# frozen_string_literal: true

require_relative "indifferent"
require_relative "document_view"
require_relative "status_vocabulary"

module PayCompiler
  module Analysis
    class ErrorInference
      PROVIDER_IDENTIFIER_FIELDS = %w[
        payout_id payment_id deposit_id transfer_id settlement_id transaction_id
        pspReference psp_reference provider_reference id
      ].freeze
      SCALAR_IDENTIFIER_TYPES = %w[integer string].freeze
      COMPOSITIONS = %w[allOf oneOf anyOf].freeze
      SCHEMA_WALK_BUDGET = 200_000
      # The global table answers for an operation that did not declare the code
      # at all, so it must not carry a meaning only one role can have. A create
      # 409 that returns the original payout is a deduplicated replay; the same
      # 409 anywhere else is a conflict, and reporting a refused cancellation as
      # a duplicate-payment success is the one mistake that turns a failure into
      # a success. Every operation that does declare the code keeps its own
      # answer in the per-operation table.
      ROLE_SPECIFIC_ACTIONS = %w[idempotent_success].freeze
      # Fields a provider spells its machine-readable error code in.
      CODE_FIELDS = /\A(?:code|error_code|reason|decline_reason|failure_reason|error_type)\z/
      # A declared code that names a limit on the amount of THIS operation. The
      # platform contract is that such an operation is refused as a validation
      # failure and never handed to a human, and the code says so no matter
      # which HTTP status the provider chose to carry it. Naming the amount is
      # what keeps `rate_limit_exceeded` out.
      #
      # ponytail: the amount limit is the only meaning read from the code
      # vocabulary; every other declared code stays HTTP-status driven. Widen
      # this only with a specification that proves the new word.
      AMOUNT_LIMIT_CODE = /\A(?=.*amount)(?=.*(?:limit|exceed|max|min|range))/
      # Every other declared code is read by keyword onto the platform action it
      # most plausibly names: best-effort, reported as ERROR-CODE-001, and only
      # ever a fallback behind the per-operation HTTP tables. Order matters -
      # the first pattern that matches decides.
      CODE_ACTIONS = [
        [AMOUNT_LIMIT_CODE, "reject"],
        [/rate_limit|too_many|throttl/, "backoff"],
        [/insufficient|balance|funds|unavailable|timeout|temporar|try_again|busy|maintenance/, "retry_later"],
        [/unauthori[sz]|forbidden|credential|api_key|apikey|permission|signature/, "unauthorized"],
        [/duplicate|conflict|already/, "conflict"],
        [/internal|server_error|unexpected|processing_error/, "reconcile"],
        [/not_found|invalid|validation|malformed|declin|reject|expired|unsupported|missing|mismatch|recipient/, "reject"]
      ].freeze

      Result = Data.define(:global, :operations, :inferred_codes)

      class << self
        # The one code reading the platform contract fixes: a limit on this
        # operation's amount refuses the operation whatever HTTP status carries it.
        def amount_limit_code?(code)
          text = code.to_s
          !text.match?(/\A\d+\z/) && AMOUNT_LIMIT_CODE.match?(StatusVocabulary.canonical(text))
        end
      end

      def initialize(operations:, view:)
        @operations = operations
        @view = view
        status_fields = operations.select { |operation| operation.role == :status }
          .flat_map { |operation| operation.path.scan(/\{([^}]+)\}/).flatten }
        @provider_identifier_fields = (status_fields + PROVIDER_IDENTIFIER_FIELDS).map(&:to_s).uniq.sort.freeze
      end

      def call
        operation_errors = operations.to_h do |operation|
          mapping = operation.responses.sort_by { |status, _response| status.to_s }.each_with_object({}) do |(status, response), actions|
            status_code = status.to_s
            next if status_code.match?(/\A2\d\d\z/)

            actions[status_code] = action_for(operation, status_code, response)
          end
          [operation.id, mapping.freeze]
        end.freeze
        global = operation_errors.each_value.each_with_object({}) do |actions, mapping|
          actions.each do |status, action|
            next if ROLE_SPECIFIC_ACTIONS.include?(action)

            mapping[status] ||= action
          end
        end
        inferred = declared_code_actions
        inferred.each { |code, action| global[code] ||= action }
        Result.new(global: global.freeze, operations: operation_errors, inferred_codes: inferred.freeze)
      end

      private

      attr_reader :operations, :view, :provider_identifier_fields

      # Declared error codes in the exact spelling the provider sends them, each
      # read onto the platform action its keywords name; a code no pattern
      # recognises stays out of the table and falls back to the HTTP status.
      def declared_code_actions
        state = { code_active: {}, code_memo: {}, code_budget: SCHEMA_WALK_BUDGET }
        codes = operations.flat_map do |operation|
          operation.responses.flat_map do |status, response|
            next [] if status.to_s.match?(/\A2\d\d\z/)

            enumerated_codes(response_schema(response), state)
          end
        end
        codes.uniq.sort.each_with_object({}) do |code, actions|
          canonical = StatusVocabulary.canonical(code)
          rule = CODE_ACTIONS.find { |pattern, _action| pattern.match?(canonical) }
          actions[code] = rule.last if rule
        end
      end

      # A self-referencing schema is a cycle, not an infinite vocabulary, so the
      # walk carries the same active/memo/budget discipline as the identifier
      # search above.
      def enumerated_codes(schema, state)
        activated = false
        current = view.resolve_or_self(schema)
        return [] unless current.is_a?(Hash)

        identity = view.identity_of(schema, current)
        return state.fetch(:code_memo).fetch(identity) if state.fetch(:code_memo).key?(identity)
        return [] if state.fetch(:code_active)[identity] || !consume_budget(state, :code_budget)

        state.fetch(:code_active)[identity] = true
        activated = true
        codes = properties(current).flat_map do |name, child|
          resolved = view.resolve_or_self(child)
          if name.to_s.match?(CODE_FIELDS) && resolved.is_a?(Hash)
            Array(Indifferent.read(resolved, "enum")).compact.map(&:to_s)
          else
            enumerated_codes(child, state)
          end
        end
        codes += COMPOSITIONS.flat_map do |keyword|
          composition(current, keyword).flat_map { |part| enumerated_codes(part, state) }
        end
        state.fetch(:code_memo)[identity] = codes.uniq.freeze
      ensure
        state.fetch(:code_active).delete(identity) if activated
      end

      def action_for(operation, status_code, response)
        case status_code
        when "400", "422" then "reject"
        when "401", "403" then "unauthorized"
        when "402" then "retry_later"
        when "404" then "not_found"
        when "409"
          response_looks_successful?(response) && operation.role == :create ? "idempotent_success" : "conflict"
        when "429" then "backoff"
        when /\A5\d\d\z/
          %i[create follow_up].include?(operation.role) ? "reconcile" : "retry"
        else "failure"
        end
      end

      def response_looks_successful?(response)
        state = {
          active: {}, memo: {}, budget: SCHEMA_WALK_BUDGET,
          type_active: {}, type_memo: {}, type_budget: SCHEMA_WALK_BUDGET
        }
        schema_contains_provider_identifier?(response_schema(response), state)
      end

      def response_schema(response)
        view.body_schema(view.resolve_or_self(response), what: "response").first
      end

      def schema_contains_provider_identifier?(schema, state)
        activated = false
        current = view.resolve_or_self(schema)
        return false unless current.is_a?(Hash)

        identity = view.identity_of(schema, current)
        return state.fetch(:memo).fetch(identity) if state.fetch(:memo).key?(identity)
        return false if state.fetch(:active)[identity]
        return false unless consume_budget(state, :budget)

        state.fetch(:active)[identity] = true
        activated = true
        result = direct_identifier?(current, state) ||
          nested_identifier?(current, state) ||
          composition_identifier?(current, state)
        state.fetch(:memo)[identity] = result
      ensure
        state.fetch(:active).delete(identity) if activated
      end

      def direct_identifier?(schema, state)
        properties(schema).any? do |name, child|
          provider_identifier_fields.include?(name.to_s) && scalar_identifier_schema?(child, state)
        end
      end

      def nested_identifier?(schema, state)
        properties(schema).any? do |_name, child|
          schema_contains_provider_identifier?(child, state)
        end
      end

      def composition_identifier?(schema, state)
        all_of = composition(schema, "allOf")
        return true if all_of.any? { |part| schema_contains_provider_identifier?(part, state) }

        %w[oneOf anyOf].any? do |keyword|
          alternatives = composition(schema, keyword)
          !alternatives.empty? && alternatives.all? do |part|
            schema_contains_provider_identifier?(part, state)
          end
        end
      end

      def scalar_identifier_schema?(schema, state)
        types = declared_types(schema, state)
        return false if types.nil?
        return true if types.empty?

        concrete = types - ["null"]
        !concrete.empty? && (concrete - SCALAR_IDENTIFIER_TYPES).empty?
      end

      def declared_types(schema, state)
        activated = false
        current = view.resolve_or_self(schema)
        return [] unless current.is_a?(Hash)

        identity = view.identity_of(schema, current)
        return state.fetch(:type_memo).fetch(identity) if state.fetch(:type_memo).key?(identity)
        return nil if state.fetch(:type_active)[identity] || !consume_budget(state, :type_budget)

        state.fetch(:type_active)[identity] = true
        activated = true
        types = declared_type_names(current)
        COMPOSITIONS.each do |keyword|
          composition(current, keyword).each do |part|
            nested = declared_types(part, state)
            return nil if nested.nil?

            types.concat(nested)
          end
        end
        state.fetch(:type_memo)[identity] = types.uniq.sort.freeze
      ensure
        state.fetch(:type_active).delete(identity) if activated
      end

      def declared_type_names(schema)
        return [] unless member?(schema, "type")

        value = Indifferent.read(schema, "type")
        values = value.is_a?(Array) ? value : [value]
        values.map(&:to_s).reject(&:empty?)
      end

      def properties(schema)
        value = Indifferent.read(schema, "properties")
        return [] unless value.is_a?(Hash)

        value.sort_by { |name, _child| [name.to_s, name.is_a?(String) ? 0 : 1] }
      end

      def composition(schema, keyword)
        value = Indifferent.read(schema, keyword)
        value.is_a?(Array) ? value : []
      end

      def consume_budget(state, key)
        return false if state.fetch(key).zero?

        state[key] -= 1
        true
      end

      def member?(value, key)
        value.is_a?(Hash) && (value.key?(key) || value.key?(key.to_sym))
      end
    end
  end
end
