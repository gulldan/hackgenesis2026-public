# frozen_string_literal: true

require "bigdecimal"
require_relative "lockfile"
require_relative "question"
require_relative "../diagnostics/diagnostic"
require_relative "../money/currency_registry"
require_relative "../source/json_pointer"

module PayCompiler
  module Decisions
    # Turns the unresolved parts of a compilation into concrete questions, and
    # applies recorded answers back onto the compilation mappings.
    #
    #   resolver = Resolver.new(compilation)
    #   resolver.questions                 # => [Question, ...]
    #   resolution = resolver.apply(lock)  # => Resolution
    #   resolution.apply_to_mappings(compilation.mappings)
    #
    # The compiler asks once and records the answer; it never guesses a value
    # that changes how much money moves.
    class Resolver
      # Tolerant reader: the resolver accepts a Compilation, a Struct or a plain
      # Hash so it can be exercised without booting the whole frontend.
      class << self
        def read(object, key)
          return nil if object.nil?

          if object.is_a?(Hash)
            return object[key] if object.key?(key)
            return object[key.to_s] if object.key?(key.to_s)
            return object[key.to_sym] if object.key?(key.to_sym)

            nil
          elsif object.respond_to?(key)
            object.public_send(key)
          end
        end
      end

      # Money first: it is the only decision that can move a wrong amount. The
      # contract role comes next, because it decides which endpoint every
      # remaining answer is about.
      ORDER = {
        "MONEY-EXPONENT-CONTESTED-001" => 0,
        "MONEY-UNIT-UNRESOLVED" => 0,
        "ROLE-AMBIGUOUS-001" => 1,
        "ROLE-UNRESOLVED-001" => 2,
        "TYPE-DISCRIM-001" => 3,
        "FIELD-REQUIRED-UNMAPPED-001" => 4,
        "WIRE-PARAM-UNBOUND-001" => 5,
        "STATUS-UNMAPPED-001" => 6,
        "SEC-WEBHOOK-001" => 7,
        # After the algorithm question: if the scheme itself is unresolved,
        # what the platform hands the service is not yet the operator's problem.
        "SEC-CALLBACK-ENVELOPE-001" => 8,
        "DIR-INBOUND-001" => 9,
        "DIR-AMBIGUOUS-001" => 10
      }.freeze

      # The wire locations a required request parameter travels in. They sit
      # between the axis and the parameter name in a field_source subject, so
      # that `field.source.query.locale` and a body field named `locale` stay
      # two decisions rather than one.
      PARAMETER_LOCATIONS = %w[query header path].freeze

      AMBIGUOUS_DIRECTION_SCORE = 3

      PLATFORM_STATUS_OPTIONS = [
        ["in_progress", "Non final. Polling and callbacks keep running; no money is released and nothing is refunded."],
        ["approved", "Final success. The platform treats the operation as paid and stops polling."],
        ["rejected", "Final failure. The platform releases the hold and stops polling."],
        ["unresolved", "Leave unresolved. The generated service refuses the transition and reports provider.unknown_status."]
      ].freeze

      def initialize(compilation)
        @compilation = compilation
        @question_builder = QuestionBuilder.new(compilation)
      end

      def questions
        @questions ||= question_builder.call
      end

      # The conditional-requirement rules the compiler reconstructed from field
      # prose, one per question on the `required_if` axis. They travel with the
      # resolution so the generated service can enforce the rule the operator
      # confirmed instead of a rule the compiler invented.
      def conditional_requirements
        @conditional_requirements ||= question_builder.conditional_requirements
      end

      def spec_digest
        Resolver.read(compilation, :spec_digest).to_s
      end

      def provider_name
        Resolver.read(compilation, :provider_name).to_s
      end

      def spec_name
        path = Resolver.read(compilation, :source_path).to_s
        path.empty? ? nil : File.basename(path)
      end

      # Matches recorded answers against the current questions.
      #
      # A question the overrides file does not answer stays unanswered unless it
      # carries an assumption, in which case the compiler takes the assumed
      # value and says so. A recorded answer always wins over an assumption.
      def apply(answers)
        lookup = answer_lookup(answers)
        digest = spec_digest
        applied = []
        stale = []
        unanswered = []
        assumed = []

        questions.each do |question|
          answer = lookup[question.id]
          if answer.nil?
            question.assumed? ? assumed << question : unanswered << question
          elsif answer.stale?(digest)
            stale << answer
            question.assumed? ? assumed << question : unanswered << question
          elsif question.valid?(answer.value)
            applied << answer
          else
            question.assumed? ? assumed << question : unanswered << question
          end
        end

        known = questions.map(&:id)
        orphans = lookup.values.reject { |answer| known.include?(answer.question_id) }.sort_by(&:question_id)

        Resolution.new(
          questions: questions,
          applied: applied.freeze,
          stale: stale.freeze,
          unanswered: unanswered.uniq.freeze,
          assumed: assumed.uniq.sort_by(&:subject).freeze,
          orphans: orphans.freeze,
          provider_name: provider_name.freeze,
          conditional_requirements: conditional_requirements.freeze
        )
      end

      # Convenience for a caller that already has a lock file on disk.
      def lockfile_with(answers, lockfile: nil)
        base = lockfile || Lockfile.empty(provider: provider_name, spec: spec_name, spec_digest: spec_digest)
        base.merge(answers, spec_digest: spec_digest, provider: provider_name, spec: spec_name)
      end

      private

      attr_reader :compilation, :question_builder

      def answer_lookup(answers)
        case answers
        when Lockfile
          answers.to_a.to_h { |answer| [answer.question_id, answer] }
        when Hash
          answers.each_with_object({}) do |(key, value), index|
            id = key.respond_to?(:id) ? key.id.to_s : key.to_s
            answer = value.is_a?(Answer) ? value : Answer.new(question_id: id, value: value, spec_digest: spec_digest)
            index[id] = answer
          end
        else
          Array(answers).to_h { |answer| [answer.question_id, answer] }
        end
      end
    end
  end
end

require_relative "resolver/resolution"
require_relative "resolver/question_builder"
