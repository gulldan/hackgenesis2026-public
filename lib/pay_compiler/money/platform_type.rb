# frozen_string_literal: true

module PayCompiler
  module Money
    # Parses the nominal Money type declared by a target profile. Provider
    # inference describes the wire format; it must never overwrite this source
    # type merely to make a conversion verify.
    PlatformType = Data.define(:currency, :scale, :representation) do
      DECLARATION = /\AMoney<([A-Z]{3}),([a-z_]+),([a-z_]+)>\z/

      class << self
        def from_profile(profile)
          operation = profile.respond_to?(:operation) ? profile.operation : nil
          amount = operation.is_a?(Hash) ? operation["amount"] || operation[:amount] : nil
          declaration = amount.is_a?(Hash) ? amount["type"] || amount[:type] : nil
          parse(declaration)
        end

        def parse(declaration)
          match = DECLARATION.match(declaration.to_s)
          return nil unless match

          new(currency: match[1], scale: match[2], representation: match[3])
        end
      end

      def initialize(currency:, scale:, representation:)
        super(currency: currency.to_s.freeze, scale: scale.to_sym, representation: representation.to_sym)
      end
    end
  end
end
