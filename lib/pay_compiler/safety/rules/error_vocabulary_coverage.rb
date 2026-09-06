# frozen_string_literal: true

require_relative "../rule"

module PayCompiler
  module Safety
    module Rules
      # An error-code enum in a provider specification is a wish, not a
      # contract. Providers add codes without a version bump, and their own
      # examples routinely return codes the enum never declared. An integration
      # that treats the enum as closed - a case with no else, a fetch! on the
      # map - stops in the middle of a payment on the day a new code ships.
      #
      # The rule compares the declared vocabulary against the codes the
      # specification's own examples actually produce, then verifies that the
      # lowered program keeps a default branch for everything else.
      class ErrorVocabularyCoverage < Rule
        CODE_FIELDS = /\A(?:code|error_code|reason|decline_reason|failure_reason|error_type)\z/
        PROCEDURES = %i[create_request fetch_status process_callback].freeze
        DEFAULT_ARM = "_"

        def code
          "PAY-ERRMAP-001"
        end

        def title
          "Provider error vocabulary coverage"
        end

        def call(compilation)
          declared = declared_codes(compilation)
          open_fields = unenumerated_fields(compilation)
          observed = observed_codes(compilation)
          undeclared = (observed - declared.keys).sort
          arms = default_arms(compilation)
          missing_arms = arms.select { |_name, arm| arm.nil? }.keys.map(&:to_s).sort
          evidence = collect_evidence(compilation, declared, open_fields, observed, undeclared, arms, missing_arms)
          pointer = declared.values.min || open_fields.values.min

          return no_dispatch(evidence) if arms.empty?
          return no_fallback(evidence, pointer, missing_arms) unless missing_arms.empty?
          return open_vocabulary(evidence, pointer, undeclared) unless undeclared.empty?
          return unenumerated(evidence, pointer, open_fields) unless open_fields.empty?
          return status_driven(evidence) if declared.empty?

          verdict(
            :pass,
            "Every provider error code the specification demonstrates is a declared enum member, and the compiled program keeps a default branch for anything else.",
            evidence: evidence,
            pointer: pointer
          )
        end

        private

        # Nothing in this build dispatches on a provider answer, so there is no
        # error vocabulary for it to cover.
        def no_dispatch(evidence)
          verdict(
            :not_applicable,
            "No compiled procedure dispatches on a provider answer, so no provider error vocabulary is consumed here.",
            evidence: evidence
          )
        end

        def no_fallback(evidence, pointer, missing_arms)
          verdict(
            :fail,
            "#{quote_list(missing_arms)} dispatches on the provider's answer with no default branch: one undeclared code stops the integration mid-payment.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Add a catch-all branch that maps any unrecognised provider code to a generic provider_error and leaves the operation in progress. Never raise on an unknown code while money is in flight."
          )
        end

        def open_vocabulary(evidence, pointer, undeclared)
          verdict(
            :warn,
            "The declared error vocabulary is not closed: the specification's own examples return #{quote_list(undeclared)}, which the enum does not contain.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Treat the enum as advisory. Keep the default branch, log the unrecognised code together with the provider operation id, and map #{quote_list(undeclared)} explicitly where they carry operational meaning - a `not_found` must not be handled like a generic failure."
          )
        end

        def unenumerated(evidence, pointer, open_fields)
          names = open_fields.keys.sort
          verdict(
            :warn,
            "The provider's error #{names.one? ? 'code' : 'codes'} #{quote_list(names)} #{names.one? ? 'is a free-form string' : 'are free-form strings'}, so every value is unknown by construction.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Drive the decision from the HTTP status, which is enumerated, and treat the provider code as a diagnostic string. Keep the default branch and alert on codes you have never seen before."
          )
        end

        def status_driven(evidence)
          verdict(
            :pass,
            "The provider exposes no machine-readable error code, so the compiled program decides on the HTTP status alone, which the specification enumerates.",
            evidence: evidence
          )
        end

        # Declared code value -> pointer of the enum that declares it.
        #
        # The ingestion stage inlines local references, so the same enum is
        # reachable through several schemas. The most direct declaration - the
        # one with the fewest property hops - is the pointer a reader can
        # actually open in the source document.
        def declared_codes(compilation)
          candidates = Hash.new { |store, key| store[key] = [] }
          each_named_property(compilation) do |name, path, schema|
            next unless path.last.to_s.match?(CODE_FIELDS)

            Array(schema["enum"]).compact.each do |value|
              candidates[value.to_s] << "#{property_pointer(name, path)}/enum"
            end
          end
          candidates.transform_values { |pointers| shortest(pointers) }
        end

        def shortest(pointers)
          pointers.min_by { |pointer| [pointer.count("/"), pointer] }
        end

        # Code-like fields with no enum at all: an open vocabulary.
        def unenumerated_fields(compilation)
          fields = {}
          each_named_property(compilation) do |name, path, schema|
            next unless path.last.to_s.match?(CODE_FIELDS)
            next unless schema.is_a?(Hash) && !schema.key?("$ref")
            next unless Array(schema["enum"]).empty?
            next if Array(schema["type"]).empty? && !schema.key?("format")

            key = "#{name}.#{path.join('.')}"
            fields[key] = shortest([fields[key], property_pointer(name, path)].compact)
          end
          fields
        end

        def each_named_property(compilation, &block)
          available = schemas(compilation)
          available.keys.map(&:to_s).sort.each do |name|
            each_property(compilation, available[name], [], [], follow_refs: false) do |path, schema|
              yield(name, path, schema)
            end
          end
        end

        def property_pointer(name, path)
          "#/components/schemas/#{escape_pointer(name)}/properties/#{path.map { |segment| escape_pointer(segment) }.join('/properties/')}"
        end

        # Codes the specification's own examples actually produce.
        def observed_codes(compilation)
          values = []
          operations(compilation).each do |operation|
            operation.responses.each_value { |response| collect_examples(response, values) }
            collect_examples(operation.request_schema, values)
          end
          values.uniq.sort
        end

        def collect_examples(node, values, depth = 0)
          return if depth > 12

          case node
          when Hash
            node.each do |key, value|
              harvest(value, values) if %w[example examples value].include?(key.to_s)
              collect_examples(value, values, depth + 1)
            end
          when Array
            node.each { |item| collect_examples(item, values, depth + 1) }
          end
        end

        def harvest(node, values, depth = 0)
          return if depth > 12

          case node
          when Hash
            node.each do |key, value|
              values << value.to_s if key.to_s.match?(CODE_FIELDS) && value.is_a?(String) && !value.empty?
              harvest(value, values, depth + 1)
            end
          when Array
            node.each { |item| harvest(item, values, depth + 1) }
          end
        end

        def default_arms(compilation)
          PROCEDURES.each_with_object({}) do |name, result|
            next if unsupported_procedure?(compilation, name)

            terminator = procedure_terminator(compilation, name)
            next unless terminator && !terminator.targets.empty?

            result[name] = terminator.targets.key?(DEFAULT_ARM) ? terminator.targets[DEFAULT_ARM].to_s : nil
          end
        end

        def collect_evidence(compilation, declared, open_fields, observed, undeclared, arms, missing_arms)
          entries = []
          entries << fact(
            declared.empty? ? "no error code enum is declared anywhere in the specification" : "declared error vocabulary (#{declared.size}): #{quote_list(declared.keys.sort)}",
            declared.values.min
          )
          open_fields.sort.each do |field, pointer|
            entries << fact("`#{field}` carries the provider's error code but declares no enum", pointer)
          end
          entries << fact(
            observed.empty? ? "the specification demonstrates no error code in any example" : "codes returned by the specification's own examples: #{quote_list(observed)}"
          )
          undeclared.each do |value|
            entries << fact("`#{value}` is produced by an example but is not an enum member", example_pointer(compilation, value))
          end
          arms.sort.each do |name, arm|
            entries << fact(
              arm ? "#{name} keeps a default arm `#{DEFAULT_ARM} -> #{arm}`, so an unrecognised answer degrades instead of raising" : "#{name} dispatches with no default arm",
              mir_ref(name)
            )
          end
          entries << fact("procedures without a default arm: #{quote_list(missing_arms)}") unless missing_arms.empty?
          entries.concat(example_diagnostics(compilation, undeclared))
          entries.compact
        end

        # Where the specification actually demonstrates this code. Built from
        # the document rather than from diagnostic text, so it stays correct
        # when one code is a substring of another (`not_found` inside
        # `recipient_not_found`).
        def example_pointer(compilation, value)
          operations(compilation).sort_by { |operation| pointer_of(operation).to_s }.each do |operation|
            operation.responses.keys.map(&:to_s).sort.each do |status|
              response = operation.responses[status] || operation.responses[status.to_sym]
              content = response.is_a?(Hash) ? response["content"] : nil
              next unless content.is_a?(Hash)

              content.keys.map(&:to_s).sort.each do |media|
                base = "#{pointer_of(operation)}/responses/#{status}/content/#{escape_pointer(media)}"
                found = example_slot(content[media], value, base)
                return found if found
              end
            end
          end
          nil
        end

        def example_slot(media, value, base)
          return nil unless media.is_a?(Hash)

          if media.key?("example")
            values = []
            harvest(media["example"], values)
            return "#{base}/example" if values.include?(value)
          end
          examples = media["examples"]
          return nil unless examples.is_a?(Hash)

          examples.keys.map(&:to_s).sort.each do |name|
            values = []
            harvest(examples[name], values)
            return "#{base}/examples/#{escape_pointer(name)}/value" if values.include?(value)
          end
          nil
        end

        def example_diagnostics(compilation, undeclared)
          return [] if undeclared.empty?

          diagnostics_with(compilation, "SPEC-EXAMPLE-001")
            .select { |item| undeclared.any? { |value| item.message.include?(value) } }
            .map { |item| fact("compiler diagnostic SPEC-EXAMPLE-001: #{item.message}", item.pointer) }
        end
      end
    end
  end
end
