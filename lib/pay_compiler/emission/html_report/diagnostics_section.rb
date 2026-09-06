# frozen_string_literal: true

module PayCompiler
  module Emission
    module HtmlReport
      class DiagnosticsSection
        SEVERITY_ORDER = %w[fatal error warning info].freeze

        def initialize(document)
          @document = document
        end

        def render
          document.section(
            "diagnostics",
            "Diagnostics",
            "Grouped by severity. Open a diagnostic to read the catalog explanation and the specification evidence behind it."
          ) do
            emit_severity_summary
            if context.diagnostics.empty?
              line("<p class=\"empty\">The compilation frontend reported no diagnostics.</p>")
              next
            end

            line("<div class=\"controls\">")
            line("<button type=\"button\" class=\"btn\" data-open=\"#diagnostics\">Expand all</button>")
            line("<button type=\"button\" class=\"btn\" data-close=\"#diagnostics\">Collapse all</button>")
            line("</div>")

            grouped_diagnostics.each do |severity, entries|
              line("<h3 class=\"sub-head sev-#{h(severity)}\">#{h(severity)} · #{entries.length}</h3>")
              entries.each_with_index { |diagnostic, index| emit_diagnostic(diagnostic, "#{severity}-#{index}") }
            end
          end
        end

        private

        attr_reader :document

        def context
          document.context
        end

        def compilation
          document.compilation
        end

        def spec
          document.spec
        end

        def line(text = "")
          document.line(text)
        end

        def h(value)
          document.h(value)
        end

        def emit_severity_summary
          line("<ul class=\"sevbar\">")
          SEVERITY_ORDER.each do |severity|
            count = context.diagnostics.count { |diagnostic| diagnostic["severity"].to_s == severity }
            line("<li class=\"sev-#{h(severity)}#{count.zero? ? ' zero' : ''}\"><span class=\"n\">#{h(count)}</span><span class=\"l\">#{h(severity)}</span></li>")
          end
          line("</ul>")
        end

        def grouped_diagnostics
          groups = context.diagnostics.group_by { |diagnostic| diagnostic["severity"].to_s }
          ordered = SEVERITY_ORDER.filter_map do |severity|
            entries = groups.delete(severity)
            [severity, document.sort_diagnostics(entries)] if entries
          end
          ordered + groups.keys.sort.map { |severity| [severity, document.sort_diagnostics(groups[severity])] }
        end

        def emit_diagnostic(diagnostic, key)
          code = diagnostic["code"].to_s
          severity = diagnostic["severity"].to_s
          entry = Diagnostics::Catalog.fetch(code)
          pointer = document.diagnostic_pointer(diagnostic)

          line("<details class=\"diag sev-#{h(severity)}\" id=\"diag-#{h(key)}\">")
          line("<summary>")
          line("<code class=\"code\">#{h(code)}</code>")
          line("<span class=\"msg\">#{h(diagnostic['message'])}</span>")
          line("<span class=\"ptr mono\">#{h(pointer || 'no pointer')}</span>")
          line("</summary>")
          line("<div class=\"diag-body\">")
          if entry
            line("<p class=\"diag-title\">#{h(entry[:title])}</p>")
            line("<p>#{h(entry[:explanation])}</p>")
            line("<p class=\"rem\"><strong>Remediation.</strong> #{h(entry[:remediation])}</p>")
          else
            line("<p class=\"muted\">No catalog entry is registered for this code.</p>")
          end
          line("<p class=\"hint\">#{h(diagnostic['hint'])}</p>") if diagnostic["hint"]
          emit_details_list(diagnostic)
          emit_evidence(pointer)
          line("</div>")
          line("</details>")
        end

        def emit_details_list(diagnostic)
          details = raw_details_for(diagnostic)
          return if details.nil? || details.empty?

          line("<dl class=\"kv\">")
          Support.canonical(Support.redact_sensitive(Support.plain(details))).each do |key, value|
            rendered = value.is_a?(Array) ? value.join(", ") : value.to_s
            line("<div><dt>#{h(key)}</dt><dd class=\"mono small\">#{h(rendered)}</dd></div>")
          end
          line("</dl>")
        end

        def raw_details_for(diagnostic)
          return nil unless compilation.respond_to?(:diagnostics)

          match = raw_diagnostics_by_key[[diagnostic["code"].to_s, diagnostic["message"].to_s]]
          match && Support.read(match, :details, default: nil)
        end

        # Indexed once. A fuzzed enum of two thousand statuses yields four
        # thousand findings, and a scan per finding took the report past the
        # fuzzer's deadline; the first raw entry per code and message is kept,
        # exactly what the scan used to return.
        def raw_diagnostics_by_key
          @raw_diagnostics_by_key ||= Array(compilation.diagnostics).each_with_object({}) do |candidate, index|
            key = [Support.read(candidate, :code).to_s, Support.sanitize_text(Support.read(candidate, :message))]
            index[key] ||= candidate
          end
        end

        def emit_evidence(pointer)
          return if pointer.nil?

          fragment = spec.fragment(pointer)
          unless fragment
            line("<p class=\"muted\">No specification fragment is available for this pointer at render time.</p>")
            return
          end

          line("<p class=\"frag-head\">Evidence · #{h(document.spec_name)}:#{h(fragment[:start_line])} · #{h(fragment[:exact] ? 'exact node' : 'nearest enclosing node')} <span class=\"mono small\">#{h(fragment[:pointer])}</span></p>")
          FragmentRenderer.new(document).render(fragment)
        end
      end
    end
  end
end
