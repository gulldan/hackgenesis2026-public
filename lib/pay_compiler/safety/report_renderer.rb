# frozen_string_literal: true

require_relative "../emission/support"

module PayCompiler
  module Safety
    # Renders SAFETY.md.
    #
    # The audience is a payments risk reviewer, so the document reads like a
    # compiler listing rather than a brochure: one line per rule, worst first,
    # then the evidence that justifies each line with the JSON Pointer or MIR
    # procedure it came from, then a single verdict. No timestamps, no host
    # state, no adjectives that are not backed by a pointer.
    class ReportRenderer
      LEGEND = {
        "PASS" => "the risk is structurally impossible in this build",
        "WARN" => "the risk is contained; a human must accept the residual",
        "FAIL" => "the risk is live; do not route real money through this build",
        "N/A" => "the rule's subject does not exist in this build, so the rule was never reached - not a pass"
      }.freeze

      def initialize(context, report)
        @context = context
        @report = report
      end

      def render
        lines = []
        emit_header(lines)
        emit_summary(lines)
        emit_findings(lines)
        emit_verdict(lines)
        lines.join("\n") << "\n"
      end

      private

      attr_reader :context, :report

      def emit_header(lines)
        lines << "# Payment Safety Audit: #{context.provider_name}"
        lines << ""
        lines << "Every statement below is checked against the compiled integration - the typed model and the lowered procedures - not against the specification's prose. Each piece of evidence carries the JSON Pointer of the source construct, or the `mir:<procedure>` it was read from, so any line can be re-checked by hand."
        lines << ""
        lines << "- Provider: `#{md(context.provider_name)}`"
        lines << "- Specification: `#{md(context.source_path || 'not recorded')}`"
        lines << "- Specification digest: `#{md(context.spec_digest || 'not recorded')}`"
        lines << "- Generated service: `#{md(context.service_filename)}`"
        totals = report.counts
        lines << "- Rules evaluated: #{report.findings.length}"
        lines << "- Result: #{report.label} — #{totals[:fail]} fail, #{totals[:warn]} warn, #{totals[:pass]} pass, #{totals[:not_applicable]} n/a"
        lines << ""
      end

      def emit_summary(lines)
        lines << "## Summary"
        lines << ""
        lines << "```text"
        if report.findings.empty?
          lines << "(no rules were evaluated)"
        else
          width = report.findings.map { |finding| finding.code.length }.max
          report.findings.each do |finding|
            lines << "#{finding.label.ljust(4)}  #{finding.code.ljust(width)}  #{one_line(finding.message)}"
          end
        end
        lines << "```"
        lines << ""
        lines << LEGEND.map { |label, meaning| "`#{label}` #{meaning}" }.join(" · ")
        lines << ""
      end

      def emit_findings(lines)
        lines << "## Findings"
        lines << ""
        if report.findings.empty?
          lines << "No rules were evaluated."
          lines << ""
          return
        end

        report.findings.each { |finding| emit_finding(lines, finding) }
      end

      def emit_finding(lines, finding)
        lines << "### #{finding.label}  #{finding.code}  #{md(finding.title)}"
        lines << ""
        lines << md(finding.message)
        lines << ""
        lines << "Evidence:"
        lines << ""
        if finding.evidence.empty?
          lines << "- *(none recorded)*"
        else
          finding.evidence.each do |evidence|
            location = evidence.pointer ? " — `#{md(evidence.pointer)}`" : ""
            lines << "- #{md(evidence.fact)}#{location}"
          end
        end
        lines << ""
        if finding.pointer
          lines << "Primary source: `#{md(finding.pointer)}`"
          lines << ""
        end
        if finding.remediation && !finding.remediation.empty?
          lines << "Fix: #{md(finding.remediation)}"
          lines << ""
        end
      end

      def emit_verdict(lines)
        totals = report.counts
        lines << "## Verdict"
        lines << ""
        lines << "```text"
        lines << "#{report.provider_name}: #{report.label}"
        lines << "  fail #{totals[:fail]}   warn #{totals[:warn]}   pass #{totals[:pass]}   n/a #{totals[:not_applicable]}"
        lines << "```"
        lines << ""
        lines << verdict_note
        lines << ""
        return if totals[:not_applicable].zero?

        lines << "#{totals[:not_applicable]} of the #{report.findings.length} rules did not apply to this build: the construct each one audits is not compiled here, so #{totals[:not_applicable] == 1 ? 'it was' : 'they were'} never reached. `N/A` is not a pass, and the pass total above excludes #{totals[:not_applicable] == 1 ? 'it' : 'them'}."
        lines << ""
      end

      def verdict_note
        case report.status
        when :unsafe
          "At least one live payment risk is present. The build must not be enabled for real money until every `FAIL` is closed or explicitly accepted in writing by the risk owner."
        when :manual_review_required
          "No live payment risk was found, but every `WARN` above is a residual that a human has to accept before go-live. Record the acceptance next to the diagnostic it refers to. `generation.json` reports `release.cleared=false` and `release.manual_review_required=true` while the artifacts are still written."
        else
          "No payment risk was found by the rules in this registry. The registry is not exhaustive: it bounds the risks it names, and nothing else."
        end
      end

      def one_line(value)
        collapsed = value.to_s.gsub(/\s+/, " ").strip
        collapsed.length > 120 ? "#{collapsed[0, 117]}..." : collapsed
      end

      def md(value)
        Emission::Support.markdown(value)
      end
    end
  end
end
