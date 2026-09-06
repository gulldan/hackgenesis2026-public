# frozen_string_literal: true

require_relative "../domain/semantic_field_classifier"

module PayCompiler
  module Analysis
    class RequestFieldDiscovery
      Result = Data.define(:fields, :required, :ambiguous, :complete)

      def initialize(classifier: Domain::SemanticFieldClassifier, resolver: nil)
        @classifier = classifier
        @resolver = resolver || ->(schema) { schema }
      end

      def call(schema)
        @memo = {}
        @active = {}
        normalize(discover(schema))
      ensure
        @memo = nil
        @active = nil
      end

      private

      attr_reader :classifier, :resolver, :memo, :active

      def discover(schema)
        node = resolver.call(schema)
        return empty_result unless node.is_a?(Hash)

        identities = [schema.object_id, node.object_id].uniq
        return cycle_result if identities.any? { |identity| active[identity] }
        return memo[node.object_id] if memo.key?(node.object_id)

        identities.each { |identity| active[identity] = true }
        activated = true
        result = direct_result(node)
        result = merge_conjunctions(result, composition_results(node["allOf"]))
        %w[oneOf anyOf].each do |keyword|
          alternatives = composition_results(node[keyword])
          result = merge_conjunction(result, merge_alternatives(alternatives)) unless alternatives.empty?
        end
        memo[node.object_id] = result
      ensure
        identities&.each { |identity| active.delete(identity) } if activated
      end

      def direct_result(node)
        properties = node["properties"].is_a?(Hash) ? node["properties"] : {}
        fields = properties.keys.map(&:to_s).sort.to_h do |name|
          key = properties.key?(name) ? name : name.to_sym
          schema = properties[key]
          [name, classifier.call(name, schema: resolver.call(schema))]
        end
        required = normalize_required(node["required"])
        required.each { |name| fields[name] ||= classifier.call(name) }
        Result.new(fields: fields, required: required, ambiguous: [].freeze, complete: true)
      end

      def composition_results(value)
        parts = value.is_a?(Array) ? value : value.is_a?(Hash) ? [value] : []
        parts.map { |part| discover(part) }
      end

      def merge_conjunctions(result, additions)
        merge_conjunction_group([result, *additions])
      end

      def merge_conjunction(left, right)
        merge_conjunction_group([left, right])
      end

      def merge_conjunction_group(results)
        observations = field_observations(results)
        conflicts = observations.filter_map { |name, entry| name if entry[:values].length > 1 }
        fields = observations.keys.sort.to_h do |name|
          values = observations.fetch(name).fetch(:values).keys
          [name, values.one? ? values.first : Domain::SemanticFieldClassifier::UNRESOLVED]
        end
        Result.new(
          fields: fields,
          required: results.flat_map(&:required).uniq.sort,
          ambiguous: (results.flat_map(&:ambiguous) | conflicts).sort,
          complete: results.all?(&:complete)
        )
      end

      def merge_alternatives(results)
        observations = field_observations(results)
        required_counts = Hash.new(0)
        results.each { |result| result.required.each { |name| required_counts[name] += 1 } }
        required = required_counts.keys.sort
        common_required = required_counts.filter_map { |name, count| name if count == results.length }
        ambiguous = results.flat_map(&:ambiguous) | (required - common_required)
        fields = observations.keys.sort.to_h do |name|
          entry = observations.fetch(name)
          consistent = entry[:count] == results.length && entry[:values].length == 1
          ambiguous << name unless consistent
          [name, consistent ? entry[:values].keys.first : Domain::SemanticFieldClassifier::UNRESOLVED]
        end
        Result.new(
          fields: fields,
          required: required,
          ambiguous: ambiguous.uniq.sort,
          complete: results.all?(&:complete)
        )
      end

      def field_observations(results)
        results.each_with_object({}) do |result, observations|
          result.fields.each do |name, value|
            entry = observations[name] ||= { count: 0, values: {} }
            entry[:count] += 1
            entry[:values][value] = true
          end
        end
      end

      def normalize(result)
        Result.new(
          fields: result.fields.sort.to_h.freeze,
          required: result.required.sort.freeze,
          ambiguous: result.ambiguous.sort.freeze,
          complete: result.complete
        ).freeze
      end

      def normalize_required(value)
        return [] unless value.is_a?(Array)

        value.map(&:to_s).reject(&:empty?).uniq.sort
      end

      def empty_result
        Result.new(fields: {}.freeze, required: [].freeze, ambiguous: [].freeze, complete: true)
      end

      def cycle_result
        Result.new(fields: {}.freeze, required: [].freeze, ambiguous: [].freeze, complete: false)
      end
    end
  end
end
