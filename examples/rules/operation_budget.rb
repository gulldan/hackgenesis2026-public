# frozen_string_literal: true

require_relative "../../lib/pay_compiler"

module HouseRules
  # An organization's review budget is configuration, not provider-specific
  # behavior. This trusted Ruby extension adds a rule to the built-in registry.
  class OperationBudget < PayCompiler::Safety::Rule
    def initialize(limit:)
      @limit = Integer(limit)
      raise ArgumentError, "limit must be positive" unless @limit.positive?
    end

    def code
      "ORG-OPERATION-BUDGET-001"
    end

    def title
      "Organization operation review budget"
    end

    def call(compilation)
      count = compilation.operations.length
      verdict(
        count <= @limit ? :pass : :fail,
        "Specification declares #{count} operations; organization review budget is #{@limit}.",
        evidence: [fact("operation count: #{count}")],
        remediation: "Review the operation scope and explicitly increase the organization's budget."
      )
    end
  end
end
