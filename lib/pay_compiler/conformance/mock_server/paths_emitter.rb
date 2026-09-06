# frozen_string_literal: true

module PayCompiler
  module Conformance
    module MockServer
      class PathsEmitter
        def initialize(output)
          @output = output
        end

        def emit
          output.block(<<~'RUBY')
            # Dotted-path access over the JSON documents described by the spec.
            module Paths
              module_function

              def read(document, path)
                return nil if path.nil? || path.to_s.empty?

                path.to_s.split(".").reduce(document) do |current, segment|
                  break nil unless current.is_a?(Hash)

                  current[segment]
                end
              end

              def write(document, path, value)
                return document if path.nil? || path.to_s.empty? || !document.is_a?(Hash)

                segments = path.to_s.split(".")
                leaf = segments.pop
                parent = segments.reduce(document) do |current, segment|
                  current[segment] = {} unless current[segment].is_a?(Hash)
                  current[segment]
                end
                parent[leaf] = value
                document
              end

              def deep_dup(value)
                case value
                when Hash then value.each_with_object({}) { |(key, item), output| output[key] = deep_dup(item) }
                when Array then value.map { |item| deep_dup(item) }
                when String then value.dup
                else value
                end
              end
            end

          RUBY
        end

        private

        attr_reader :output
      end
    end
  end
end
