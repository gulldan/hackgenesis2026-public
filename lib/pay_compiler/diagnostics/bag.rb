# frozen_string_literal: true

module PayCompiler
  module Diagnostics
    class Bag
      include Enumerable

      def initialize(entries = [])
        @entries = entries.dup
      end

      def add(code, severity, message, pointer: nil, details: {})
        self << Diagnostic.new(code:, severity:, message:, pointer:, details:)
      end

      def <<(diagnostic)
        @entries << diagnostic
        self
      end

      def concat(diagnostics)
        diagnostics.each { |diagnostic| self << diagnostic }
        self
      end

      def each(&block)
        @entries.each(&block)
      end

      def errors?
        any?(&:error?)
      end

      def fatal?
        any?(&:fatal?)
      end

      def to_a
        @entries.dup.freeze
      end
    end
  end
end
