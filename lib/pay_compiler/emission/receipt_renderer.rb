# frozen_string_literal: true

require_relative "support"
require_relative "../conformance/verification_status"

module PayCompiler
  module Emission
    class ReceiptRenderer
      def initialize(context)
        @context = context
      end

      def render
        lines = []
        lines << "# Integration Receipt: #{context.provider_name}"
        lines << ""
        lines << "This receipt records compiler decisions and unresolved risks. It contains no timestamps, credentials, or host-specific paths, so identical input produces identical output."
        lines << ""
        lines << "## Compilation identity"
        lines << ""
        lines << "- Provider: `#{md(context.provider_name)}`"
        lines << "- Source: `#{md(context.source_path || 'not recorded')}`"
        lines << "- Specification digest: `#{md(context.spec_digest || 'not recorded')}`"
        lines << "- Operations: #{context.operations.length}"
        lines << "- Diagnostics: #{context.diagnostics.length}"
        lines << ""
        emit_decisions(lines)
        emit_diagnostics(lines)
        emit_provenance(lines)
        lines.join("\n") << "\n"
      end

      private

      attr_reader :context

      def emit_decisions(lines)
        lines << "## Emission decisions"
        lines << ""
        lines << "| Decision | Result | Safety behavior |"
        lines << "| --- | --- | --- |"
        lines << "| Service class | `Provider::#{context.provider_class}Service` | Fixed platform namespace |"
        lines << "| Money transform | `× #{md(context.money_scale)}` → `#{md(context.money_representation)}` | `BigDecimal`, explicit rounding |"
        lines << "| Status vocabulary | #{context.status_map.length} resolved values | Unknown values stop the transition |"
        lines << "| Error vocabulary | #{context.error_map.length} resolved values | Unknown values become `provider_error` |"
        lines << "| Callback | #{context.callback? ? 'generated' : 'unsupported'} | #{context.signature_header ? "`#{md(context.signature_algorithm || 'unresolved')}` / `#{md(context.signature_encoding || 'unresolved')}` via `#{md(context.signature_header)}`" : 'No inferred signature bypass'} |"
        lines << "| Secrets | environment variables only | No credential material in artifacts |"
        lines << "| Generated self-consistency regression | `#{Conformance::VerificationStatus::SELF_CONSISTENCY_STATUS}` | Artifacts share one compilation context; run `conformance/run.rb` separately |"
        lines << "| Independent provider certification | `#{Conformance::VerificationStatus::INDEPENDENT_PROVIDER_CERTIFICATION}` | No provider-sourced oracle was supplied or invented |"
        lines << ""
      end

      def emit_diagnostics(lines)
        lines << "## Diagnostics"
        lines << ""
        if context.diagnostics.empty?
          lines << "No diagnostics were reported by the compilation frontend."
          lines << ""
          return
        end

        lines << "| Severity | Code | Message | Source | Hint |"
        lines << "| --- | --- | --- | --- | --- |"
        context.diagnostics.each do |diagnostic|
          source = diagnostic["source"]
          source_text = source.is_a?(Hash) ? source.map { |key, value| "#{key}=#{value}" }.sort.join(", ") : source
          lines << "| #{md(diagnostic['severity'])} | `#{md(diagnostic['code'])}` | #{md(diagnostic['message'])} | #{md(source_text)} | #{md(diagnostic['hint'])} |"
        end
        lines << ""
      end

      def emit_provenance(lines)
        lines << "## Provenance"
        lines << ""
        if context.provenance.nil? || context.provenance == {} || context.provenance == []
          lines << "No top-level provenance records were supplied. Method-level source locations are still preserved in `#{context.source_map_filename}` when operations contain source spans."
          lines << ""
          return
        end

        lines << "```json"
        lines.concat(Support.json(context.provenance).lines(chomp: true))
        lines << "```"
        lines << ""
      end

      def md(value)
        Support.markdown(value)
      end
    end
  end
end
