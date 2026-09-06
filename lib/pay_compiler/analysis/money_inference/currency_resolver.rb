# frozen_string_literal: true

module PayCompiler
  module Analysis
    class MoneyInference
      class CurrencyResolver
        def initialize(view:, search:, currency_registry:, diagnostics:)
          @view = view
          @search = search
          @currency_registry = currency_registry
          @diagnostics = diagnostics
        end

        def contract(match, amount_schema, operation, roles)
          holder = roles ? amount_schema : match.parent
          holder_pointer = roles ? match.pointer : match.parent_pointer
          name = roles ? roles.fetch("currency") : "currency"
          properties = view.object(holder["properties"], pointer: "#{holder_pointer}/properties", what: "properties")
          currency_pointer = "#{holder_pointer}/properties/#{view.escape(name)}"
          currency_schema = view.schema(view.resolve_or_self(properties[name]), pointer: currency_pointer)

          allowed, default = declared_currency_contract(currency_schema, currency_pointer)
          evidence = operation.summary.to_s.scan(/\b[A-Z]{3}\b/).select do |code|
            currency_registry.known?(code)
          end.uniq
          label = if allowed.one?
                    allowed.first
                  elsif allowed.any?
                    "MULTI"
                  elsif default
                    default
                  elsif evidence.one?
                    evidence.first
                  else
                    "UNKNOWN"
                  end

          report_contested(allowed.empty? ? [label] : allowed, currency_pointer)
          CurrencyContract.new(label: label, default: default, allowed: allowed)
        end

        def factor(currency)
          exponent = currency_registry.exponent(currency)
          exponent && (10**exponent)
        end

        private

        attr_reader :view, :search, :currency_registry, :diagnostics

        # A currency this specification names whose minor-unit exponent the
        # industry does not agree on. There is no reading of the document that
        # settles it and no safe side to guess on - one of the two answers is a
        # hundredfold error on every transfer - so the compiler asks, and holds
        # the release until somebody answers. The question is raised once per
        # currency, on the currency_exponent axis.
        #
        # ponytail: only currencies this specification actually names are asked
        # about. A document with an open currency set gets no question - the
        # contested currency is simply missing from the emitted table and the
        # generated service refuses it at run time, which is the safe end of
        # the trade. Ask about the whole contested set when a corpus
        # specification turns out to accept one without declaring it.
        def report_contested(currencies, pointer)
          currencies.uniq.each do |currency|
            candidates = currency_registry.candidates(currency)
            next unless candidates

            diagnostics.add(
              "MONEY-EXPONENT-CONTESTED-001", :error,
              "Minor-unit exponent of #{currency} is not settled by ISO 4217; payment APIs document it both ways",
              pointer: pointer,
              details: { currency: currency, candidates: candidates }
            )
          end
        end

        def declared_currency_contract(schema, pointer)
          enum_declared = schema.key?("enum")
          const_declared = schema.key?("const")
          enum = enum_declared ? view.list(schema["enum"], pointer: "#{pointer}/enum", what: "enum") : []
          constant = schema["const"] if const_declared
          invalid = (enum + (const_declared ? [constant] : [])).filter_map do |value|
            reason = invalid_currency_reason(value)
            { value: value, reason: reason } if reason
          end
          if enum_declared && enum.empty?
            invalid << { value: [], reason: "currency enum must contain at least one value" }
          end
          if enum_declared && const_declared && !enum.include?(constant)
            invalid << { value: constant, reason: "currency const must also be admitted by enum" }
          end
          unless invalid.empty?
            diagnostics.add(
              "MONEY-CURRENCY-INVALID", :error,
              "Currency enum/const contains values that are not exact registered uppercase currency codes",
              pointer: pointer,
              details: { invalid_values: invalid }
            )
          end

          allowed = if const_declared
                      invalid_currency_reason(constant).nil? && (!enum_declared || enum.include?(constant)) ? [constant] : []
                    else
                      enum.select { |value| invalid_currency_reason(value).nil? }
                    end
          allowed = allowed.uniq.sort.freeze
          default = if const_declared
                      allowed.first
                    elsif allowed.one?
                      allowed.first
                    end
          [allowed, default]
        end

        def invalid_currency_reason(value)
          return "currency code must be a string" unless value.is_a?(String)
          return "currency code must use exactly three uppercase ASCII letters" unless value.match?(/\A[A-Z]{3}\z/)
          return "currency code has no registered minor-unit exponent" unless currency_registry.known?(value)

          nil
        end
      end
    end
  end
end
