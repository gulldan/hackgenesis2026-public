# frozen_string_literal: true

module PayCompiler
  module Emission
    module HtmlReport
      class ProvenanceSection
        def initialize(document)
          @document = document
          @fragment_renderer = FragmentRenderer.new(document)
        end

        def render
          document.section(
            "provenance",
            "Provenance",
            "Why the generated Ruby looks the way it does: every mapped range of the service is shown next to the specification fragment that produced it."
          ) do
            emit_provenance_entries
            emit_decision_records
          end
        end

        private

        attr_reader :document, :fragment_renderer

        def context
          document.context
        end

        def spec
          document.spec
        end

        def mappings
          document.mappings
        end

        def line(text = "")
          document.line(text)
        end

        def h(value)
          document.h(value)
        end

        def emit_provenance_entries
          if mappings.empty?
            line("<p class=\"empty\">The renderer produced no source map entries.</p>")
            return
          end

          line("<div class=\"prov-list\">")
          mappings.each { |mapping| emit_provenance_entry(mapping) }
          line("</div>")
        end

        def emit_provenance_entry(mapping)
          pointer = mapping[:pointer]
          fragment = pointer && spec.fragment(pointer)
          line("<article class=\"prov#{fragment ? '' : ' thin'}\" id=\"#{h(mapping[:anchor])}\">")
          line("<header>")
          line("<code class=\"sym\">#{h(mapping[:symbol])}</code>")
          line("<a class=\"lines\" href=\"#L#{h(mapping[:start_line])}\">#{h(context.service_filename)}:#{h(mapping[:start_line])}–#{h(mapping[:end_line])}</a>")
          line("<span class=\"ptr mono\">#{h(pointer || 'no source span recorded')}</span>")
          line("</header>")
          if fragment
            line("<p class=\"frag-head\">#{h(document.spec_name)}:#{h(fragment[:start_line])}–#{h(fragment[:end_line])} · #{h(fragment[:exact] ? 'exact node' : 'nearest enclosing node')}</p>")
            fragment_renderer.render(fragment)
            emit_related_diagnostics(pointer)
          elsif pointer
            line("<p class=\"muted\">The pointer is recorded, but the specification is not readable at render time, so no fragment is shown.</p>")
          else
            line("<p class=\"muted\">This construct is generated from the target profile contract rather than from a single specification node.</p>")
          end
          line("</article>")
        end

        def emit_related_diagnostics(pointer)
          related = context.diagnostics.select do |diagnostic|
            candidate = document.diagnostic_pointer(diagnostic).to_s
            next false if candidate.empty?

            candidate == pointer || candidate.start_with?("#{pointer}/") || pointer.start_with?("#{candidate}/")
          end
          return if related.empty?

          line("<ul class=\"rel\">")
          document.sort_diagnostics(related).each do |diagnostic|
            line("<li class=\"sev-#{h(diagnostic['severity'])}\"><code>#{h(diagnostic['code'])}</code> #{h(diagnostic['message'])}</li>")
          end
          line("</ul>")
        end

        def emit_decision_records
          records = document.provenance_records
          line("<h3 class=\"sub-head\">Decision records</h3>")
          if records.empty?
            line("<p class=\"empty\">The frontend attached no decision records to this compilation.</p>")
            return
          end

          line("<div class=\"scroll\">")
          line("<table class=\"compact\">")
          line("<thead><tr><th>Rule</th><th>Decision</th><th>Pointer</th><th>Evidence</th></tr></thead>")
          line("<tbody>")
          records.each do |record|
            line("<tr>")
            line("<td class=\"mono\">#{h(record[:rule])}</td>")
            line("<td>#{document.badge(record[:decision], record[:decision])}</td>")
            line("<td class=\"mono small\">#{h(record[:pointer] || '—')}</td>")
            line("<td class=\"small\">#{h(record[:evidence])}</td>")
            line("</tr>")
          end
          line("</tbody></table></div>")
        end
      end
    end
  end
end
