# frozen_string_literal: true

require "bigdecimal"

module PayCompiler
  module Money
    class InvalidAmount < ArgumentError; end
    class InexactAmount < InvalidAmount; end

    # Shared decimal parsing for amounts crossing a trust boundary. It rejects
    # Float before conversion because the caller's decimal intent has already
    # been lost at that point.
    class DecimalValue
      MAX_INPUT_BYTES = 256
      MAX_ABS_EXPONENT = 256
      DECIMAL_SYNTAX = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE]([+-]?\d+))?\z/

      attr_reader :decimal

      def initialize(value)
        raise InvalidAmount, "amount is required" if value.nil?
        raise InvalidAmount, "binary floating-point amounts are not accepted" if value.is_a?(Float)

        text = value.to_s
        raise InvalidAmount, "amount is required" if text.empty?
        raise InvalidAmount, "amount exceeds #{MAX_INPUT_BYTES} bytes" if text.bytesize > MAX_INPUT_BYTES
        match = DECIMAL_SYNTAX.match(text)
        raise InvalidAmount, "amount is not a decimal" unless match
        exponent = match[1]
        if exponent && Integer(exponent).abs > MAX_ABS_EXPONENT
          raise InvalidAmount, "amount exponent exceeds #{MAX_ABS_EXPONENT}"
        end

        @decimal = BigDecimal(text)
        raise InvalidAmount, "amount must be finite" unless @decimal.finite?
      rescue ArgumentError => error
        raise error if error.is_a?(InvalidAmount)

        raise InvalidAmount, "amount is not a decimal"
      end
    end

    # A positive, finite decimal amount at the platform request boundary.
    #
    # Conversion methods are deliberately exact: if a provider representation
    # cannot carry the value, the caller gets an error instead of a rounded
    # payment. Binary Float input is rejected because its decimal intent has
    # already been lost before it reaches BigDecimal.
    class Amount < DecimalValue
      MAX_DECIMAL_PLACES = 256

      def initialize(value)
        super
        raise InvalidAmount, "amount must be positive" unless decimal.positive?

        freeze
      end

      def scaled_integer(factor)
        scaled = decimal * BigDecimal(factor.to_s)
        return scaled.to_i if scaled.frac.zero?

        raise InexactAmount, "amount is not exactly representable at factor #{factor}"
      end

      def fixed_decimal(places)
        width = Integer(places)
        raise InvalidAmount, "decimal places must be non-negative" if width.negative?
        raise InvalidAmount, "decimal places exceed #{MAX_DECIMAL_PLACES}" if width > MAX_DECIMAL_PLACES

        scaled = scaled_integer(10**width).abs.to_s.rjust(width + 1, "0")
        sign = decimal.negative? ? "-" : ""
        return "#{sign}#{scaled}" if width.zero?

        "#{sign}#{scaled[0...-width]}.#{scaled[-width..]}"
      end
    end

    # Provider responses can legitimately report a zero amount while an
    # outbound money-moving request still requires a strictly positive one.
    # Keep that weaker invariant in a separate type so it cannot accidentally
    # be used by the request encoder.
    class ProviderAmount < DecimalValue
      def initialize(value)
        super
        raise InvalidAmount, "provider amount must not be negative" if decimal.negative?

        freeze
      end
    end
  end
end
