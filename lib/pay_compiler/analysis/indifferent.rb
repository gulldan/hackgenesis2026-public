# frozen_string_literal: true

module PayCompiler
  module Analysis
    # An OpenAPI document arrives with string keys, but the HIR and MIR the
    # validators compare it against carry symbols. Reading either shape through
    # one helper is what keeps a validator from silently missing a key because
    # the producer spelled it the other way.
    module Indifferent
      module_function

      def read(value, key)
        return unless value.is_a?(Hash)
        return value[key] if value.key?(key)

        alternate = key.is_a?(String) ? key.to_sym : key.to_s
        value[alternate]
      end
    end
  end
end
