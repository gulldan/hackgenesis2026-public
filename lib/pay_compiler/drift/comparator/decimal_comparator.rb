# frozen_string_literal: true

require "bigdecimal"

module PayCompiler
  module Drift
    module ComparatorSupport
      class DecimalComparator
        def call(previous, current)
          return 0 if previous.to_s == current.to_s

          left = decimal(previous)
          right = decimal(current)
          return current.to_s.length <=> previous.to_s.length if left.nil? || right.nil?

          right <=> left
        end

        private

        def decimal(value)
          return nil if value.nil? || value.to_s.strip.empty?

          BigDecimal(value.to_s)
        rescue ArgumentError, TypeError
          nil
        end
      end
    end
  end
end
