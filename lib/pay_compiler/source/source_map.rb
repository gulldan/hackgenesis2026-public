# frozen_string_literal: true

require_relative "json_pointer"

module PayCompiler
  module Source
    # Maps pointers in the resolved document back to ranges in the source file.
    # Expanded $refs therefore point at their original component definitions.
    class SourceMap
      include Enumerable

      attr_reader :file

      class << self
        def empty(file: nil)
          new(file: file, spans: {})
        end
      end

      # `redirects` maps the pointer of an expanded $ref to the pointer of the
      # component it was expanded from. Storing one entry per reference site
      # instead of a copy of the definition's spans is what keeps ingestion
      # linear on specifications that share subschemas heavily.
      MAX_REDIRECT_HOPS = 64

      def initialize(file:, spans:, redirects: {})
        @file = file
        @spans = spans.dup.freeze
        @redirects = redirects.dup.freeze
        freeze
      end

      def [](pointer)
        lookup(normalize(pointer))
      rescue JsonPointer::InvalidPointer
        nil
      end

      def fetch(pointer, *fallback, &block)
        @spans.fetch(normalize(pointer), *fallback, &block)
      end

      def span_for(pointer, nearest: true)
        normalized = normalize(pointer)
        span = lookup(normalized)
        return span if span || !nearest

        while (normalized = JsonPointer.parent(normalized))
          span = lookup(normalized)
          return span if span
        end

        @spans[""]
      rescue JsonPointer::InvalidPointer
        nil
      end

      def each(&block)
        @spans.each(&block)
      end

      def empty?
        @spans.empty?
      end

      def size
        @spans.size
      end

      def spans
        @spans.dup
      end

      def to_h
        @spans.transform_values(&:to_h)
      end

      private

      # A pointer inside an expanded reference has no span of its own; it is
      # rewritten onto the component it came from, which may itself sit inside
      # another expansion.
      def lookup(pointer)
        current = pointer
        MAX_REDIRECT_HOPS.times do
          span = @spans[current]
          return span if span

          current = redirected(current)
          return nil unless current
        end
        nil
      end

      def redirected(pointer)
        return nil if @redirects.empty?

        current = pointer
        loop do
          target = @redirects[current]
          return "#{target}#{pointer[current.length..]}" if target

          index = current.rindex("/")
          return nil unless index

          current = current[0, index]
        end
      end

      def normalize(pointer)
        JsonPointer.normalize(pointer)
      end
    end
  end
end
