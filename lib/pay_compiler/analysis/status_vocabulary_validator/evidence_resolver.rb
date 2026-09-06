# frozen_string_literal: true

require_relative "../indifferent"

module PayCompiler
  module Analysis
    class StatusVocabularyValidator
      class EvidenceResolver
        def initialize(view)
          @view = view
        end

        def path_evidence(schema, segments, pointer, seen = [])
          return absent(pointer) if segments.empty?

          resolved = view.resolve_or_self(schema)
          return absent(pointer) unless resolved.is_a?(Hash)

          identity = resolved.object_id
          return absent(pointer) if seen.include?(identity)

          next_seen = seen + [identity]
          constraints = []
          properties = Indifferent.read(resolved, :properties)
          if properties.is_a?(Hash) && mapping_key?(properties, segments.first)
            child = Indifferent.read(properties, segments.first)
            child_pointer = "#{pointer}/properties/#{view.escape(segments.first)}"
            constraints << if segments.one?
                             field_evidence(child, child_pointer)
                           else
                             path_evidence(child, segments.drop(1), child_pointer, next_seen)
                           end
          end

          Array(Indifferent.read(resolved, :allOf)).each_with_index do |part, index|
            constraints << path_evidence(part, segments, "#{pointer}/allOf/#{index}", next_seen)
          end
          %i[oneOf anyOf].each do |keyword|
            parts = Array(Indifferent.read(resolved, keyword))
            next if parts.empty?

            alternatives = parts.each_with_index.map do |part, index|
              path_evidence(part, segments, "#{pointer}/#{keyword}/#{index}", next_seen)
            end
            constraints << union_evidence(alternatives, "#{pointer}/#{keyword}")
          end

          intersection_evidence(constraints, pointer)
        end

        def absent(pointer)
          PathEvidence.new(
            present: false,
            closed: false,
            pointer: pointer,
            vocabulary: nil,
            types: [],
            contract_vocabulary: nil
          )
        end

        private

        attr_reader :view

        def field_evidence(schema, pointer)
          vocabulary = schema_vocabulary(schema)
          PathEvidence.new(
            present: true,
            closed: !vocabulary.nil?,
            pointer: pointer,
            vocabulary: vocabulary,
            types: schema_types(schema),
            contract_vocabulary: numbered_contract_vocabulary(schema),
            recovered: vocabulary.nil? ? StatusVocabulary.recover(view.resolve_or_self(schema)) : []
          )
        end

        def numbered_contract_vocabulary(schema)
          resolved = view.resolve_or_self(schema)
          return unless resolved.is_a?(Hash)
          return if COMPOSITIONS.any? { |keyword| !Array(Indifferent.read(resolved, keyword)).empty? }

          numbered = Indifferent.read(resolved, :description).to_s.scan(NUMBERED_VALUE).map(&:first).map(&:to_s).uniq.sort
          return if numbered.empty?

          declared = []
          declared << [Indifferent.read(resolved, :const)].map(&:to_s).sort if resolved.key?("const") || resolved.key?(:const)
          enum = Indifferent.read(resolved, :enum)
          declared << enum.map(&:to_s).uniq.sort if enum.is_a?(Array) && !enum.empty?
          return if declared.any? { |values| values != numbered }

          numbered.freeze
        end

        def schema_vocabulary(schema, seen = [])
          return [] if schema == false
          return nil unless schema.is_a?(Hash)

          resolved = view.resolve_or_self(schema)
          return nil unless resolved.is_a?(Hash)

          identity = resolved.object_id
          return nil if seen.include?(identity)

          constraints = []
          constraints << [Indifferent.read(resolved, :const)] if resolved.key?("const") || resolved.key?(:const)

          enum = Indifferent.read(resolved, :enum)
          constraints << enum if enum.is_a?(Array) && !enum.empty?
          numbered = Indifferent.read(resolved, :description).to_s.scan(NUMBERED_VALUE).map(&:first)
          constraints << numbered unless numbered.empty?

          next_seen = seen + [identity]
          Array(Indifferent.read(resolved, :allOf)).each do |part|
            vocabulary = schema_vocabulary(part, next_seen)
            constraints << vocabulary unless vocabulary.nil?
          end

          %i[oneOf anyOf].each do |keyword|
            parts = Array(Indifferent.read(resolved, keyword))
            next if parts.empty?

            vocabularies = parts.map { |part| schema_vocabulary(part, next_seen) }
            constraints << vocabularies.flatten(1).uniq if vocabularies.none?(&:nil?)
          end
          return nil if constraints.empty?

          constraints.map { |values| values.map { |value| provider_value(value) }.uniq }
            .reduce { |left, right| left & right }
        end

        def schema_types(schema, seen = [])
          return [] unless schema.is_a?(Hash)

          resolved = view.resolve_or_self(schema)
          return [] unless resolved.is_a?(Hash)

          identity = resolved.object_id
          return [] if seen.include?(identity)

          types = []
          declared = Indifferent.read(resolved, :type)
          types << declared.to_s unless declared.nil?
          next_seen = seen + [identity]
          COMPOSITIONS.each do |keyword|
            Array(Indifferent.read(resolved, keyword)).each { |part| types.concat(schema_types(part, next_seen)) }
          end
          types.uniq
        end

        def intersection_evidence(constraints, pointer)
          present = constraints.select(&:present)
          return absent(pointer) if present.empty?

          closed = present.select(&:closed)
          vocabulary = if closed.empty?
                         nil
                       else
                         closed.map(&:vocabulary).reduce { |left, right| left & right }
                       end
          selected = closed.first || present.first
          contract_vocabulary = present.filter_map(&:contract_vocabulary).uniq
          contract_vocabulary = if contract_vocabulary.one? && closed.all? do |item|
                                     item.vocabulary.map(&:to_s).uniq.sort == contract_vocabulary.first
                                   end
                                  contract_vocabulary.first
                                end
          PathEvidence.new(
            present: true,
            closed: !vocabulary.nil?,
            pointer: selected.pointer,
            vocabulary: vocabulary,
            types: present.flat_map(&:types).uniq,
            contract_vocabulary: contract_vocabulary,
            recovered: present.flat_map(&:recovered).uniq
          )
        end

        def union_evidence(alternatives, pointer)
          present = alternatives.select(&:present)
          return absent(pointer) if present.empty?

          if alternatives.all? { |item| item.present && item.closed }
            contracts = alternatives.map(&:contract_vocabulary).uniq
            return PathEvidence.new(
              present: true,
              closed: true,
              pointer: present.first.pointer,
              vocabulary: present.flat_map(&:vocabulary).uniq,
              types: present.flat_map(&:types).uniq,
              contract_vocabulary: contracts.one? ? contracts.first : nil
            )
          end

          open = alternatives.find { |item| item.present && !item.closed }
          PathEvidence.new(
            present: true,
            closed: false,
            pointer: open&.pointer || pointer,
            vocabulary: nil,
            types: present.flat_map(&:types).uniq,
            contract_vocabulary: nil,
            recovered: present.flat_map(&:recovered).uniq
          )
        end

        def provider_value(value)
          return value[:number] || value["number"] if value.is_a?(Hash)

          value
        end

        def mapping_key?(mapping, key)
          mapping.key?(key) || mapping.key?(key.to_sym)
        end
      end
    end
  end
end
