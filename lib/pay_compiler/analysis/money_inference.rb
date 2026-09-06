# frozen_string_literal: true

require "bigdecimal"
require_relative "../money/currency_registry"

module PayCompiler
  module Analysis
    class MoneyInference
      Match = Data.define(:name, :schema, :pointer, :parent, :parent_pointer)
      CurrencyContract = Data.define(:label, :default, :allowed)
      # One place the document may state the unit, and how much weight it
      # carries. `explicit` is true only for text written about the amount
      # field itself; everything wider is evidence about the field, not a
      # statement of its contract, so it is recorded as an assumption.
      UnitSource = Data.define(:label, :text, :explicit)

      OBJECT_ROLES = {
        "value" => /\A(?:value|amount|minor_?units?|major_?units?|total|sum|price|net)\z/i,
        "currency" => /\A(?:currency|currency_?code|iso_?currency_?code|ccy)\z/i,
        "exponent" => /\A(?:exponent|scale|decimals?|decimal_?places|precision|fraction_?digits)\z/i
      }.freeze
      AMOUNT_PROPERTY = /\A(?:amount|sum|value)\z/i
      # `amount` and `sum` name money by themselves; `value` does not - it is
      # also the second half of every `{key, value}` metadata pair - so it is
      # only read as an amount where the document corroborates it.
      GENERIC_AMOUNT_PROPERTY = /\Avalue\z/i
      SCALAR_AMOUNT_TYPES = %w[integer number string].freeze
      # Unit vocabulary, matched against whole words. An unanchored `cents?`
      # also fires on "knowledgecenter", "percentage" and "recent", which is a
      # silent minor-unit guess made from a URL; the wider the text the search
      # reads, the more of those there are.
      MINOR_WORDS = /копей|\bkopecks?\b|minor[\s_-]*units?|\bcents?\b|\bcentavos?\b|\bpence\b|\bpenn(?:y|ies)\b|
                     smallest[\s_-]*(?:currency[\s_-]*)?units?|lowest[\s_-]*denomination|тиын|\btiyn\b/xi
      MAJOR_WORDS = /major[\s_-]*units?|whole[ ]currency[ ]units?|fractional[ ](?:form|digits)|
                     (?:\d+|one|two|three|four)[ ]decimal[ ]places?|selected[ ]currency|
                     цел(?:ых|ые)[ ](?:денеж|единиц)|tenge,?[ ]not[ ]tiyn/xi
      FRACTIONAL_PATTERN = /(?:\\d|\[0-9\]).*(?:\\\.|\[\.\]).*(?:\\d|\[0-9\])/m
      STRUCTURAL_KEYWORDS = %w[properties items allOf oneOf].freeze
    end
  end
end

require_relative "money_inference/schema_search"
require_relative "money_inference/currency_resolver"
require_relative "money_inference/representation_resolver"

module PayCompiler
  module Analysis
    class MoneyInference
      def initialize(document:, operations:, source_path:, diagnostics:, currency_registry: Money::CurrencyRegistry.new)
        @source_path = source_path
        @diagnostics = diagnostics
        @view = DocumentView.new(document, diagnostics: diagnostics)
        @search = SchemaSearch.new(operations: operations, view: @view)
        @currency_resolver = CurrencyResolver.new(
          view: @view,
          search: @search,
          currency_registry: currency_registry,
          diagnostics: diagnostics
        )
        @representation_resolver = RepresentationResolver.new(
          view: @view,
          search: @search,
          diagnostics: diagnostics,
          currency_resolver: @currency_resolver
        )
      end

      def call
        match, operation = search.amount_source
        return report_missing_amount unless match

        infer(match, operation)
      end

      private

      attr_reader :source_path, :diagnostics, :view, :search, :currency_resolver,
        :representation_resolver

      def infer(match, operation)
        schema = match.schema
        roles = search.money_object_roles(schema, match.pointer)
        type = view.type_of(schema, pointer: match.pointer) || inferred_object_type(schema)
        currency = currency_resolver.contract(match, schema, operation, roles)
        fixed_currency = currency.allowed.one? ? currency.allowed.first : "UNKNOWN"
        provider_scale, representation, factor, decision, evidence, amount_representation =
          representation_resolver.resolve(
            type, schema, unit_sources(match, operation), roles, match.pointer, fixed_currency
          )

        source = Domain::Source.new(path: source_path, pointer: match.pointer)
        minimum = view.number(schema["minimum"], pointer: match.pointer, what: "minimum")
        provenance = Domain::Provenance.new(
          rule: decision == :explicit ? "MONEY-UNIT-001" : "MONEY-UNIT-UNRESOLVED",
          decision: decision,
          source: source,
          evidence: evidence.merge(type: type, currency: currency.label, minimum: minimum)
        )

        report_unit(match, decision, evidence, currency.label, provider_scale, representation, factor)

        platform_minimum = minimum && factor ? (BigDecimal(minimum.to_s) / factor).to_s("F") : nil
        platform_minimum = normalize_decimal(platform_minimum)
        format = representation_resolver.format_for(
          representation,
          match,
          schema,
          roles,
          amount_representation,
          currency
        )

        {
          request_field: match.name,
          source_pointer: match.pointer,
          currency: currency.label,
          allowed_currencies: currency.allowed,
          default_currency: currency.default,
          platform_scale: :major,
          platform_representation: :decimal,
          provider_scale: provider_scale,
          provider_representation: representation,
          factor: factor,
          provider_minimum: minimum,
          platform_minimum: platform_minimum,
          dynamic: provider_scale == :dynamic,
          provenance: provenance
        }.merge(format).freeze
      end

      def description_of(schema, pointer)
        view.text(schema["description"], pointer: pointer, what: "description")
      end

      # Every place this document states a unit, strongest first. Providers put
      # the sentence wherever it suited them: Adyen on the field, Paddle on the
      # enclosing schema, others once in the API description and nowhere else.
      # Reading only the field's own description is how a document that says
      # "minor units" three hundred times still blocks on the unit.
      #
      # Only the first source settles the question by itself. The rest say the
      # same thing about a wider subject, which is evidence, not a contract, so
      # they are honoured as an assumption the operator can overrule.
      def unit_sources(match, operation)
        pointer = operation.source&.pointer.to_s
        node = operation_node(pointer)
        body = view.object(view.resolve_or_self(node["requestBody"]), pointer: "#{pointer}/requestBody", what: "requestBody")
        [
          unit_source("the description of #{match.name}", true, description_of(match.schema, match.pointer)),
          unit_source("a vendor extension on #{match.name}", false, extension_text(match.schema)),
          unit_source(
            "the description of the schema around #{match.name}", false,
            view.text(match.parent["title"], pointer: match.parent_pointer, what: "title"),
            description_of(match.parent, match.parent_pointer)
          ),
          unit_source(
            "the description of #{operation.id}", false,
            operation.summary,
            view.text(node["description"], pointer: pointer, what: "description"),
            view.text(body["description"], pointer: "#{pointer}/requestBody", what: "description")
          ),
          unit_source("a tag description of #{operation.id}", false, *tag_texts(node, pointer)),
          unit_source("the API description", false, view.text(info["description"], pointer: "#/info", what: "description"))
        ].reject { |candidate| candidate.text.empty? }
      end

      def unit_source(label, explicit, *texts)
        UnitSource.new(label: label, text: texts.compact.join(" ").strip, explicit: explicit)
      end

      def info
        view.object(view.document.is_a?(Hash) ? view.document["info"] : nil, pointer: "#/info", what: "info")
      end

      def operation_node(pointer)
        return {} if pointer.empty?

        view.object(view.at(pointer), pointer: pointer, what: "operation")
      rescue DocumentView::UnresolvedReference, DocumentView::CircularReference
        {}
      end

      def tag_texts(node, pointer)
        names = view.list(node["tags"], pointer: "#{pointer}/tags", what: "tags").map(&:to_s)
        return [] if names.empty?

        declared = view.list(view.document.is_a?(Hash) ? view.document["tags"] : nil, pointer: "#/tags", what: "tags")
        declared.filter_map do |tag|
          tag["description"] if tag.is_a?(Hash) && names.include?(tag["name"].to_s)
        end
      end

      # A vendor extension is how an SDK generator is told what the prose left
      # out, so its key and value are read as one sentence: `x-amount-in-minor-units`
      # names the unit in the key, not in the value.
      def extension_text(schema)
        schema.filter_map do |key, value|
          next unless key.to_s.start_with?("x-") && (value.is_a?(String) || value.is_a?(Numeric) || value == true)

          "#{key.to_s.tr('-_', '  ')} #{value}"
        end.join("; ")
      end

      def report_unit(match, decision, evidence, currency, provider_scale, representation, factor)
        if decision != :explicit
          diagnostics.add(
            "MONEY-UNIT-UNRESOLVED", :error,
            unresolved_unit_message(match, evidence),
            pointer: match.pointer,
            details: evidence
          )
        else
          diagnostics.add(
            "MONEY-UNIT-001", :info,
            "Inferred #{match.name} as #{currency} #{provider_scale} #{representation}; scale factor #{factor}",
            pointer: match.pointer,
            details: evidence.merge(factor: factor)
          )
        end
      end

      # The finding is the same either way - the amount field does not state its
      # own unit - so it keeps one code. What changed is whether the document
      # says it anywhere else: when it does, the message names the place, and
      # the decision layer turns that reading into a recorded assumption.
      def unresolved_unit_message(match, evidence)
        assumed = evidence[:assumed_unit]
        return "Cannot safely infer whether #{match.name} uses major or minor currency units" unless assumed

        "#{match.name} does not state its own currency unit; #{evidence[:evidence_source]} states #{assumed} units"
      end

      def inferred_object_type(schema)
        schema["properties"] ? "object" : nil
      end

      def normalize_decimal(value)
        return unless value
        return value.delete_suffix(".0") if value.end_with?(".0")

        value
      end

      # Nothing in the document carries an amount: no create request body field
      # and no response field the status poll could read one back from. Every
      # later stage then has nothing to lower, so the generated integration
      # moves no money at all. That used to be silent, and emission discovered
      # it as a missing exponent table and refused to write anything. It is a
      # finding about the specification, so it is reported here, at the stage
      # that looked, and it blocks release without withholding the artifacts
      # that explain why.
      def report_missing_amount
        diagnostics.add(
          "MONEY-UNIT-UNRESOLVED", :error,
          "No operation declares an amount field, so the compiler has no money contract to encode or decode",
          pointer: nil,
          details: { source: source_path }
        )
        unknown_mapping
      end

      def unknown_mapping
        {
          request_field: nil,
          currency: "UNKNOWN",
          allowed_currencies: [].freeze,
          default_currency: nil,
          platform_scale: :major,
          platform_representation: :decimal,
          provider_scale: :unknown,
          provider_representation: :unknown,
          factor: nil,
          provider_minimum: nil,
          platform_minimum: nil,
          dynamic: false,
          provenance: nil
        }.freeze
      end
    end
  end
end
