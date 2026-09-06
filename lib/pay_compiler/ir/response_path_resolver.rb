# frozen_string_literal: true

require_relative "../media_types"

module PayCompiler
  module IR
    # Resolves provider response fields once, before the backend sees the MIR.
    # Property and response ordering in an OpenAPI document is not semantic, so
    # every choice is ranked explicitly and is stable under hash permutation.
    class ResponsePathResolver
      STATUS_FIELDS = %w[status state].freeze
      AMOUNT_FIELDS = %w[amount value].freeze
      CURRENCY_FIELDS = %w[currency currency_code].freeze
      PROVIDER_IDENTIFIER_FIELDS = %w[
        payout_id payment_id deposit_id transfer_id settlement_id transaction_id
        pspReference psp_reference provider_reference token id
      ].freeze
      PLATFORM_IDENTIFIER_FIELDS = %w[
        external_id external_reference merchant_reference client_reference reference
      ].freeze
      MONEY_LEAVES = %w[value currency currency_code].freeze
      COMPOSITIONS = %w[allOf oneOf anyOf].freeze
      SCHEMA_WALK_BUDGET = 200_000
      MAX_SCHEMA_UNWRAPS = 8

      def initialize(hir)
        @schemas = hir.schemas
        status = hir.operations.find { |operation| operation.role == :status }
        declared = status&.path.to_s.scan(/\{([^}]+)\}/).flatten
        @provider_identifier_fields = (declared + PROVIDER_IDENTIFIER_FIELDS).uniq.freeze
        @platform_identifier_fields = (mapped_fields(hir, "operation.id") + PLATFORM_IDENTIFIER_FIELDS).uniq.freeze
        @amount_fields = (mapped_fields(hir, "operation.amount") + AMOUNT_FIELDS).uniq.freeze
        @currency_fields = (mapped_fields(hir, "operation.currency") + CURRENCY_FIELDS).uniq.freeze
      end

      def call(operation, success_statuses:)
        responses = successful_responses(operation, success_statuses)
        {
          status: response_field_path(responses, STATUS_FIELDS),
          provider_id: response_field_path(responses, provider_identifier_fields, prefer_data: true),
          platform_id: response_field_path(responses, platform_identifier_fields),
          amount: response_field_path(responses, amount_fields, prefer_money: true),
          currency: response_field_path(responses, currency_fields, prefer_money: true)
        }.freeze
      end

      def identifier_types(operation, success_statuses:, paths: nil)
        responses = successful_responses(operation, success_statuses)
        resolved_paths = paths || call(operation, success_statuses: success_statuses)
        {
          provider_id: response_field_type(responses, resolved_paths[:provider_id]),
          platform_id: response_field_type(responses, resolved_paths[:platform_id])
        }.freeze
      end

      private

      attr_reader :schemas, :provider_identifier_fields, :platform_identifier_fields, :amount_fields, :currency_fields

      def mapped_fields(hir, semantic_path)
        mappings = read(hir.mappings, "fields")
        return [] unless mappings.is_a?(Hash)

        mappings.each_with_object([]) do |(provider_path, platform_path), fields|
          fields << provider_path.to_s.split(".").last if platform_path.to_s == semantic_path
        end.sort
      end

      def successful_responses(operation, statuses)
        accepted = Array(statuses).map(&:to_s)
        operation.responses
          .select { |status, _response| accepted.include?(status.to_s) }
          .sort_by { |status, _response| status.to_s }
          .map(&:last)
      end

      def response_field_path(responses, names, **preferences)
        return nil if responses.empty?

        paths = responses.map { |response| schema_field_path(response, names, **preferences) }
        return nil if paths.any?(&:nil?)

        unique = paths.uniq
        unique.one? ? unique.first : nil
      end

      def response_field_type(responses, path)
        return nil if path.nil? || responses.empty?

        types = responses.map { |response| schema_type_at_path(response, path) }
        return "unknown" if types.any? { |type| type.nil? || type == "unknown" }

        unique = types.uniq
        unique.one? ? unique.first : "mixed"
      end

      def schema_type_at_path(schema, path)
        state = { seen: {}, budget: SCHEMA_WALK_BUDGET, exhausted: false }
        nodes = schema_nodes_at_path(schema, path.to_s.split("."), state)
        return "unknown" if state.fetch(:exhausted)
        return "unknown" if nodes.empty?

        types = nodes.map { |node| declared_schema_type(node) }
        return "unknown" if types.any? { |type| type.nil? || type == "unknown" }

        unique = types.uniq
        unique.one? ? unique.first : "mixed"
      end

      def schema_nodes_at_path(schema, segments, state)
        current = unwrap_schema(schema)
        return [] unless current.is_a?(Hash) && !segments.empty?

        key = [current.object_id, segments]
        return [] if state.fetch(:seen)[key]
        if state.fetch(:budget).zero?
          state[:exhausted] = true
          return []
        end

        state[:budget] -= 1
        state.fetch(:seen)[key] = true
        begin
          nodes = []
          properties = read(current, "properties", "fields")
          if properties.is_a?(Hash)
            child = read(properties, segments.first)
            if child
              nodes.concat(
                segments.one? ? [unwrap_schema(child)] : schema_nodes_at_path(child, segments.drop(1), state)
              )
            end
          end
          COMPOSITIONS.each do |keyword|
            Array(read(current, keyword)).each do |part|
              nodes.concat(schema_nodes_at_path(part, segments, state))
            end
          end
          nodes.grep(Hash).uniq
        ensure
          state.fetch(:seen).delete(key)
        end
      end

      def declared_schema_type(schema, state = nil)
        state ||= { seen: {}, budget: SCHEMA_WALK_BUDGET, exhausted: false }
        current = resolve_schema_reference(schema)
        return "unknown" unless current.is_a?(Hash)

        key = current.object_id
        return "unknown" if state.fetch(:seen)[key]
        if state.fetch(:budget).zero?
          state[:exhausted] = true
          return "unknown"
        end

        state[:budget] -= 1
        state.fetch(:seen)[key] = true
        begin
          declared = Array(read(current, "type")).map(&:to_s).reject { |type| type.empty? || type == "null" }
          COMPOSITIONS.each do |keyword|
            Array(read(current, keyword)).each { |part| declared << declared_schema_type(part, state) }
          end
          return "unknown" if state.fetch(:exhausted)

          declared.reject! { |type| type == "unknown" }
          unique = declared.uniq
          return "unknown" if unique.empty?

          unique.one? ? unique.first : "mixed"
        ensure
          state.fetch(:seen).delete(key)
        end
      end

      def schema_field_path(schema, names, prefer_data: false, prefer_money: false)
        paths = schema_field_paths(schema, names).reject do |path|
          schema_type_at_path(schema, path) == "mixed"
        end
        paths = paths.reject { |path| foreign_money_object?(schema, path) } if prefer_money
        return nil if paths.empty?

        paths.min_by do |path|
          segments = path.split(".")
          [
            prefer_data && segments.include?("data") ? 0 : 1,
            prefer_money && segments.include?("money") ? 0 : 1,
            names.index(segments.last) || names.length,
            segments.length,
            path
          ]
        end
      end

      # A money leaf inside a money object that is not named like the request
      # amount is a different sum: Adyen's dccAmount is a conversion quote, and
      # a service that insisted on decoding it as the echoed payout amount would
      # report every successful payout as an unknown outcome.
      def foreign_money_object?(schema, path)
        segments = path.split(".")
        return false if segments.length < 2 || !MONEY_LEAVES.include?(segments.last)

        prefix = "#{segments[0...-1].join('.')}."
        leaves = schema_field_paths(schema, MONEY_LEAVES).count do |candidate|
          candidate.start_with?(prefix) && !candidate.delete_prefix(prefix).include?(".")
        end
        leaves >= 2 && !money_containers.include?(segments[-2])
      end

      def money_containers
        @money_containers ||= ((amount_fields - ["value"]) + ["money"]).freeze
      end

      def schema_field_paths(schema, names)
        state = { seen: {}, memo: {}, budget: SCHEMA_WALK_BUDGET, exhausted: false }
        paths = walk_schema_field_paths(schema, names, state)
        state.fetch(:exhausted) ? [] : paths
      end

      def walk_schema_field_paths(schema, names, state)
        current = unwrap_schema(schema)
        return [] unless current.is_a?(Hash)

        key = current.object_id
        return state.fetch(:memo).fetch(key) if state.fetch(:memo).key?(key)
        return [] if state.fetch(:seen)[key]
        if state.fetch(:budget).zero?
          state[:exhausted] = true
          return []
        end

        state[:budget] -= 1
        state.fetch(:seen)[key] = true
        begin
          state.fetch(:memo)[key] = collect_schema_field_paths(current, names, state)
        ensure
          state.fetch(:seen).delete(key)
        end
      end

      def collect_schema_field_paths(schema, names, state)
        paths = []
        properties = read(schema, "properties", "fields")
        if properties.is_a?(Hash)
          properties.sort_by { |name, _child| [name.to_s, name.is_a?(String) ? 0 : 1] }.each do |name, child|
            segment = name.to_s
            paths << segment if names.include?(segment)
            walk_schema_field_paths(child, names, state).each { |path| paths << "#{segment}.#{path}" }
          end
        end

        Array(read(schema, "allOf")).each do |part|
          paths.concat(walk_schema_field_paths(part, names, state))
        end
        %w[oneOf anyOf].each do |keyword|
          alternatives = Array(read(schema, keyword))
          next if alternatives.empty?

          guaranteed = alternatives.map { |part| walk_schema_field_paths(part, names, state) }
            .reduce { |left, right| left & right }
          paths.concat(guaranteed || [])
        end
        paths.uniq.freeze
      end

      def unwrap_schema(value)
        current = value
        MAX_SCHEMA_UNWRAPS.times do
          current = resolve_schema_reference(current)
          break unless current.is_a?(Hash)

          content = read(current, "content")
          if content.is_a?(Hash) && !content.empty?
            media_type = MediaTypes.preferred(content)
            current = read(content, media_type)
            next
          end

          nested = read(current, "schema")
          break if nested.nil?

          current = nested
        end
        resolve_schema_reference(current)
      end

      def resolve_schema_reference(value)
        name = Source::JsonPointer.schema_name(read(value, "$ref"))
        (name && read(schemas, name)) || value
      end

      def read(value, *keys)
        return unless value.is_a?(Hash)

        keys.each do |key|
          return value[key] if value.key?(key)

          alternate = key.is_a?(String) ? key.to_sym : key.to_s
          return value[alternate] if value.key?(alternate)
        end
        nil
      end
    end
  end
end
