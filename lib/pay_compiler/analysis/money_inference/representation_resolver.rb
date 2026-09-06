# frozen_string_literal: true

module PayCompiler
  module Analysis
    class MoneyInference
      class RepresentationResolver
        def initialize(view:, search:, diagnostics:, currency_resolver:)
          @view = view
          @search = search
          @diagnostics = diagnostics
          @currency_resolver = currency_resolver
        end

        def resolve(type, schema, sources, roles, pointer, currency)
          return object_representation(schema, roles, sources, pointer) if roles

          unit, decision, evidence = unit_from(sources)

          # The field's own structure outranks prose written about anything
          # wider: a pattern that admits a decimal point, or a step smaller than
          # one unit, is the contract itself rather than a description of it.
          if type == "string" && !rules_out_a_decimal?(unit) && (signal = decimal_string_evidence(schema, pointer))
            return [:major, :decimal_string, 1, :explicit, { signal: signal }, nil]
          end
          if type == "number" && unit.nil? && decimal_places_from_multiple_of(schema["multipleOf"])&.positive?
            return [:major, :decimal, 1, :explicit, { signal: "multipleOf smaller than one unit" }, nil]
          end
          if decision == :explicit
            return [:major, :decimal_string, 1, :explicit, evidence, nil] if type == "string" && unit == :major

            if %w[integer number].include?(type)
              return [:major, type == "integer" ? :integer : :decimal, 1, :explicit, evidence, nil] if unit == :major

              factor = currency_resolver.factor(currency)
              return [factor ? :minor : :dynamic, :integer, factor, :explicit, evidence, nil] if unit == :minor
            end
          end

          # Whatever is left is a question. An assumption is recorded on that
          # question rather than applied here, so the value reaches the mappings
          # through the same path as an operator's recorded answer and a lock
          # always wins.
          assumed = assumable?(type, unit) && decision == :assumed
          [
            :unknown, representation_name(type), nil, assumed ? :assumed : :unresolved,
            assumed ? evidence.merge(assumed_unit: unit.to_s) : evidence, nil
          ]
        end

        def format_for(representation, match, schema, roles, amount_representation, currency)
          return {} unless representation == :object || representation == :decimal_string
          return decimal_format(match, schema) unless representation == :object

          object_format(match, schema, roles, amount_representation, currency)
        end

        private

        attr_reader :view, :search, :diagnostics, :currency_resolver

        # The strongest source that names a unit decides; the caller passed them
        # in priority order. A source that names both vocabularies decides
        # nothing - the two readings are of one text, so neither outranks the
        # other - and the compiler asks instead of picking a side.
        def unit_from(sources)
          sources.each do |source|
            minor = source.text[MINOR_WORDS]
            major = source.text[MAJOR_WORDS]
            next if minor.nil? && major.nil?

            found = { evidence_source: source.label }
            if minor && major
              return [
                :contradictory, :unresolved,
                found.merge(
                  signal: "contradictory unit vocabulary",
                  minor_excerpt: around(source.text, minor),
                  major_excerpt: around(source.text, major),
                  excerpt: "#{around(source.text, minor)} … #{around(source.text, major)}"
                )
              ]
            end

            unit = minor ? :minor : :major
            return [
              unit, source.explicit ? :explicit : :assumed,
              found.merge(signal: "#{unit}-unit vocabulary", excerpt: around(source.text, minor || major))
            ]
          end
          [nil, :unresolved, { signal: "no reliable unit evidence", excerpt: truncate(sources.map(&:text).join(" ")) }]
        end

        # A unit the decision layer can actually apply. It rewrites the scale
        # and the factor; it cannot rewrite the wire form, so an assumed minor
        # unit on a string amount would turn a decimal string into an integer
        # and is refused here rather than assumed and mis-applied later.
        def assumable?(type, unit)
          return unit == :major if type == "string"

          %w[integer number].include?(type) && %i[major minor].include?(unit)
        end

        # Prose that says minor units, or says both, leaves no room for a
        # decimal reading. A fractional pattern beside it is a disagreement
        # between two readings of the field, not a tie-break.
        def rules_out_a_decimal?(unit)
          unit == :minor || unit == :contradictory
        end

        # The sentence around the matched word, not the first 180 characters of
        # a specification's front matter: the excerpt is what the question
        # quotes back, so it has to contain the evidence.
        def around(text, word, span = 160)
          start = [text.index(word).to_i - (span / 3), 0].max
          truncate(text[start, span], span)
        end

        def truncate(text, limit = 180)
          value = text.to_s.gsub(/\s+/, " ").strip
          value.length > limit ? "#{value[0, limit]}…" : value
        end

        def decimal_format(match, schema, pointer: match.pointer)
          pattern = pattern_of(schema, pointer)
          places = decimal_places_from_pattern(pattern) ||
            decimal_places_from_multiple_of(schema["multipleOf"])
          return { decimal_places: places } unless places.nil?
          # With no provider string constraint, the reviewed currency registry
          # remains the contract for decimal width. A present-but-variable
          # provider pattern is different: it constrains the wire spelling but
          # does not select one admissible spelling, so falling back to the ISO
          # exponent would silently choose for the provider.
          return {} if pattern.to_s.empty?

          diagnostics.add(
            "MONEY-FORMAT-UNRESOLVED", :warning,
            "Cannot derive a fixed number of decimal places for #{match.name}; the encoded amount may not satisfy the provider format",
            pointer: pointer,
            details: {
              pattern: pattern,
              multiple_of: schema["multipleOf"],
              example: schema["example"],
              format: schema["format"]
            }
          )
          { format_unresolved: true }
        end

        def pattern_of(schema, pointer = nil)
          view.text(schema["pattern"], pointer: pointer, what: "pattern")
        end

        def decimal_places_from_pattern(pattern)
          text = pattern.to_s
          return nil if text.empty?

          quantified = text[/\\\.(?:\\d|\[0-9\])\{(\d+)(?:,(\d+))?\}/m, 0]
          if quantified
            low = Regexp.last_match(1).to_i
            high = Regexp.last_match(2)
            return high.nil? || high.to_i == low ? low : nil
          end

          literal = text[/\\\.((?:\\d|\[0-9\])+)/m, 1]
          return nil if literal.nil?

          count = literal.scan(/\\d|\[0-9\]/).length
          count.positive? ? count : nil
        end

        def decimal_places_from_multiple_of(value)
          return nil if value.nil?

          decimal = BigDecimal(value.to_s)
          return nil unless decimal.positive?

          digits = decimal.to_s("F").split(".").last.to_s.sub(/0+\z/, "")
          digits.empty? ? 0 : digits.length
        rescue ArgumentError, TypeError
          nil
        end

        def decimal_string_evidence(schema, pointer = nil)
          return "pattern with a fractional part" if pattern_of(schema, pointer).to_s.match?(FRACTIONAL_PATTERN)

          places = decimal_places_from_multiple_of(schema["multipleOf"])
          return "multipleOf smaller than one unit" if places&.positive?

          nil
        end

        def object_format(match, schema, roles, amount_representation, currency)
          return {} if roles.nil? || amount_representation.nil?

          amount_schema = search.object_amount_schema(schema, roles, match.pointer)
          amount_pointer = search.object_member_pointer(match.pointer, roles, "value")

          format = {
            object_fields: roles,
            amount_representation: amount_representation,
            default_currency: currency.default,
            default_exponent: object_exponent(match, schema, roles)
          }
          if amount_representation == :decimal_string
            format.merge!(decimal_format(match, amount_schema, pointer: amount_pointer))
          end
          format
        end

        def object_exponent(match, schema, roles)
          return nil unless roles.key?("exponent")

          exponent_pointer = search.object_member_pointer(match.pointer, roles, "exponent")
          properties = view.object(schema["properties"], pointer: "#{match.pointer}/properties", what: "properties")
          exponent_schema = view.schema(view.resolve_or_self(properties[roles.fetch("exponent")]), pointer: exponent_pointer)
          exponent = declared_exponent(exponent_schema)
          if exponent.nil?
            diagnostics.add(
              "MONEY-EXPONENT-UNRESOLVED", :warning,
              "Money object #{match.name} declares no compile-time exponent; the platform operation must supply one at runtime",
              pointer: exponent_pointer,
              details: { minimum: exponent_schema["minimum"], maximum: exponent_schema["maximum"] }
            )
          end
          exponent
        end

        def declared_exponent(schema)
          candidate = schema["const"]
          candidate = schema["minimum"] if candidate.nil? && schema["minimum"] == schema["maximum"]
          return nil if candidate.nil?

          Integer(candidate)
        rescue ArgumentError, TypeError
          nil
        end

        def object_representation(schema, roles, sources, pointer)
          amount = search.object_amount_schema(schema, roles, pointer)
          amount_pointer = search.object_member_pointer(pointer, roles, "value")
          amount_type = view.type_of(amount, pointer: amount_pointer)
          member = UnitSource.new(
            label: "the description of #{roles.fetch('value')}",
            text: view.text(amount["description"], pointer: amount_pointer, what: "description").to_s,
            explicit: true
          )
          unit, decision, evidence = unit_from([member] + sources)
          fields = { signal: "money object", fields: roles, amount_type: amount_type }

          if roles.key?("exponent")
            carried = fields.merge(signal: "money object carrying its own exponent")
            return resolved_object(carried, :dynamic, nil, :integer_scaled, roles, pointer)
          end

          # A money object's wire form is read off its members, and the decision
          # layer answers with one word: it can restate the scale, it cannot
          # rebuild the object. So an object is resolved from its own text or
          # left open; there is nothing here an assumption could safely apply.
          unit = nil if decision == :assumed

          case amount_type
          when "string"
            signal = decimal_string_evidence(amount, amount_pointer) unless rules_out_a_decimal?(unit)
            signal ||= "decimal string beside a currency code" if unit == :major
            return object_unresolved(fields, evidence, pointer) if signal.nil?

            resolved_object(fields.merge(signal: signal), :major, 1, :decimal_string, roles, pointer)
          when "number"
            if unit == :major
              return resolved_object(fields.merge(signal: "major-unit vocabulary"), :major, 1, :decimal, roles, pointer)
            end
            if unit == :minor
              return resolved_object(fields.merge(signal: "minor-unit vocabulary"), :dynamic, nil, :integer_minor, roles, pointer)
            end
            if unit.nil? && decimal_places_from_multiple_of(amount["multipleOf"])&.positive?
              return resolved_object(
                fields.merge(signal: "multipleOf smaller than one unit"),
                :major,
                1,
                :decimal,
                roles,
                pointer
              )
            end

            object_unresolved(fields, evidence, pointer)
          when "integer"
            if unit == :minor
              return resolved_object(fields.merge(signal: "minor-unit vocabulary"), :dynamic, nil, :integer_minor, roles, pointer)
            end
            if unit == :major
              return resolved_object(fields.merge(signal: "major-unit vocabulary"), :major, 1, :integer_major, roles, pointer)
            end

            object_unresolved(fields, evidence, pointer)
          else
            object_unresolved(fields, evidence, pointer)
          end
        end

        def resolved_object(evidence, scale, factor, amount_representation, roles, pointer)
          diagnostics.add(
            "MONEY-OBJECT-001", :info,
            "Recognised a money object with fields #{roles.map { |role, name| "#{role}=#{name}" }.join(', ')}; " \
              "the amount is encoded as #{amount_representation}",
            pointer: pointer,
            details: evidence.merge(scale: scale, factor: factor)
          )
          [scale, :object, factor, :explicit, evidence, amount_representation]
        end

        def object_unresolved(fields, evidence, pointer)
          read = evidence.slice(:excerpt, :evidence_source, :minor_excerpt, :major_excerpt)
          diagnostics.add(
            "MONEY-OBJECT-UNRESOLVED", :warning,
            "Recognised a money object, but the amount member states no unit and no fixed width",
            pointer: pointer,
            details: fields.merge(read)
          )
          [:unknown, :object, nil, :unresolved, fields.merge(read).merge(signal: "money object with an unresolved amount"), nil]
        end

        def representation_name(type)
          case type
          when "integer" then :integer
          when "number" then :decimal
          when "string" then :decimal_string
          when "object" then :object
          else :unknown
          end
        end
      end
    end
  end
end
