# frozen_string_literal: true

module PayCompiler
  module Domain
    module Immutable
      module_function

      # A mutable copy of a nested Hash/Array value: the counterpart of
      # deep_freeze for callers that edit a frozen example before emitting it.
      def deep_dup(value)
        case value
        when Hash then value.to_h { |key, item| [key, deep_dup(item)] }
        when Array then value.map { |item| deep_dup(item) }
        when String then value.dup
        else value
        end
      end

      def deep_freeze(value, seen = {})
        return value if value.nil? || value == true || value == false || value.is_a?(Numeric) || value.is_a?(Symbol)
        return value if seen[value.object_id]

        seen[value.object_id] = true
        case value
        when Hash
          value.each do |key, item|
            deep_freeze(key, seen)
            deep_freeze(item, seen)
          end
        when Array
          value.each { |item| deep_freeze(item, seen) }
        when Struct
          value.each_pair do |key, item|
            deep_freeze(key, seen)
            deep_freeze(item, seen)
          end
        else
          if defined?(Data) && value.is_a?(Data)
            value.members.each { |member| deep_freeze(value.public_send(member), seen) }
          end
        end
        value.freeze
      end
    end
  end
end
