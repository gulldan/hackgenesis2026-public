# frozen_string_literal: true

module PayCompiler
  module Source
    # A one-based source range. +pointer+ is the pointer in the original input,
    # which can differ from the lookup key after a $ref has been expanded.
    class SourceSpan
      attr_reader :file, :pointer, :start_line, :start_column, :end_line, :end_column

      def initialize(file:, pointer:, start_line:, start_column:, end_line: nil, end_column: nil)
        @file = file
        @pointer = pointer
        @start_line = start_line
        @start_column = start_column
        @end_line = end_line || start_line
        @end_column = end_column || start_column
        freeze
      end

      def line
        start_line
      end

      def column
        start_column
      end

      def location
        return file.to_s unless start_line

        [file, start_line, start_column].compact.join(":")
      end

      def to_h
        {
          file: file,
          pointer: pointer,
          start_line: start_line,
          start_column: start_column,
          end_line: end_line,
          end_column: end_column
        }
      end
    end
  end
end
