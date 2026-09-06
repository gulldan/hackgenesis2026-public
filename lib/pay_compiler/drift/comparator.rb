# frozen_string_literal: true

require_relative "change"
require_relative "comparator/auth_comparator"
require_relative "comparator/callback_comparator"
require_relative "comparator/compiled_model"
require_relative "comparator/decimal_comparator"
require_relative "comparator/money_comparator"
require_relative "comparator/operation_comparator"
require_relative "comparator/parameter_comparator"
require_relative "comparator/property_comparator"
require_relative "comparator/status_comparator"

module PayCompiler
  module Drift
    # Compares two compilations of the same integration and reports what the
    # upgrade actually changes about its meaning.
    #
    # Every detector works on the compiled model, so a change is reported once,
    # in platform terms, at the source construct that caused it - not once per
    # place the provider happened to repeat itself in YAML.
    class Comparator
      CONSTRAINTS = ComparatorSupport::PropertyComparator::CONSTRAINTS
      STATUS_FIELDS = ComparatorSupport::CompiledModel::STATUS_FIELDS
      EXAMPLE_KEYS = ComparatorSupport::CompiledModel::EXAMPLE_KEYS
      ISO_CURRENCY = ComparatorSupport::MoneyComparator::ISO_CURRENCY

      class << self
        def call(baseline:, candidate:)
          new(baseline: baseline, candidate: candidate).call
        end
      end

      def initialize(baseline:, candidate:)
        raise ArgumentError, "baseline compilation is required" if baseline.nil?
        raise ArgumentError, "candidate compilation is required" if candidate.nil?

        @baseline = baseline
        @candidate = candidate
      end

      def call
        detectors.each_with_object([]) do |detector, changes|
          changes.concat(detector.call(baseline: baseline, candidate: candidate))
        end.sort_by(&:sort_key).freeze
      end

      private

      attr_reader :baseline, :candidate

      def detectors
        model = ComparatorSupport::CompiledModel.new
        decimal_comparator = ComparatorSupport::DecimalComparator.new
        [
          ComparatorSupport::OperationComparator.new(model: model),
          ComparatorSupport::StatusComparator.new(model: model),
          ComparatorSupport::PropertyComparator.new(model: model, decimal_comparator: decimal_comparator),
          ComparatorSupport::ParameterComparator.new(model: model),
          ComparatorSupport::MoneyComparator.new(model: model, decimal_comparator: decimal_comparator),
          ComparatorSupport::AuthComparator.new,
          ComparatorSupport::CallbackComparator.new(model: model)
        ]
      end
    end
  end
end
