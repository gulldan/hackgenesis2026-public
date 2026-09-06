# frozen_string_literal: true

module PayCompiler
  module Analysis
    class OperationFactBuilder
      def initialize(definition_facts:, view:, fact_class:)
        @definition_facts = definition_facts
        @view = view
        @fact_class = fact_class
      end

      def build_fact(operation, index)
        definition = definition_facts[operation.source.pointer] || {}
        segments = operation.path.split("/").reject(&:empty?)
        fact_class.new(
          index: index,
          operation: operation,
          verb: operation.method,
          shape: normalize_shape(operation.path),
          segments: segments,
          resource: resource_of(segments),
          terminal_parameter: segments.last.to_s.start_with?("{"),
          parameterized: segments.any? { |segment| segment.start_with?("{") },
          tokens: tokenize("#{operation.id} #{operation.path}"),
          prose: tokenize(definition[:summary].to_s[0, OperationExtractor::RoleClassifier::PROSE_LIMIT]),
          tags: Array(definition[:tags]).flat_map { |tag| tokenize(tag) },
          request: request_traits(operation.request_schema),
          response: response_traits(operation),
          success_codes: operation.responses.keys.map(&:to_s).select { |code| code.match?(/\A2\d\d\z/) }
        )
      end

      def normalize_shape(path)
        path.gsub(/\{[^}]*\}/, "{}")
      end

      # `/payouts/{}` and `/payouts/{}/cancel` both belong to `/payouts`.
      def collection_shape(fact)
        fact.terminal_parameter ? fact.shape.split("/")[0..-2].join("/") : fact.shape
      end

      # How much of the document's outbound surface is attached to each
      # resource. Computed once, from shapes only, so it cannot depend on
      # iteration order.
      def resource_cohorts(facts)
        outbound = facts.select { |fact| fact.operation.outbound? }
        prefixes = outbound.map { |fact| collection_shape(fact) }.uniq
        prefixes.to_h do |prefix|
          [prefix, outbound.count { |fact| fact.shape == prefix || fact.shape.start_with?("#{prefix}/") }]
        end
      end

      def resource_of(segments)
        segments.find { |segment| !segment.start_with?("{") && !segment.match?(OperationExtractor::RoleClassifier::VERSION_SEGMENT) }&.downcase
      end

      def tokenize(text)
        text.to_s
          .gsub(/([a-z0-9])([A-Z])/) { "#{Regexp.last_match(1)} #{Regexp.last_match(2)}" }
          .downcase
          .split(/[^a-z0-9а-яё]+/)
          .reject(&:empty?)
      end

      def any_stem?(tokens, stems)
        tokens.any? { |token| stems.any? { |stem| token.start_with?(stem) } }
      end

      def money_name?(name) = name.to_s.downcase.match?(OperationExtractor::RoleClassifier::MONEY_FIELD)
      def recipient_name?(name) = name.to_s.downcase.match?(OperationExtractor::RoleClassifier::RECIPIENT_FIELD)
      def status_name?(name) = OperationExtractor::RoleClassifier::STATUS_FIELDS.include?(name.to_s.downcase)
      def wrapper_name?(name) = OperationExtractor::RoleClassifier::WRAPPER_FIELDS.include?(name.to_s.downcase)

      def identifier_name?(name)
        text = name.to_s
        text == "id" || text == "uuid" || text.end_with?("_id", "Id") || text.downcase.end_with?("reference")
      end

      def collection_name?(name, resolved)
        key = name.to_s.downcase
        return true if key == "next_cursor" || key == "nextcursor"
        return false unless OperationExtractor::RoleClassifier::COLLECTION_FIELDS.include?(key)

        resolved.is_a?(Hash) && (resolved["type"] == "array" || resolved.key?("items"))
      end

      # ------------------------------------------------------ schema traits

      def request_traits(schema)
        traits = {
          money: false, recipient: false, identifier: false,
          required_money: false, subscription_target: false
        }
        resolved = view.resolve_or_self(schema)
        return traits unless resolved.is_a?(Hash)

        traits[:required_money] = collect_required(resolved, 0).any? { |name| money_name?(name) }
        top_level = resolved["properties"]
        if top_level.is_a?(Hash)
          traits[:subscription_target] = top_level.keys.any? { |name| OperationExtractor::RoleClassifier::SUBSCRIPTION_TARGET_FIELDS.include?(name.to_s.downcase) }
        end
        walk_properties(resolved, 0, [OperationExtractor::RoleClassifier::SCAN_BUDGET]) do |name|
          traits[:money] ||= money_name?(name)
          traits[:recipient] ||= recipient_name?(name)
          traits[:identifier] ||= identifier_name?(name)
        end
        traits
      end

      def collect_required(schema, depth)
        node = view.resolve_or_self(schema)
        return [] unless node.is_a?(Hash) && depth <= 1

        Array(node["required"]).map(&:to_s) +
          Array(node["allOf"]).flat_map { |branch| collect_required(branch, depth + 1) }
      end

      # The budget is spent on descent, never on evidence. Entering a node costs
      # one unit, which is what bounds the branching a `$ref` graph can produce;
      # reading the names a node already holds costs nothing, so those names are
      # always yielded. Spending the budget per property, and breaking before
      # the yield, meant a request body that lists its `amount` after a few
      # hundred other fields read as a request body with no amount in it.
      def walk_properties(schema, depth, budget, seen = [], &block)
        return if depth > OperationExtractor::RoleClassifier::REQUEST_DEPTH || budget[0] <= 0

        node = view.resolve_or_self(schema)
        return unless node.is_a?(Hash)

        return if seen.include?(node.object_id)

        seen = seen + [node.object_id]
        budget[0] -= 1
        %w[allOf oneOf anyOf].each do |key|
          Array(node[key]).each { |branch| walk_properties(branch, depth, budget, seen, &block) }
        end
        walk_properties(node["items"], depth, budget, seen, &block) if node["items"]
        properties = node["properties"]
        return unless properties.is_a?(Hash)

        properties.each do |name, child|
          yield name
          walk_properties(child, depth + 1, budget, seen, &block)
        end
      end

      def response_traits(operation)
        traits = { identifier: false, status: false, status_enum: false, money: false, collection: false }
        budget = [OperationExtractor::RoleClassifier::SCAN_BUDGET]
        operation.responses.each do |code, response|
          next unless code.to_s.match?(/\A2\d\d\z/)

          resource_traits(media_schema(response), traits, 0, budget)
        end
        traits
      end

      def media_schema(response)
        content = response.is_a?(Hash) ? response["content"] : nil
        return nil unless content.is_a?(Hash)

        media = content[MediaTypes.preferred(content)]
        media.is_a?(Hash) ? media["schema"] : nil
      end

      def resource_traits(schema, traits, depth, budget, seen = [])
        return if depth > OperationExtractor::RoleClassifier::RESOURCE_DEPTH || budget[0] <= 0

        node = view.resolve_or_self(schema)
        return unless node.is_a?(Hash)

        # The same cycle guard walk_properties carries. A resource envelope that
        # wraps itself - `data` holding the schema `data` belongs to - was
        # re-walked once per wrapper name until the budget ran out, and it was
        # that wasted re-walking, not the width of the response, that the
        # per-property budget was really paying for.
        return if seen.include?(node.object_id)

        seen = seen + [node.object_id]
        budget[0] -= 1
        %w[allOf oneOf anyOf].each do |key|
          Array(node[key]).each { |branch| resource_traits(branch, traits, depth, budget, seen) }
        end
        properties = node["properties"]
        return unless properties.is_a?(Hash)

        # Same rule as walk_properties: the descent inside absorb_property is
        # what the budget bounds, and it pays for itself on the way in.
        properties.each { |name, child| absorb_property(name, child, traits, depth, budget, seen) }
      end

      def absorb_property(name, child, traits, depth, budget, seen)
        resolved = view.resolve_or_self(child)
        traits[:identifier] ||= identifier_name?(name)
        traits[:money] ||= money_name?(name)
        if status_name?(name)
          traits[:status] = true
          traits[:status_enum] ||= resolved.is_a?(Hash) && Array(resolved["enum"]).any?
        end
        traits[:collection] ||= collection_name?(name, resolved)
        return unless wrapper_name?(name) && depth < OperationExtractor::RoleClassifier::RESOURCE_DEPTH

        resource_traits(child, traits, depth + 1, budget, seen)
      end


      private

      attr_reader :definition_facts, :view, :fact_class
    end
  end
end
