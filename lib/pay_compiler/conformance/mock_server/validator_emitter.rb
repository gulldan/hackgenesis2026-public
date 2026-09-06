# frozen_string_literal: true

module PayCompiler
  module Conformance
    module MockServer
      class ValidatorEmitter
        def initialize(output)
          @output = output
        end

        def emit
          output.block(<<~'RUBY')
            # Request validator compiled from the provider request schemas. A field
            # mapping mistake in the generated integration surfaces here as a real
            # HTTP 422 carrying the provider's own error envelope.
            module Validator
              module_function

              def call(schema, value, pointer = "")
                return [] unless schema.is_a?(Hash) && !schema.empty?

                types = Array(schema["type"])
                return nullable(schema, types, pointer) if value.nil?

                unless types.empty? || types.any? { |type| type_matches?(type, value) }
                  return [[pointer, "must be #{types.reject { |type| type == 'null' }.join(' or ')}"]]
                end

                errors = scalar_errors(schema, value, pointer)
                errors.concat(container_errors(schema, value, pointer))
                errors.concat(composite_errors(schema, value, pointer))
                errors
              end

              def nullable(schema, types, pointer)
                return [] if schema["nullable"] == true || types.empty? || types.include?("null")

                [[pointer, "must not be null"]]
              end

              def scalar_errors(schema, value, pointer)
                errors = []
                enum = schema["enum"]
                if enum.is_a?(Array) && !enum.empty? && !enum.include?(value)
                  errors << [pointer, "must be one of #{enum.compact.join(', ')}"]
                end
                errors << [pointer, "must equal #{schema['const']}"] if schema.key?("const") && schema["const"] != value

                case value
                when String then errors.concat(string_errors(schema, value, pointer))
                when Numeric then errors.concat(numeric_errors(schema, value, pointer))
                end
                errors
              end

              def string_errors(schema, value, pointer)
                errors = []
                pattern = schema["pattern"]
                errors << [pointer, "must match #{pattern}"] if pattern && !matches?(pattern, value)
                maximum = schema["maxLength"]
                errors << [pointer, "must be at most #{maximum} characters"] if maximum && value.length > maximum
                minimum = schema["minLength"]
                errors << [pointer, "must be at least #{minimum} characters"] if minimum && value.length < minimum
                errors
              end

              def numeric_errors(schema, value, pointer)
                errors = []
                minimum = schema["minimum"]
                errors << [pointer, "must be greater than or equal to #{minimum}"] if minimum.is_a?(Numeric) && value < minimum
                maximum = schema["maximum"]
                errors << [pointer, "must be less than or equal to #{maximum}"] if maximum.is_a?(Numeric) && value > maximum
                exclusive_minimum = schema["exclusiveMinimum"]
                errors << [pointer, "must be greater than #{exclusive_minimum}"] if exclusive_minimum.is_a?(Numeric) && value <= exclusive_minimum
                exclusive_maximum = schema["exclusiveMaximum"]
                errors << [pointer, "must be less than #{exclusive_maximum}"] if exclusive_maximum.is_a?(Numeric) && value >= exclusive_maximum
                errors
              end

              def container_errors(schema, value, pointer)
                errors = []
                if value.is_a?(Hash)
                  Array(schema["required"]).each do |name|
                    errors << [join(pointer, name), "is required"] unless value.key?(name)
                  end
                  properties = schema["properties"]
                  if properties.is_a?(Hash)
                    properties.each do |name, subschema|
                      next unless value.key?(name)

                      errors.concat(call(subschema, value[name], join(pointer, name)))
                    end
                  end
                end
                if value.is_a?(Array)
                  items = schema["items"]
                  value.each_with_index { |item, index| errors.concat(call(items, item, "#{pointer}/#{index}")) } if items.is_a?(Hash)
                  maximum = schema["maxItems"]
                  errors << [pointer, "must have at most #{maximum} items"] if maximum && value.length > maximum
                  minimum = schema["minItems"]
                  errors << [pointer, "must have at least #{minimum} items"] if minimum && value.length < minimum
                end
                errors
              end

              def composite_errors(schema, value, pointer)
                errors = []
                Array(schema["allOf"]).each { |part| errors.concat(call(part, value, pointer)) }
                branches = schema["oneOf"] || schema["anyOf"]
                if branches.is_a?(Array) && !branches.empty?
                  matched = branches.any? { |branch| call(branch, value, pointer).empty? }
                  errors << [pointer, "does not match any variant declared by the provider"] unless matched
                end
                errors
              end

              def join(pointer, name)
                pointer.to_s.empty? ? "/#{name}" : "#{pointer}/#{name}"
              end

              def matches?(pattern, value)
                Regexp.new(pattern, timeout: 0.05).match?(value)
              rescue RegexpError, Regexp::TimeoutError
                false
              end

              def type_matches?(type, value)
                case type.to_s
                when "object" then value.is_a?(Hash)
                when "array" then value.is_a?(Array)
                when "string" then value.is_a?(String)
                when "integer" then value.is_a?(Integer)
                when "number" then value.is_a?(Numeric)
                when "boolean" then value == true || value == false
                when "null" then value.nil?
                else true
                end
              end
            end

            # application/x-www-form-urlencoded request bodies, bracket-nested
            # the way the generated service writes them (`card[number]=…`,
            # `items[0]=…`; a trailing `[]` appends). Every value arrives as
            # text, so scalars are coerced by the declared type before the
            # schema is applied. Text that does not read as the declared type is
            # left as text and fails validation with the same message a JSON
            # body would.
            module FormBody
              MEDIA_TYPE = "application/x-www-form-urlencoded"
              INDEX = /\A\d+\z/

              module_function

              def parse(body, schema)
                tree = {}
                URI.decode_www_form(body.to_s).each { |key, value| assign(tree, key.to_s, value.to_s) }
                coerce(schema, arrays(tree))
              end

              def assign(tree, key, value)
                segments = key.scan(/\A[^\[]*|\[[^\]]*\]/).map { |segment| segment.delete_prefix("[").delete_suffix("]") }
                leaf = segments.pop
                node = segments.reduce(tree) { |current, segment| current[segment] = {} unless current[segment].is_a?(Hash); current[segment] }
                leaf = ((node.keys.grep(INDEX).map(&:to_i).max || -1) + 1).to_s if leaf.empty?
                node[leaf] = value
              end

              def arrays(node)
                return node unless node.is_a?(Hash)

                converted = node.to_h { |key, value| [key, arrays(value)] }
                return converted if converted.empty? || !converted.keys.all? { |key| key.match?(INDEX) }

                converted.sort_by { |key, _value| key.to_i }.map(&:last)
              end

              def coerce(schema, value)
                return value unless schema.is_a?(Hash)

                case value
                when Hash
                  properties = schema["properties"].is_a?(Hash) ? schema["properties"] : {}
                  value.to_h { |key, item| [key, coerce(properties[key], item)] }
                when Array
                  value.map { |item| coerce(schema["items"], item) }
                when String
                  scalar(Array(schema["type"]).map(&:to_s), value)
                else
                  value
                end
              end

              def scalar(types, text)
                return Integer(text, 10) if types.include?("integer") && text.match?(/\A-?\d+\z/)
                return Float(text) if types.include?("number") && text.match?(/\A-?\d+(?:\.\d+)?\z/)
                return text == "true" if types.include?("boolean") && %w[true false].include?(text)

                text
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
