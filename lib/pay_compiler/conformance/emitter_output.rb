# frozen_string_literal: true

require_relative "../emission/support"
require_relative "spec_tools"

module PayCompiler
  module Conformance
    # The one line writer both generated conformance artifacts are built with:
    # the mock provider and the platform harness emit the same shapes.
    class EmitterOutput
      def initialize(writer)
        @writer = writer
      end

      def <<(line)
        writer << line
      end

      def block(text, indent: 1)
        pad = "  " * indent
        text.chomp.split("\n", -1).each { |line| writer << (line.empty? ? "" : "#{pad}#{line}") }
      end

      def ruby(value)
        Emission::Support.ruby_string(value)
      end

      def ruby_or_nil(value)
        value.nil? || value.to_s.empty? ? "nil" : ruby(value)
      end

      def literal(value, indent = 0)
        SpecTools.literal(value, indent)
      end

      def to_s
        writer.to_s
      end

      private

      attr_reader :writer
    end
  end
end
