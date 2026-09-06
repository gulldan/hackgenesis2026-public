# frozen_string_literal: true

require_relative "rule"
require_relative "rules/idempotency_key"
require_relative "rules/final_status_rollback"
require_relative "rules/callback_signature"
require_relative "rules/callback_replay"
require_relative "rules/money_conversion"
require_relative "rules/event_status_agreement"
require_relative "rules/retry_classification"
require_relative "rules/error_vocabulary_coverage"

module PayCompiler
  module Safety
    # The audit result for one compilation.
    #
    #   ok                      - no rule found a live or unaccepted risk
    #   manual_review_required  - every risk is contained, but a human has to
    #                             accept the residual before go-live
    #   unsafe                  - at least one live risk; do not route money
    REPORT_STATUSES = %i[ok manual_review_required unsafe].freeze
    REPORT_LABELS = {
      ok: "OK",
      manual_review_required: "MANUAL REVIEW REQUIRED",
      unsafe: "UNSAFE"
    }.freeze

    Report = Data.define(:provider_name, :findings, :status) do
      class << self
        def build(provider_name:, findings:)
          entries = Domain::Immutable.deep_freeze(Array(findings).sort_by(&:sort_key))
          status = if entries.any?(&:fail?)
                     :unsafe
                   elsif entries.any?(&:warn?)
                     :manual_review_required
                   else
                     :ok
                   end
          new(provider_name: provider_name, findings: entries, status: status)
        end
      end

      def initialize(provider_name:, findings:, status:)
        normalized = status.to_sym
        raise ArgumentError, "unknown report status: #{status.inspect}" unless REPORT_STATUSES.include?(normalized)

        super(
          provider_name: provider_name.to_s.dup.freeze,
          findings: Domain::Immutable.deep_freeze(Array(findings)),
          status: normalized
        )
      end

      def counts
        {
          fail: findings.count(&:fail?), warn: findings.count(&:warn?),
          pass: findings.count(&:pass?), not_applicable: findings.count(&:not_applicable?)
        }.freeze
      end

      def label
        REPORT_LABELS.fetch(status)
      end

      def unsafe?
        status == :unsafe
      end

      def manual_review_required?
        status == :manual_review_required
      end

      def summary
        totals = counts
        "#{totals[:fail]} fail, #{totals[:warn]} warn, #{totals[:pass]} pass, #{totals[:not_applicable]} n/a " \
          "across #{findings.length} payment-safety #{findings.one? ? 'rule' : 'rules'}"
      end

      def to_h
        { provider: provider_name, status: status, counts: counts, findings: findings.map(&:to_h) }
      end
    end

    # Runs the rule registry over a compilation.
    #
    # The registry is open: `Auditor.new(rules: Auditor::DEFAULT + [MyRule.new])`
    # adds a house rule without touching the compiler. Rules are independent,
    # so one broken rule cannot prevent the remaining rules from running. An
    # unevaluated safety property is nevertheless a release-blocking failure.
    class Auditor
      DEFAULT = [
        Rules::IdempotencyKey,
        Rules::FinalStatusRollback,
        Rules::CallbackSignature,
        Rules::CallbackReplay,
        Rules::MoneyConversion,
        Rules::EventStatusAgreement,
        Rules::RetryClassification,
        Rules::ErrorVocabularyCoverage
      ].map { |rule| rule.new.freeze }.freeze

      class << self
        def call(compilation, rules: DEFAULT)
          new(rules: rules).call(compilation)
        end
      end

      def initialize(rules: DEFAULT)
        @rules = Array(rules).freeze
        raise ArgumentError, "at least one safety rule is required" if @rules.empty?

        duplicates = @rules.map(&:code).tally.select { |_code, count| count > 1 }.keys.sort
        raise ArgumentError, "duplicate safety rule codes: #{duplicates.join(', ')}" unless duplicates.empty?
      end

      def call(compilation)
        raise ArgumentError, "compilation is required" if compilation.nil?

        Report.build(
          provider_name: compilation.provider_name,
          findings: rules.map { |rule| evaluate(rule, compilation) }
        )
      end

      private

      attr_reader :rules

      def evaluate(rule, compilation)
        finding = rule.call(compilation)
        raise TypeError, "#{rule.class} did not return a Safety::Finding" unless finding.is_a?(Finding)

        finding
      rescue StandardError => error
        Finding.new(
          code: rule_code(rule),
          title: rule_title(rule),
          status: :fail,
          message: "This rule could not be evaluated (#{error.class}).",
          evidence: [Evidence.new(fact: "rule class #{rule.class}")],
          remediation: "Fix the rule and re-run the audit before generating a production integration."
        )
      end

      def rule_code(rule)
        rule.code
      rescue StandardError
        "PAY-RULE-000"
      end

      def rule_title(rule)
        rule.title
      rescue StandardError
        rule.class.name.to_s
      end
    end
  end
end
