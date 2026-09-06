# frozen_string_literal: true

require_relative "../rule"

module PayCompiler
  module Safety
    module Rules
      # Does the amount that leaves the platform equal the amount the provider
      # is asked to move?
      #
      # The rule checks four independent properties of the compiled conversion:
      #   * it is explicit - a typed instruction, not an implicit coercion;
      #   * it never touches binary floating point;
      #   * it declares a rounding policy wherever precision is lost, and does
      #     not silently drop sub-units the provider cannot represent;
      #   * it is invertible - amounts coming back from the provider are
      #     converted into platform units before anything compares them.
      #
      # Providers that carry money as an object with a runtime exponent are the
      # interesting case: the scale is not a compile-time constant, so the rule
      # additionally requires the exponent's source to be bound by the target
      # profile rather than assumed.
      class MoneyConversion < Rule
        RESPONSE_PROCEDURES = %i[fetch_status process_callback].freeze
        FLOAT_REPRESENTATIONS = %w[float double].freeze

        def code
          "PAY-MONEY-001"
        end

        def title
          "Money unit conversion"
        end

        def call(compilation)
          model = money(compilation)
          conversion = find_instruction(compilation, :create_request, *MONEY_CONVERSION_OPCODES)
          evidence = collect_evidence(compilation, model, conversion)
          pointer = model[:source_pointer]

          failures = failures(compilation, model, conversion)
          unless failures.empty?
            return verdict(:fail, failures.join(" "), evidence: evidence, pointer: pointer, remediation: fail_remediation(compilation, model))
          end

          warnings = warnings(compilation, model, conversion)
          unless warnings.empty?
            return verdict(:warn, warnings.join(" "), evidence: evidence, pointer: pointer, remediation: warn_remediation(compilation, model, warnings))
          end

          verdict(
            :pass,
            "Amounts are converted explicitly in decimal arithmetic, reject inexact values, and have an inverse for provider responses.",
            evidence: evidence,
            pointer: pointer
          )
        end

        private

        def failures(compilation, model, conversion)
          issues = []
          if model[:provider_scale].to_s == "unknown" || model.empty?
            issues << "The provider's money unit is unresolved, so no conversion can be trusted: the same integer may mean 150.00 or 1.50."
          end
          issues << "The amount reaches the provider without an explicit conversion instruction." if conversion.nil? && !identity?(model)
          if model[:dynamic] && !exponent_bound?(compilation, conversion)
            issues << "The scale is chosen at runtime from `#{exponent_source(conversion)}`, which the target profile does not define: the conversion factor is undefined."
          end
          issues << "The conversion runs in binary floating point, which cannot represent money exactly." if float?(model, conversion)
          if conversion && lossy?(conversion) && rounding_policy(conversion).nil?
            issues << "The conversion loses precision without declaring a rounding policy."
          end
          issues
        end

        def warnings(compilation, model, conversion)
          issues = []
          issues << "Amounts are converted towards the provider only: nothing converts a provider amount back into platform units." unless invertible?(compilation)
          if conversion&.opcode == :round_integer && !exact?(conversion)
            issues << "The provider accepts whole currency units only, so any sub-unit remainder of a platform amount is rounded away (#{rounding_policy(conversion)})."
          end
          if multi_currency_fixed_scale?(model)
            issues << "One fixed scale factor of #{model[:factor]} is applied to several currencies whose minor-unit exponents differ."
          end
          issues
        end

        def fail_remediation(compilation, model)
          return "Bind the runtime exponent: expose it on the platform operation, or derive it from the currency with an explicit table. A scale the program cannot name is a scale nobody reviewed." if model[:dynamic] && !exponent_bound?(compilation, find_instruction(compilation, :create_request, *MONEY_CONVERSION_OPCODES))

          "Record the currency, unit and rounding policy explicitly in the specification or in the decisions lock, and re-compile. Strict compilation refuses to guess for exactly this reason."
        end

        def warn_remediation(compilation, model, warnings)
          parts = []
          parts << "Lower an inverse conversion for the amounts returned by fetch_status and the callback, and reconcile the settled amount against the requested one before finalising." unless invertible?(compilation)
          parts << "Reject or re-quote operations whose platform amount is not a whole currency unit instead of rounding them; the difference is real money and it is unrecoverable." if warnings.any? { |issue| issue.include?("whole currency units") }
          parts << "Derive the factor per currency from #{model[:currency]} rather than from a single constant." if multi_currency_fixed_scale?(model)
          parts.join(" ")
        end

        def identity?(model)
          model[:factor].to_s == "1" && model[:platform_representation].to_s == model[:provider_representation].to_s
        end

        def float?(model, conversion)
          return true if FLOAT_REPRESENTATIONS.include?(model[:provider_representation].to_s)
          return true if FLOAT_REPRESENTATIONS.include?(model[:platform_representation].to_s)
          return false unless conversion

          conversion.arguments.values.any? { |value| value.is_a?(Float) } ||
            conversion.type.to_s.match?(/float|double/i)
        end

        def lossy?(conversion)
          %i[scale scale_currency round_integer].include?(conversion.opcode) && !exact?(conversion)
        end

        def exact?(conversion)
          conversion.arguments[:exact] == true
        end

        def rounding_policy(conversion)
          value = conversion.arguments[:rounding]
          value.nil? ? nil : value.to_s
        end

        def exponent_bound?(compilation, conversion)
          source = exponent_source(conversion)
          return false if source.nil?

          paths = Array(profile_operation_paths(compilation))
          paths.include?(source.to_s)
        end

        def exponent_source(conversion)
          return nil unless conversion

          source = conversion.arguments[:exponent]
          source ||= conversion.arguments[:currency] if conversion.arguments[:currency_exponents].is_a?(Hash)
          source&.to_s
        end

        def profile_operation_paths(compilation)
          mapping = compilation&.profile.respond_to?(:operation) ? (compilation.profile.operation || {}) : {}
          mapping.values.filter_map { |entry| entry.is_a?(Hash) ? entry["path"] : nil }
        end

        # HTTP response_paths and the callback transition operands are the
        # backend's executable contracts: ResponseEmitter decodes and reconciles
        # those amounts, while CallbackEmitter decodes before the platform hook.
        # An unrelated extract whose name contains "value" proves nothing.
        def invertible?(compilation)
          RESPONSE_PROCEDURES.any? do |name|
            next false if unsupported_procedure?(compilation, name)

            instructions = procedure_instructions(compilation, name)
            if name == :fetch_status
              instructions.any? do |item|
                item.opcode == :http_request && !item.arguments.dig(:response_paths, :amount).to_s.empty?
              end
            else
              transition = instructions.find { |item| item.opcode == :atomic_transition }
              operand = transition&.arguments&.fetch(:provider_amount, nil)
              operand && instructions.any? do |item|
                item.opcode == :extract && item.result == operand && !item.arguments[:path].to_s.empty?
              end
            end
          end
        end

        def multi_currency_fixed_scale?(model)
          model[:currency].to_s == "MULTI" && !model[:dynamic] && model[:factor].to_i > 1
        end

        def collect_evidence(compilation, model, conversion)
          entries = []
          entries << fact(
            "platform carries Money<#{model[:currency]},#{model[:platform_scale]},#{model[:platform_representation]}>; provider expects Money<#{model[:currency]},#{model[:provider_scale]},#{model[:provider_representation]}>#{model[:factor] ? " with factor #{model[:factor]}" : ''}",
            model[:source_pointer]
          )
          entries << conversion_evidence(compilation, conversion)
          entries << threshold_evidence(compilation, model)
          entries << inverse_evidence(compilation)
          entries << dynamic_evidence(compilation, model, conversion)
          entries.concat(money_diagnostics(compilation))
          entries.compact
        end

        def conversion_evidence(compilation, conversion)
          return fact("create_request contains no money conversion instruction", mir_ref(:create_request)) unless conversion

          arguments = conversion.arguments.map { |name, value| "#{name}: #{value}" }.join(", ")
          fact(
            "create_request lowers #{conversion.result} = #{conversion.opcode} #{arguments} : #{conversion.type}",
            mir_ref(:create_request)
          )
        end

        def threshold_evidence(compilation, model)
          minimum = find_instruction(compilation, :check_conditions, :const)
          return fact("the provider declares no minimum amount", model[:source_pointer]) if model[:provider_minimum].nil?
          return fact("the provider minimum #{model[:provider_minimum]} is not lowered into check_conditions", mir_ref(:check_conditions)) unless minimum

          fact(
            "the provider minimum of #{model[:provider_minimum]} #{model[:provider_scale]} units is folded to #{minimum.arguments[:value]} and compared as #{minimum.type} in check_conditions, so the guard speaks the platform's unit",
            mir_ref(:check_conditions)
          )
        end

        def inverse_evidence(compilation)
          return fact("the backend decodes amounts bound by response_paths/atomic_transition using the compiled money codec before reconciliation", mir_ref(:fetch_status)) if invertible?(compilation)

          readable = RESPONSE_PROCEDURES.reject { |name| unsupported_procedure?(compilation, name) }
          return fact("no response procedure was lowered, so no amount ever comes back") if readable.empty?

          fact(
            "#{readable.join(' and ')} have no bound response amount for backend decoding and reconciliation",
            mir_ref(readable.first)
          )
        end

        def dynamic_evidence(compilation, model, conversion)
          return nil unless model[:dynamic]

          source = exponent_source(conversion)
          bound = exponent_bound?(compilation, conversion)
          fact(
            "the scale is a runtime exponent read from `#{source}`; the target profile binds #{quote_list(profile_operation_paths(compilation).sort)}, so the source is #{bound ? 'bound' : 'unbound'}",
            model[:source_pointer]
          )
        end

        def money_diagnostics(compilation)
          %w[MONEY-UNIT-001 MONEY-UNIT-UNRESOLVED].flat_map do |diagnostic_code|
            diagnostics_with(compilation, diagnostic_code).map do |diagnostic|
              fact("compiler diagnostic #{diagnostic_code}: #{diagnostic.message}", diagnostic.pointer)
            end
          end
        end
      end
    end
  end
end
