# frozen_string_literal: true

require "digest"

module PayCompiler
  module Decisions
    # One selectable answer with the consequence of choosing it. Descriptions
    # are shown verbatim in the prompt and in the lock file review, so they must
    # state what the generated integration will do, not how likely it is.
    Option = Data.define(:value, :description) do
      def initialize(value:, description: nil)
        raise ArgumentError, "option value must not be empty" if value.to_s.strip.empty?

        super(value: value.to_s, description: description.to_s)
      end
    end

    # A value the compiler is willing to take on its own when the overrides file
    # says nothing, together with the evidence that justifies it. An assumption
    # is never silent: it is reported as an info diagnostic, printed in the
    # integration guide, and replaced the moment the same question carries a
    # recorded answer. A question that decides how much money moves carries one
    # only when the document states the answer somewhere other than the amount
    # field itself; the field's own silence is never assumed away.
    Assumption = Data.define(:value, :rationale) do
      def initialize(value:, rationale:)
        raise ArgumentError, "assumption value must not be empty" if value.to_s.strip.empty?
        raise ArgumentError, "assumption #{value} must state why it is safe" if rationale.to_s.strip.empty?

        super(value: value.to_s.freeze, rationale: rationale.to_s.strip.freeze)
      end
    end

    # Length of the truncated SHA-256 used as a question identifier.
    QUESTION_ID_LENGTH = 16

    # The overrides file is organised by axis, not by diagnostic code: an
    # operator asks "what unit is the amount in", not "what does MONEY-UNIT-001
    # mean". Subjects stay stable because question identity is derived from
    # them; the axis is the readable name printed next to every decision.
    AXES = {
      "money.unit." => "amount_unit",
      "money.exponent." => "currency_exponent",
      "role." => "contract_role",
      "field.required_if." => "required_if",
      "field.source." => "field_source",
      "webhook.signature_encoding." => "signature_encoding",
      "webhook.signature_algorithm." => "signature_algorithm",
      "webhook.signature_material." => "signature_material",
      "webhook.unverified_callback." => "unverified_callback",
      "status." => "status_mapping",
      "direction." => "direction"
    }.freeze

    # A decision the compiler refuses to invent.
    #
    # The identifier is derived from the diagnostic code, the JSON Pointer and
    # the subject, so the same open question keeps the same id across
    # recompilations, across reorderings of the specification and across
    # unrelated edits. That is what lets a recorded answer survive regeneration.
    Question = Data.define(:id, :code, :subject, :prompt, :options, :default, :pointer, :assumption, :blocking) do
      def initialize(code:, subject:, prompt:, options:, default:, pointer: nil, id: nil, assumption: nil, blocking: false)
        normalized_code = code.to_s.tr("_", "-").upcase
        normalized_subject = subject.to_s.strip
        normalized_pointer = pointer.to_s.empty? ? nil : pointer.to_s
        normalized_options = Question.normalize_options(options)
        normalized_default = default.to_s

        raise ArgumentError, "question code must not be empty" if normalized_code.empty?
        raise ArgumentError, "question subject must not be empty" if normalized_subject.empty?
        raise ArgumentError, "question #{normalized_subject} needs at least one option" if normalized_options.empty?

        values = normalized_options.map(&:value)
        raise ArgumentError, "duplicate options for #{normalized_subject}: #{values.inspect}" unless values.uniq.length == values.length
        unless values.include?(normalized_default)
          raise ArgumentError, "default #{normalized_default.inspect} is not one of #{values.inspect}"
        end

        computed = Question.identify(normalized_code, normalized_pointer, normalized_subject)
        if id && id.to_s != computed
          raise ArgumentError, "question id #{id.inspect} does not match the derived id #{computed.inspect}"
        end

        normalized_assumption = Question.normalize_assumption(assumption)
        if normalized_assumption
          unless values.include?(normalized_assumption.value)
            raise ArgumentError,
              "assumption #{normalized_assumption.value.inspect} is not one of #{values.inspect}"
          end
          if normalized_assumption.value == "unresolved"
            raise ArgumentError, "an assumption that resolves nothing is not an assumption"
          end
        end

        super(
          id: computed,
          code: normalized_code,
          subject: normalized_subject,
          prompt: prompt.to_s,
          options: normalized_options.freeze,
          default: normalized_default,
          pointer: normalized_pointer,
          assumption: normalized_assumption,
          blocking: blocking ? true : false
        )
      end

      class << self
        # sha256(code \n pointer \n subject), truncated. Deterministic across
        # processes, machines and Ruby versions.
        def identify(code, pointer, subject)
          digest = Digest::SHA256.hexdigest([code, pointer, subject].join("\n"))
          digest[0, QUESTION_ID_LENGTH]
        end

        def normalize_options(options)
          Array(options).map do |option|
            case option
            when Option then option
            when Array then Option.new(value: option[0], description: option[1])
            when Hash then Option.new(value: option[:value] || option["value"], description: option[:description] || option["description"])
            else Option.new(value: option)
            end
          end
        end

        def normalize_assumption(assumption)
          case assumption
          when nil then nil
          when Assumption then assumption
          when Array then Assumption.new(value: assumption[0], rationale: assumption[1])
          when Hash
            Assumption.new(
              value: assumption[:value] || assumption["value"],
              rationale: assumption[:rationale] || assumption["rationale"]
            )
          else raise ArgumentError, "unsupported assumption #{assumption.class}"
          end
        end
      end

      # The readable name of the decision this question belongs to. Overrides
      # are grouped by axis in the documentation and in the lock file header.
      def axis
        AXES.find { |prefix, _name| subject.start_with?(prefix) }&.last || subject.split(".").first
      end

      def assumed?
        !assumption.nil?
      end

      # True when the finding this question answers is reported as an error, so
      # leaving it open keeps `compile` from clearing the integration. A
      # question that does not block is still worth answering; it is just not
      # what stands between the operator and a release.
      def blocking?
        blocking
      end

      def values
        options.map(&:value)
      end

      def option(value)
        options.find { |candidate| candidate.value == value.to_s }
      end

      def valid?(value)
        values.include?(value.to_s)
      end

      # Accepts an option value or a 1-based option number, as typed by a human.
      def resolve(input)
        text = input.to_s.strip
        return default if text.empty?
        return text if valid?(text)
        return nil unless text.match?(/\A[1-9]\d*\z/)

        options[Integer(text) - 1]&.value
      end

      def open?
        default == "unresolved"
      end
    end
  end
end
