# frozen_string_literal: true

require_relative "immutable"

module PayCompiler
  module Domain
    module Types
      class Type
        def compatible_with?(other)
          self == other
        end
      end

      Scalar = Data.define(:name, :representation, :constraints) do
        def initialize(name:, representation:, constraints: {})
          super(name: name.to_sym, representation: representation.to_sym, constraints: Immutable.deep_freeze(constraints || {}))
        end

        def to_s
          name.to_s.capitalize
        end
      end

      Money = Data.define(:currency, :scale, :representation) do
        SCALES = %i[major minor dynamic unknown].freeze
        REPRESENTATIONS = %i[decimal integer decimal_string object unknown].freeze

        def initialize(currency:, scale:, representation:)
          normalized_scale = scale.to_sym
          normalized_representation = representation.to_sym
          raise ArgumentError, "invalid money scale: #{scale}" unless SCALES.include?(normalized_scale)
          raise ArgumentError, "invalid money representation: #{representation}" unless REPRESENTATIONS.include?(normalized_representation)

          super(currency: currency.to_s.upcase.freeze, scale: normalized_scale, representation: normalized_representation)
        end

        def to_s
          "Money<#{currency},#{scale},#{representation}>"
        end
      end

      Identifier = Data.define(:domain) do
        def initialize(domain:)
          super(domain: domain.to_sym)
        end

        def to_s
          "Id<#{domain}>"
        end
      end

      Status = Data.define(:vocabulary, :values) do
        def initialize(vocabulary:, values: [])
          super(vocabulary: vocabulary.to_s.freeze, values: Immutable.deep_freeze(Array(values)))
        end

        def to_s
          "Status<#{vocabulary}>"
        end
      end

      Instant = Data.define(:format) do
        def initialize(format:)
          super(format: format.to_sym)
        end

        def to_s
          "Instant<#{format}>"
        end
      end

      Optional = Data.define(:inner) do
        def to_s
          "Opt<#{inner}>"
        end
      end

      Object = Data.define(:name, :fields) do
        def initialize(name:, fields: {})
          super(name: name.to_s.freeze, fields: Immutable.deep_freeze(fields || {}))
        end

        def to_s
          name
        end
      end

      UNKNOWN = Scalar.new(name: :unknown, representation: :unknown).freeze
      STRING = Scalar.new(name: :string, representation: :string).freeze
      INTEGER = Scalar.new(name: :integer, representation: :integer).freeze
      BOOLEAN = Scalar.new(name: :boolean, representation: :boolean).freeze
      RESULT = Scalar.new(name: :result, representation: :object).freeze
      RESPONSE = Scalar.new(name: :response, representation: :object).freeze
    end
  end
end
