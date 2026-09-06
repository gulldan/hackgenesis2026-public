# frozen_string_literal: true

module PayCompiler
  module Emission
    class RSpecMoneyExampleBuilder
      Example = RSpecRenderer::Example
      MONEY = RSpecRenderer::MONEY
      SAMPLE_AMOUNT = RSpecRenderer::SAMPLE_AMOUNT

      def initialize(context, fixtures:, origins:, literals:)
        @context = context
        @fixtures = fixtures
        @origins = origins
        @literals = literals
      end

      def money_examples
        instruction = money_instruction
        return [] unless instruction
        return [refusal_example(instruction)] if context.money_width_unresolved?

        sample = representable_money_amount(BigDecimal(SAMPLE_AMOUNT), BigDecimal("19"))
        sample_text = sample.to_s("F")
        encoded = encode_money(sample, operation_attributes_hash)
        decoded = decode_money(encoded, operation_attributes_hash)
        round_trip = representable_money_amount(operation_attributes[:amount], sample)
        lines = [
          "service = build_service",
          "",
          "expect(service.send(:encode_money, BigDecimal(#{rb(sample_text)}), build_operation)).to eq(#{literal(encoded)})",
          "expect(service.send(:decode_money, #{literal(encoded)}, build_operation)).to eq(#{rb(decoded)})"
        ]
        if float_trap?(sample, encoded)
          lines << "# A Float pipeline truncates here; the generated service must not."
          lines << "expect(service.send(:encode_money, BigDecimal(#{rb(SAMPLE_AMOUNT)}), build_operation)).not_to eq(#{float_encoded(sample)})"
        end
        expected_round_trip = decode_money(encode_money(round_trip, operation_attributes_hash), operation_attributes_hash)
        lines << "expect(service.send(:decode_money, service.send(:encode_money, BigDecimal(#{rb(round_trip.to_s('F'))}), build_operation), build_operation)).to eq(#{rb(expected_round_trip)})"

        [
          Example.new(
            group: MONEY,
            description: money_description(instruction, sample_text, encoded, float_trap?(sample, encoded)),
            origin: origin_lines("create_request", instruction.fetch(:signature), *money_origin),
            body: lines,
            fact: {
              kind: :money, instruction: instruction.fetch(:opcode), sample: sample_text,
              encoded: encoded, decoded: decoded, round_trip: round_trip.to_s("F"),
              currency: operation_attributes[:currency]
            }
          )
        ]
      end

      # The provider asks for a fixed-width decimal string and the
      # specification never fixed the width, so there is no encoding to assert.
      # What the compiled service does instead is refuse, and that is the
      # behaviour the suite pins: an integration that cannot justify the number
      # it would send must not send one.
      def refusal_example(instruction)
        Example.new(
          group: MONEY,
          description: "refuses to encode #{SAMPLE_AMOUNT}: the provider decimal width is undeclared",
          origin: origin_lines("create_request", instruction.fetch(:signature), *money_origin),
          body: [
            "service = build_service",
            "",
            "expect { service.send(:encode_money, BigDecimal(#{rb(SAMPLE_AMOUNT)}), build_operation) }" \
              ".to raise_error(Provider::MoneyInputError)"
          ],
          fact: { kind: :money, instruction: instruction.fetch(:opcode), refused: "MONEY-FORMAT-UNRESOLVED" }
        )
      end

      # Some provider schemas accept only whole major units (factor 1), while
      # the canonical 19.99 sample is deliberately fractional. Generated tests
      # must exercise an amount the compiled representation can actually carry
      # instead of silently rounding it or failing while the suite is rendered.
      def representable_money_amount(*candidates)
        candidates.compact.each do |candidate|
          value = BigDecimal(candidate.to_s)
          begin
            encode_money(value, operation_attributes_hash)
            return value
          rescue Money::InexactAmount
            next
          end
        end

        raise Money::InexactAmount, "no exact amount sample is representable by the provider schema"
      end

      def money_description(instruction, sample, encoded, float_trap)
        suffix = float_trap ? " and back without float truncation" : " and back"
        "#{instruction.fetch(:verb)} #{sample} to #{encoded.inspect}#{suffix}"
      end

      # Mirrors IR::Lowerer#lower_create_request: exactly one money instruction
      # is emitted, and which one is a function of the inferred representation.
      def money_instruction
        return nil unless context.create_operation

        factor = context.money_scale
        case money_opcode
        when :scale
          { opcode: :scale, verb: "scales exactly", signature: "scale input=%amount factor=#{trim(factor)} exact=true" }
        when :scale_currency
          { opcode: :scale_currency, verb: "scales exactly by currency", signature: "scale_currency input=%amount exact=true" }
        when :money_object
          { opcode: :money_object, verb: "encodes", signature: "money_object input=%amount #{money_object_signature}" }
        when :round_integer
          { opcode: :round_integer, verb: "requires a whole unit", signature: "round_integer input=%amount exact=true" }
        else
          { opcode: :format_decimal, verb: "formats", signature: "format_decimal input=%amount decimal_places=#{context.money_decimal_places || 2}" }
        end
      rescue ArgumentError
        nil
      end

      # A money object states the fields it writes and how it encodes the
      # amount; only the scaled forms also state where the exponent comes from.
      def money_object_signature
        parts = ["fields=#{context.money_object_fields.values.join(',')}", "amount=#{context.money_amount_representation}"]
        parts << "exponent=operation.#{context.money_exponent_path}" if context.money_exponent_path
        parts << "decimal_places=#{context.money_decimal_places}" if context.money_decimal_places
        parts.join(" ")
      end

      # Which instruction the middle end lowered, taken from MIR when the
      # compilation carries one.
      def money_opcode
        lowered = context.money_encoding["opcode"].to_s
        return lowered.to_sym unless lowered.empty?

        return :scale if BigDecimal(context.money_scale) != 1
        return :money_object if money_key(:dynamic)
        return :round_integer if context.money_representation == "integer"

        :format_decimal
      end

      def float_trap?(sample, encoded)
        context.money_representation == "integer" && float_encoded(sample) != encoded
      end

      def float_encoded(sample)
        (sample.to_f * BigDecimal(context.money_scale).to_f).to_i
      end

      # --- map_status table --------------------------------------------------


      private

      attr_reader :context, :fixtures, :origins, :literals

      def rb(value)
        literals.rb(value)
      end

      def literal(value, indent = 0)
        literals.literal(value, indent)
      end

      def origin_lines(*arguments)
        origins.origin_lines(*arguments)
      end

      def money_origin
        origins.money_origin
      end

      def operation_attributes
        fixtures.operation_attributes
      end

      def operation_attributes_hash
        fixtures.operation_attributes_hash
      end

      def encode_money(value, attributes = nil)
        fixtures.encode_money(value, attributes)
      end

      def decode_money(value, attributes = nil)
        fixtures.decode_money(value, attributes)
      end

      def trim(value)
        fixtures.trim(value)
      end

      def money_key(key)
        fixtures.money_key(key)
      end
    end
  end
end
