# frozen_string_literal: true

module PayCompiler
  module Emission
    module ContextParts
      class MoneyContract
        OPCODES = {
          "scale" => "integer",
          "scale_currency" => "integer",
          "round_integer" => "integer",
          "format_decimal" => "decimal_string",
          "preserve_decimal" => "decimal",
          "money_object" => "object"
        }.freeze
        DEFAULT_OBJECT_FIELDS = {
          "value" => "value",
          "currency" => "currency",
          "exponent" => "exponent"
        }.freeze
        ROUNDING_MODES = %w[up down half_up half_down half_even ceiling floor banker].freeze
        FALLBACK_FIXTURE_CURRENCY = "USD"

        attr_reader :money_encoding, :currency_exponents

        def initialize(money:, mir:, schema:, create_operation:, diagnostics:, normalizer:)
          @money = money
          @mir = mir
          @schema = schema
          @create_operation = create_operation
          diagnostics_unresolved = Array(diagnostics).any? do |diagnostic|
            Support.read(diagnostic, :code, default: nil).to_s == "MONEY-FORMAT-UNRESOLVED"
          end
          @currency_registry = Money::CurrencyRegistry.new
          @money_encoding = Domain::Immutable.deep_freeze(build_money_encoding)
          @money_format_unresolved = diagnostics_unresolved || money_encoding["format_unresolved"] == true
          # A lowered money instruction must carry its own exponent table: the
          # backend scales real money by it, and a conversion that states no
          # scale is a conversion nobody reviewed. An *absent* instruction is a
          # different fact — the specification named no amount, or named one
          # whose unit stayed unresolved — and it is reported as a diagnostic
          # during analysis, not by refusing to write the artifacts that explain
          # it. In that case the exponents come from the reviewed ISO 4217
          # registry, which is published data rather than a guess.
          declared_exponents = money_encoding["currency_exponents"]
          if mir.required? && !money_encoding.empty? &&
              (!declared_exponents.is_a?(Hash) || declared_exponents.empty?)
            raise InvalidCompilation, "MIR money encoding requires an explicit currency exponent table"
          end
          exponent_source = declared_exponents ||
            @currency_registry.table(overrides: Support.read(money, :recorded_exponents, default: nil))
          @currency_exponents = normalizer.currency_exponents(exponent_source)
          if mir.required? && declared_exponents && @currency_exponents != declared_exponents
            raise InvalidCompilation, "MIR currency exponent table is invalid"
          end
          freeze
        end

        # A specification may declare both spellings, and the platform may add
        # its own floor on top. The TIGHTEST bound wins and the exclusivity
        # flag follows whichever one that is; letting the exclusive spelling
        # win unconditionally published a floor below the declared one and let
        # an under-minimum payout reach the provider.
        def minimum_amount
          exclusive = numeric_bound(:exclusiveMinimum)
          inclusive = inclusive_minimum
          return inclusive unless exclusive
          return exclusive if inclusive.nil? || BigDecimal(exclusive) >= BigDecimal(inclusive)

          inclusive
        end

        # ponytail: the bound is exact in the compiled contract, but the
        # generated fixtures still sit on it - fixture_renderer.rb and
        # conformance/harness/sample_data.rb take `minimum_amount` as an
        # acceptable amount. A specification with an exclusive floor and no
        # example above it therefore emits a fixture its own service refuses,
        # loudly. Give those two callers "the floor plus one encodable step"
        # when a corpus specification actually declares an exclusive minimum.
        def minimum_amount_exclusive?
          exclusive = numeric_bound(:exclusiveMinimum)
          return minimum_amount == exclusive if exclusive

          exclusive_bound?(:exclusiveMinimum, :minimum)
        end

        # Same rule as the floor, mirrored: for a ceiling the tighter bound is
        # the lower one.
        def maximum_amount
          exclusive = numeric_bound(:exclusiveMaximum)
          inclusive = scale_provider_bound(request_constraint(%w[amount], :maximum))
          return inclusive unless exclusive
          return exclusive if inclusive.nil? || BigDecimal(exclusive) <= BigDecimal(inclusive)

          inclusive
        end

        def maximum_amount_exclusive?
          exclusive = numeric_bound(:exclusiveMaximum)
          return maximum_amount == exclusive if exclusive

          exclusive_bound?(:exclusiveMaximum, :maximum)
        end

        # The declared step, in platform units. JSON Schema requires a positive
        # number; anything else states nothing and is left uncompiled rather
        # than turned into a division by zero in the generated service.
        def amount_multiple_of
          raw = request_constraint(%w[amount], :multipleOf)
          return nil unless raw.is_a?(Numeric) && raw.positive?

          scale_provider_bound(raw)
        end

        def money_scale
          from_mir = money_encoding["scale"]
          return from_mir if from_mir
          return "1.0" unless money_encoding.empty?

          explicit = Support.read(money, :factor, :multiplier, :multiply_by, :scale_factor, default: nil)
          return Support.decimal_string(explicit) if explicit

          exponent = Support.read(money, :exponent, :scale_exponent, :exp, default: nil)
          return Support.decimal_string(10**Integer(exponent)) unless exponent.nil?

          from_unit = Support.read(money, :from_unit, :source_unit, :platform_unit).to_s.downcase
          to_unit = Support.read(money, :to_unit, :target_unit, :provider_unit).to_s.downcase
          unless from_unit.empty? && to_unit.empty?
            raise InvalidCompilation, "money unit conversion requires a lowered MIR instruction"
          end

          "1.0"
        rescue InvalidCompilation
          raise
        rescue ArgumentError, TypeError
          "1.0"
        end

        def money_representation
          from_mir = money_encoding["representation"]
          return from_mir if from_mir

          value = Support.read(
            money,
            :provider_representation,
            :to_representation,
            :target_representation,
            :representation,
            :repr,
            default: nil
          )
          normalized = value.to_s.downcase
          return "integer" if normalized.match?(/int|minor/)
          return "decimal_string" if normalized.match?(/string/)
          return "decimal" if normalized.match?(/decimal|number/)

          BigDecimal(money_scale) == 1 ? "decimal_string" : "integer"
        rescue InvalidCompilation
          raise
        rescue ArgumentError
          "integer"
        end

        def money_decimal_places
          value = money_encoding["decimal_places"]
          value.nil? ? nil : Integer(value)
        rescue ArgumentError, TypeError
          nil
        end

        def money_rounding
          value = money_encoding["rounding"].to_s
          ROUNDING_MODES.include?(value) ? value.to_sym : :half_up
        end

        def money_object_fields
          fields = money_encoding["object_fields"]
          fields.is_a?(Hash) && !fields.empty? ? fields : DEFAULT_OBJECT_FIELDS
        end

        def money_amount_representation
          value = money_encoding["amount_representation"].to_s
          return value unless value.empty?

          money_object_fields.key?("exponent") ? "integer_scaled" : "integer_minor"
        end

        def money_object_scaled?
          !%w[decimal_string decimal].include?(money_amount_representation)
        end

        def money_currency_path
          value = money_encoding["currency_path"].to_s
          value.empty? ? "currency" : value
        end

        def money_exponent_path
          value = money_encoding["exponent_path"].to_s
          value.empty? ? nil : value
        end

        def money_default_exponent
          value = money_encoding["default_exponent"]
          value.nil? ? nil : Integer(value)
        rescue ArgumentError, TypeError
          nil
        end

        def money_default_currency
          value = money_encoding["default_currency"].to_s
          value.empty? ? nil : value
        end

        def platform_currency
          lowered = money_encoding["platform_currency"].to_s.upcase
          return lowered if lowered.match?(/\A[A-Z]{3}\z/)

          explicit = Support.read(money, :platform_currency, default: nil).to_s.upcase
          return explicit if explicit.match?(/\A[A-Z]{3}\z/)

          declared = currencies
          declared.one? ? declared.first : nil
        end

        def money_format_unresolved?
          @money_format_unresolved
        end

        # Mirrors the guard compiled into the service: it refuses to encode when
        # the provider wants a fixed-width decimal string and no declaration
        # fixes the width. The width the compiler cannot derive is a fact about
        # the specification, so it is reported and carried into the generated
        # code - not a reason to withhold the code that reports it.
        def money_width_unresolved?
          return false unless money_format_unresolved? && money_decimal_places.nil?

          money_representation == "decimal_string" ||
            (money_representation == "object" && money_amount_representation == "decimal_string")
        end

        # A generated fixture has to spend exactly one currency, and every
        # candidate for it can legitimately be absent. The platform's nominal
        # Money currency comes first, because the fixture drives a platform
        # operation; a provider that publishes a closed currency list narrows
        # the choice, because a fixture the provider would reject proves
        # nothing. When neither side names one, the reviewed registry answers:
        # its exponents are published ISO 4217 data, so the fixture still
        # encodes an amount whose scale someone can check, and the compiler
        # still writes the artifacts that say the currency was never declared.
        # Every currency the provider accepts carries a minor-unit exponent
        # nobody has established yet, so this compilation can encode none of
        # them. The generated service refuses all of them too, and the release
        # is blocked on MONEY-EXPONENT-CONTESTED-001 until an operator records
        # the exponent on the currency_exponent axis.
        def money_currency_unresolved?
          currencies.any? && currencies.none? { |code| currency_exponents.key?(code) }
        end

        def fixture_currency(hint = nil)
          declared = [platform_currency, hint, money_default_currency, currencies.first]
            .compact
            .map { |value| value.to_s.upcase }
            .find { |code| admissible_fixture_currency?(code) }
          return declared if declared

          # When every declared currency is contested and unanswered, the fixture
          # still names one the provider declared: the bundle is release-blocked
          # on MONEY-EXPONENT-CONTESTED-001 and exists to explain the blockage,
          # so it must not also disagree with itself about which currency the
          # service accepts. The last two candidates only apply to a provider
          # that declared no currency at all.
          currencies.find { |code| currency_exponents.key?(code) } ||
            (currency_exponents.key?(FALLBACK_FIXTURE_CURRENCY) ? FALLBACK_FIXTURE_CURRENCY : currency_exponents.keys.min)
        end

        def encode_money(value, attributes = nil)
          amount = Money::Amount.new(value)
          currency = runtime_currency(attributes)
          amount.scaled_integer(10**currency_exponent(currency))
          case money_representation
          when "integer"
            amount.scaled_integer(integer_factor(currency))
          when "decimal_string"
            amount.fixed_decimal(decimal_places_for!(currency))
          when "object"
            encode_money_object(amount, currency)
          when "decimal"
            amount.decimal
          else
            raise Money::InvalidAmount, "money representation is unresolved"
          end
        end

        def decode_money(value, attributes = nil)
          return decode_money_object(value) if value.is_a?(Hash)

          divisor = money_encoding["opcode"] == "scale_currency" ?
            BigDecimal(10)**currency_exponent(runtime_currency(attributes)) : money_divisor
          (decimal_amount(value) / divisor).to_s("F")
        end

        def amount_pattern
          request_constraint(%w[amount], :pattern)
        end

        def currencies
          # An explicit empty list in MIR is meaningful: analysis rejected or
          # found no closed provider allowlist. Falling through to the raw
          # request schema would reintroduce values that lowering deliberately
          # discarded, including malformed enum entries.
          if money_encoding.key?("allowed_currencies")
            return Array(money_encoding["allowed_currencies"]).map { |value| value.to_s.upcase }.sort
          end

          mapped = Array(Support.read(money, :allowed_currencies, default: [])).map { |value| value.to_s.upcase }
          return mapped.sort unless mapped.empty?

          declared = Array(request_constraint(%w[currency], :enum))
          declared = Array(nested_currency_enum) if declared.empty?
          declared.map { |value| value.to_s.upcase }.sort
        end

        def nested_currency_enum
          path = schema.field_path(create_operation&.request_schema, %w[currency])
          return nil if path.nil? || path == "currency"

          request_constraint(path.split("."), :enum)
        end

        private

        attr_reader :money, :mir, :schema, :create_operation

        def admissible_fixture_currency?(code)
          code.match?(/\A[A-Z]{3}\z/) &&
            (currencies.empty? || currencies.include?(code)) &&
            currency_exponents.key?(code)
        end

        def request_constraint(path, *keys)
          schema.constraint(create_operation&.request_schema, path, *keys)
        end

        # OpenAPI has two spellings for an exclusive bound and the same document
        # may use either. In 3.1 (JSON Schema 2020-12) `exclusiveMinimum` is a
        # number that carries the bound itself; in 3.0 and Swagger 2.0 it is a
        # boolean that makes the neighbouring `minimum` strict, and on its own
        # it states nothing. Both compile to the same refusal - reading only the
        # numeric form silently accepts the one amount the provider forbids.
        def exclusive_bound?(exclusive_key, inclusive_key)
          exclusive = request_constraint(%w[amount], exclusive_key)
          return true if exclusive.is_a?(Numeric)

          exclusive == true && !request_constraint(%w[amount], inclusive_key).nil?
        end

        def inclusive_minimum
          explicit = Support.read(
            money,
            :operation_minimum,
            :platform_minimum,
            :minimum_major,
            :target_minimum,
            default: nil
          )
          return Support.decimal_string(explicit, default: nil) if explicit

          scale_provider_bound(request_constraint(%w[amount], :minimum))
        end

        def numeric_bound(key)
          raw = request_constraint(%w[amount], key)
          raw.is_a?(Numeric) ? scale_provider_bound(raw) : nil
        end

        def scale_provider_bound(raw)
          return nil unless raw

          factor = BigDecimal(money_scale)
          return nil if factor.zero?

          (BigDecimal(raw.to_s) / factor).to_s("F")
        rescue ArgumentError
          nil
        end

        def build_money_encoding
          instruction = mir.instructions(:create_request).find { |item| OPCODES.key?(mir.opcode(item)) }
          return {} unless instruction

          opcode = mir.opcode(instruction)
          arguments = mir.arguments(instruction)
          representation = OPCODES.fetch(opcode)
          fields = object_fields_for(representation, arguments)
          {
            "opcode" => opcode,
            "representation" => representation,
            "amount_representation" => mir_amount_representation(representation, arguments, fields),
            "scale" => mir_scale(opcode, arguments),
            "rounding" => Support.read(arguments, :rounding, default: "half_even").to_s,
            "decimal_places" => mir_decimal_places(representation, arguments),
            "object_fields" => fields,
            "exponent_path" => mir_exponent_path(representation, arguments),
            "currency_path" => mir_currency_path(representation, arguments),
            "default_exponent" => representation == "object" ? declared_exponent(arguments) : nil,
            "default_currency" => declared_currency(arguments),
            "platform_currency" => mir.money_currency(instruction),
            "allowed_currencies" => Array(Support.read(arguments, :allowed_currencies, default: [])).map(&:to_s).freeze,
            "currency_exponents" => Support.read(arguments, :currency_exponents, default: nil),
            "format_unresolved" => Support.read(arguments, :format_unresolved, default: false) == true,
            "exact" => Support.read(arguments, :exact, default: false) == true
          }.compact
        end

        def mir_amount_representation(representation, arguments, fields)
          return nil unless representation == "object"

          declared = Support.read(arguments, :amount_representation, default: nil).to_s
          return declared unless declared.empty?

          fields.is_a?(Hash) && fields.key?("exponent") ? "integer_scaled" : "integer_minor"
        end

        def mir_scale(opcode, arguments)
          return nil if opcode == "scale_currency"
          return "1.0" unless opcode == "scale"

          Support.decimal_string(Support.read(arguments, :factor, :multiplier, default: 1))
        end

        def mir_decimal_places(representation, arguments)
          return nil unless %w[decimal_string object].include?(representation)

          declared = Support.read(money, :decimal_places, :scale_digits, default: nil)
          declared = Support.read(arguments, :decimal_places, default: nil) if declared.nil?
          declared.nil? ? nil : Integer(declared)
        rescue ArgumentError, TypeError
          nil
        end

        def mir_exponent_path(representation, arguments)
          return nil unless representation == "object"

          value = Support.read(arguments, :exponent, default: nil).to_s
          return nil if value.empty? || value.start_with?("%")

          Support.normalize_source_path(value)
        end

        def mir_currency_path(representation, arguments)
          return nil unless representation == "object"

          value = Support.read(arguments, :currency, default: nil).to_s
          return "currency" if value.empty? || value.start_with?("%")

          Support.normalize_source_path(value)
        end

        def object_fields_for(representation, arguments = {})
          return nil unless representation == "object"

          declared = Support.read(arguments, :fields, default: nil)
          declared = Support.read(money, :object_fields, default: nil) unless declared.is_a?(Hash)
          return DEFAULT_OBJECT_FIELDS unless declared.is_a?(Hash) && !declared.empty?

          declared.each_with_object({}) { |(key, value), output| output[key.to_s] = value.to_s }.freeze
        end

        def declared_exponent(arguments = {})
          value = Support.read(arguments, :default_exponent, default: nil)
          value = Support.read(money, :default_exponent, :exponent_default, default: nil) if value.nil?
          value.nil? ? nil : Integer(value)
        rescue ArgumentError, TypeError
          nil
        end

        def declared_currency(arguments = {})
          stated = Support.read(arguments, :default_currency, default: nil).to_s
          return stated if stated.match?(/\A[A-Z]{3}\z/)

          stated = Support.read(money, :default_currency, default: nil).to_s
          return stated if stated.match?(/\A[A-Z]{3}\z/)

          allowed = Array(Support.read(arguments, :allowed_currencies, default: []))
          allowed = Array(Support.read(money, :allowed_currencies, default: [])) if allowed.empty?
          allowed.one? ? allowed.first.to_s : nil
        end

        def money_divisor
          return BigDecimal(1) if money_representation == "object" && !money_object_scaled?

          BigDecimal(money_scale)
        end

        def encode_money_object(amount, currency)
          fields = money_object_fields
          object = {
            fields.fetch("value", "value") => money_object_value(amount, currency),
            fields.fetch("currency", "currency") => currency
          }
          exponent_field = fields["exponent"]
          object[exponent_field] = currency_exponent(currency) if exponent_field
          object
        end

        def money_object_value(amount, currency)
          case money_amount_representation
          when "decimal_string"
            amount.fixed_decimal(decimal_places_for!(currency))
          when "decimal"
            amount.decimal
          else
            amount.scaled_integer(10**currency_exponent(currency))
          end
        end

        def decode_money_object(value)
          plain = Support.plain(value)
          raise Money::InvalidAmount, "money object is required" unless plain.is_a?(Hash)

          fields = money_object_fields
          raw = plain[fields.fetch("value", "value")]
          currency = validate_currency(plain[fields.fetch("currency", "currency")])
          return decimal_amount(raw).to_s("F") unless money_object_scaled?

          expected_exponent = currency_exponent(currency)
          exponent_field = fields["exponent"]
          exponent = exponent_field ? plain[exponent_field] : nil
          if exponent_field && (exponent.nil? || Integer(exponent) != expected_exponent)
            raise Money::InvalidAmount, "money exponent does not match #{currency}"
          end

          (decimal_amount(raw) / (BigDecimal(10)**expected_exponent)).to_s("F")
        rescue Money::InvalidAmount, Money::UnknownCurrency
          raise
        rescue ArgumentError, TypeError
          raise Money::InvalidAmount, "money object is invalid"
        end

        def runtime_currency(attributes)
          validate_currency(read_attribute(attributes, money_currency_path))
        end

        def validate_currency(value)
          raise Money::UnknownCurrency, "currency is required" if value.nil? || value.to_s.empty?

          unless value.is_a?(String) && value.match?(/\A[A-Z]{3}\z/)
            raise Money::UnknownCurrency, "currency must be an uppercase three-letter string"
          end
          currency = value
          # This mirrors the generated service's allowlist for compile-time
          # fixtures; ALLOWED_CURRENCIES in the emitted code is unaffected by
          # what follows. When no currency the provider accepts can be encoded
          # at all, holding the fixture to that list leaves nothing to write,
          # and the compiler's job is to emit the artifacts that explain the
          # blockage rather than to fail with them.
          #
          # ponytail: the fixture then spends a currency the provider does not
          # accept. It is written into a release the compiler is already
          # refusing, every artifact names the unrecorded exponent, and the
          # fixture returns to the declared currency the moment it is answered.
          unless currencies.empty? || currencies.include?(currency) || money_currency_unresolved?
            raise Money::UnknownCurrency, "currency #{currency} is not allowed by the provider"
          end

          currency_exponent(currency)
          currency
        end

        def currency_exponent(currency)
          currency_exponents.fetch(currency) do
            raise Money::UnknownCurrency,
              "minor-unit exponent is not registered for #{currency.inspect}"
          end
        end

        def integer_factor(currency)
          return 10**currency_exponent(currency) if money_encoding["opcode"] == "scale_currency"

          BigDecimal(money_scale)
        end

        def decimal_amount(value)
          Money::ProviderAmount.new(value).decimal
        end

        def read_attribute(attributes, name)
          return nil unless attributes.is_a?(Hash)

          attributes.key?(name) ? attributes[name] : attributes[name.to_sym]
        end

        # An illustrative width for fixtures and examples. When the provider
        # never fixed one, the reviewed ISO 4217 exponent is the only published
        # answer; the emitted service still raises rather than sending it, and
        # `money_width_unresolved?` is what the generated suite asserts.
        def decimal_places_for!(currency)
          money_decimal_places || currency_exponent(currency)
        end
      end
    end
  end
end
