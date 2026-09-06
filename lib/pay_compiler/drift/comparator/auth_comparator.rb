# frozen_string_literal: true

module PayCompiler
  module Drift
    module ComparatorSupport
      class AuthComparator
        def call(baseline:, candidate:)
          before = signature(baseline)
          after = signature(candidate)
          return [] if before == after

          [Change.new(
            kind: :auth_scheme_changed,
            severity: :breaking,
            subject: "authentication scheme",
            before: before.empty? ? nil : before,
            after: after.empty? ? nil : after,
            pointer: "#/components/securitySchemes",
            remediation: "Credentials change shape. Provision the new secret as an environment variable and re-compile before the old scheme is switched off; the two schemes are rarely accepted at the same time."
          )]
        end

        private

        def signature(compilation)
          Array(compilation.mappings[:auth]).map do |entry|
            %i[name type location parameter_name scheme].map { |key| "#{key}=#{entry[key] || entry[key.to_s]}" }.join(" ")
          end.uniq.sort.join("; ")
        end
      end
    end
  end
end
