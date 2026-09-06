# frozen_string_literal: true

require_relative "../domain/semantic_field_classifier"
require_relative "document_view"

module PayCompiler
  module Analysis
    class ContractValidator
      AMOUNT_FIELD_NAMES = %w[amount value money total sum].freeze

      def initialize(
        operations:, view:, diagnostics:, component_schemas:,
        component_schemas_pointer: "#/components/schemas"
      )
        @operations = operations
        @view = view
        @diagnostics = diagnostics
        @component_schemas = component_schemas
        @component_schemas_pointer = component_schemas_pointer
      end

      def validate_operation_ids
        operations.group_by(&:id).each do |id, duplicates|
          next if duplicates.one?

          diagnostics.add(
            "SPEC-DUPLICATE-OPID", :fatal,
            "operationId #{id.inspect} is used #{duplicates.length} times",
            pointer: duplicates.first.source.pointer,
            details: { occurrences: duplicates.map { |operation| operation.source.pointer } }
          )
        end
      end

      # Two nesting levels reach `beneficiary.doc_number`; deeper than that a
      # description is talking about something other than the union's variant.
      # Only the create body is walked that deep: a vendor document carries
      # hundreds of component schemas, and a union a component declares is
      # declared at its own root.
      DISCRIMINATOR_DEPTH = 2
      COMPONENT_DEPTH = 0
      DISCRIMINATOR_SEARCH_DEPTH = 6

      def call(field_discovery:, status_values:, event_values:)
        validate_field_discovery(field_discovery)
        detect_missing_required_responses
        detect_unlocatable_response_amount
        detect_discriminator_recovery
        detect_status_event_asymmetry(status_values, event_values)
        detect_idempotency
      end

      private

      attr_reader :operations, :view, :diagnostics, :component_schemas, :component_schemas_pointer

      def validate_field_discovery(discovery)
        create = operations.find { |operation| operation.role == :create }
        return unless create

        unless discovery.complete
          diagnostics.add(
            "FIELD-COMPOSITION-001", :error,
            "Create request schema has a cyclic composition whose fields cannot be resolved completely",
            pointer: "#{create.source.pointer}/requestBody",
            details: { operation_id: create.id }
          )
        end

        discovery.required.each do |name|
          next unless discovery.fields[name] == Domain::SemanticFieldClassifier::UNRESOLVED

          ambiguous = discovery.ambiguous.include?(name)
          diagnostics.add(
            "FIELD-REQUIRED-UNMAPPED-001", :error,
            "Required provider request field #{name} has no #{ambiguous ? 'unambiguous ' : ''}platform source",
            pointer: "#{create.source.pointer}/requestBody/properties/#{view.escape(name)}",
            details: {
              operation_id: create.id,
              provider_field: name,
              reason: ambiguous ? "ambiguous_composition" : "unmapped"
            }
          )
        end
      end

      def detect_missing_required_responses
        operations.select(&:outbound?).each do |operation|
          operation.responses.each do |status, response|
            next unless status.to_s.match?(/\A2\d\d\z/)

            schema = view.resolve_or_self(response_schema(response))
            next unless schema.is_a?(Hash) && (schema["type"] == "object" || schema["properties"])
            next if schema.key?("required")

            diagnostics.add(
              "SPEC-NOREQ-001", :warning,
              "Successful response #{status} for #{operation.id} declares no required fields",
              pointer: "#{operation.source.pointer}/responses/#{status}"
            )
          end
        end
      end

      def detect_unlocatable_response_amount
        operations.select { |operation| operation.outbound? && operation.role == :create }.each do |operation|
          next if operation.responses.any? do |status, response|
            status.to_s.match?(/\A2\d\d\z/) && amount_field?(view.resolve_or_self(response_schema(response)))
          end

          diagnostics.add(
            "SPEC-NOAMOUNT-001", :info,
            "No successful response for #{operation.id} declares an amount field",
            pointer: "#{operation.source.pointer}/responses"
          )
        end
      end

      def amount_field?(schema, depth: 0)
        return false unless schema.is_a?(Hash) && depth <= 3

        properties = schema["properties"]
        return false unless properties.is_a?(Hash)
        return true if properties.keys.any? { |name| AMOUNT_FIELD_NAMES.include?(name.to_s) }

        properties.each_value.any? { |child| amount_field?(view.resolve_or_self(child), depth: depth + 1) }
      end

      # A union is reconstructed wherever the provider writes one: in a named
      # component, and just as often straight inside the create request body,
      # where the tag sits at the root and the field it governs one object down.
      # The report carries the dotted path, which is what `read_path` in the
      # generated service already walks.
      def detect_discriminator_recovery
        candidates = discriminator_subjects.filter_map { |subject| discriminator_candidate(*subject) }
        # One union described twice - as a component and again inside the body
        # that references it - is one union, and the leaf names identify it
        # wherever it was found. The shortest path is the one that names it
        # closest to where the provider declared it.
        candidates
          .group_by { |candidate| candidate.fetch(:key) }
          .values
          .map { |group| group.min_by { |candidate| candidate.fetch(:tag).count(".") } }
          .sort_by { |candidate| candidate.fetch(:index) }
          .each do |candidate|
            path = request_union_path(candidate)
            # Component catalogs contain schemas for operations the selected
            # create flow never sends. A conditional rule in one of those
            # schemas is outside the generated service contract and must not
            # hold an unrelated integration release.
            next if path.nil?

            diagnostics.add(
              "TYPE-DISCRIM-001", :warning,
              "Reconstructed discriminated union #{candidate.fetch(:name)} on #{candidate.fetch(:tag)} " \
                "from conditional field evidence",
              pointer: candidate.fetch(:pointer),
              details: {
                schema: candidate.fetch(:name),
                tag: candidate.fetch(:tag),
                variants: candidate.fetch(:variants),
                request_path: path,
                conditional_fields: candidate.fetch(:fields)
              }
            )
          end
      end

      # Where the reconstructed union sits inside the create request body, as a
      # dotted path - "" when the body itself is the union. References are
      # resolved on the way down, so the union is found by its own shape
      # wherever the provider spelled it.
      #
      # A nil result means the union belongs to another operation in the broad
      # API catalog. The generated service neither sends nor validates it.
      def request_union_path(candidate)
        create = operations.find { |operation| operation.role == :create }
        return nil unless create&.request_schema

        locate_union(
          create.request_schema,
          candidate.fetch(:tag),
          candidate.fetch(:variants),
          candidate.fetch(:fields).map { |field| field.fetch(:path) },
          []
        )
      end

      def locate_union(schema, tag, variants, field_paths, prefix, depth = 0)
        resolved = view.resolve_or_self(schema)
        return nil if depth > DISCRIMINATOR_SEARCH_DEPTH || !resolved.is_a?(Hash)

        properties = resolved["properties"]
        if properties.is_a?(Hash)
          return prefix.join(".") if union_here?(properties, tag, variants, field_paths)

          properties.keys.sort.each do |name|
            found = locate_union(properties[name], tag, variants, field_paths, prefix + [name.to_s], depth + 1)
            return found if found
          end
        end
        %w[allOf oneOf anyOf].each do |composition|
          Array(resolved[composition]).each do |part|
            found = locate_union(part, tag, variants, field_paths, prefix, depth + 1)
            return found if found
          end
        end
        nil
      end

      def union_here?(properties, tag, variants, field_paths)
        tag_schema = view.resolve_or_self(properties[tag])
        return false unless tag_schema.is_a?(Hash)

        enum = Array(tag_schema["enum"]).map(&:to_s)
        return false unless variants.all? { |value| enum.include?(value) }

        field_paths.all? { |path| !property_at(properties, path).nil? }
      end

      # Walks a dotted field path through nested `properties`. That is how the
      # union reaches `beneficiary.doc_number`: the tag sits on the object, the
      # field it governs one level further down.
      def property_at(properties, path)
        head, rest = path.split(".", 2)
        child = properties[head]
        return child if rest.nil?

        nested = view.resolve_or_self(child)
        return nil unless nested.is_a?(Hash) && nested["properties"].is_a?(Hash)

        property_at(nested["properties"], rest)
      end

      def discriminator_candidate(index, name, schema, pointer, max_depth)
        resolved = view.schema(view.resolve_or_self(schema), pointer: pointer)
        return unless resolved.is_a?(Hash) && !resolved["oneOf"] && !resolved["discriminator"]

        # The tag names the union at the level the union lives on; only the
        # fields it governs may sit an object further down. Looking for it at
        # the root, lazily, is what keeps a document of a thousand component
        # schemas from being walked in full to find the handful that have one.
        tag = property_entries(resolved, pointer, []).find { |field| enum_of(field).length > 1 }
        return unless tag

        tag_path = tag.fetch(:path)
        variants = enum_of(tag)
        conditional = conditional_fields(flatten_properties(resolved, pointer, max_depth), tag_path, variants)
        return if conditional.empty?

        {
          index: index,
          name: name,
          pointer: pointer,
          tag: tag_path,
          variants: variants,
          key: [tag_path.split(".").last, conditional.map { |field| field.fetch(:path).split(".").last }.sort],
          fields: conditional
        }
      end

      def discriminator_subjects
        subjects = component_schemas.call.map do |name, schema|
          [name, schema, "#{component_schemas_pointer}/#{view.escape(name)}", COMPONENT_DEPTH]
        end
        create = operations.find { |operation| operation.role == :create }
        if create&.request_schema
          subjects << [create.id, create.request_schema, "#{create.source.pointer}/requestBody", DISCRIMINATOR_DEPTH]
        end
        subjects.each_with_index.map { |subject, index| [index, *subject] }
      end

      def property_entries(schema, pointer, prefix)
        properties = view.object(schema["properties"], pointer: "#{pointer}/properties", what: "properties")
        properties.lazy.map do |name, field|
          field_pointer = "#{pointer}/properties/#{view.escape(name)}"
          {
            path: (prefix + [name.to_s]).join("."),
            schema: view.schema(view.resolve_or_self(field), pointer: field_pointer),
            pointer: field_pointer
          }
        end
      end

      def flatten_properties(schema, pointer, max_depth, prefix = [], depth = 0)
        entries = property_entries(schema, pointer, prefix).to_a
        return entries if depth >= max_depth

        entries + entries.flat_map do |entry|
          flatten_properties(
            entry.fetch(:schema), entry.fetch(:pointer), max_depth, entry.fetch(:path).split("."), depth + 1
          )
        end
      end

      def enum_of(field)
        view.list(field.fetch(:schema)["enum"], pointer: "#{field.fetch(:pointer)}/enum", what: "enum")
      end

      # Providers state the condition either as a formula (`type=card`) or as a
      # sentence naming the tag and the value ("Required when currency is UZS").
      # Both are the same evidence; only the second one needs the tag's own name
      # to keep an unrelated mention of the value from counting.
      #
      # Which values matched is reported, not just that some did: it is the rule
      # itself, and re-reading the description downstream to recover it is how
      # the two readings drift apart.
      def conditional_fields(fields, tag_path, enum_values)
        tag_name = Regexp.escape(tag_path.split(".").last)
        fields.filter_map do |field|
          next if field.fetch(:path) == tag_path

          description = field.fetch(:schema)["description"].to_s
          matched = enum_values.select do |value|
            text = Regexp.escape(value.to_s)
            description.match?(/(?:type\s*=\s*|when\s+|для\s+type\s*=\s*)#{text}/i) ||
              description.match?(/\b#{tag_name}\b[^.]{0,32}?\b#{text}\b/i)
          end
          next if matched.empty?

          { path: field.fetch(:path), pointer: field.fetch(:pointer), variants: matched }
        end
      end

      def detect_status_event_asymmetry(status_values, event_values)
        return if status_values.empty? || event_values.empty?

        event_states = event_values.map { |event| event.to_s.split(".").last }.uniq
        missing = status_values.reject { |status| event_states.include?(status.to_s) }
        return if missing.empty?

        diagnostics.add(
          "STATUS-ASYM-001", :warning,
          "Statuses without declared webhook events: #{missing.join(', ')}",
          details: { statuses: status_values, events: event_values, missing_events: missing }
        )
      end

      def detect_idempotency
        operations.select { |operation| operation.role == :create }.each do |operation|
          parameter = operation.parameters.find do |item|
            item.is_a?(Hash) && item["name"].to_s.match?(/idempoten/i)
          end
          next if parameter && parameter["required"] == true

          diagnostics.add(
            "IDEMP-001", :warning,
            parameter ? "Idempotency key is optional for money-changing operation #{operation.id}" : "No idempotency key is declared for money-changing operation #{operation.id}",
            pointer: operation.source.pointer,
            details: { declared: !parameter.nil?, required: parameter&.dig("required") == true }
          )
        end
      end

      def response_schema(response)
        view.body_schema(response, what: "response").first
      end
    end
  end
end
