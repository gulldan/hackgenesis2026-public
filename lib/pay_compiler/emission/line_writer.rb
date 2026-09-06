# frozen_string_literal: true

module PayCompiler
  module Emission
    class LineWriter
      attr_reader :mappings

      def initialize
        @lines = []
        @mappings = []
      end

      def <<(line = "")
        @lines << line
        self
      end

      def section(symbol:, source:)
        start_line = @lines.length + 1
        yield
        @mappings << {
          "symbol" => symbol,
          "generated" => { "start_line" => start_line, "end_line" => @lines.length },
          "source" => source
        }
      end

      def to_s
        @lines.join("\n") << "\n"
      end
    end
  end
end
