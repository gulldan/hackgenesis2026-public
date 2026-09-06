# frozen_string_literal: true

module PayCompiler
  module Emission
    module HtmlReport
      class CodeSection
        def initialize(document)
          @document = document
        end

        def render
          document.section(
            "code",
            "Generated Ruby",
            "#{context.service_filename} · lines with a source map entry are highlighted and link to their provenance card."
          ) do
            line("<div class=\"controls\">")
            line("<button type=\"button\" class=\"btn\" data-only=\"#code\">Only mapped lines</button>")
            line("<button type=\"button\" class=\"btn\" data-all=\"#code\">All lines</button>")
            line("<span class=\"legend\"><i class=\"sw prov\"></i>provenance</span>")
            line("<span class=\"legend\"><i class=\"sw sect\"></i>mapped section</span>")
            line("</div>")
            line("<div class=\"listing scroll\">")
            document.ruby_lines.each_with_index do |text, index|
              emit_code_line(index + 1, text)
            end
            line("</div>")
          end
        end

        private

        attr_reader :document

        def context
          document.context
        end

        def line(text = "")
          document.line(text)
        end

        def h(value)
          document.h(value)
        end

        def emit_code_line(number, text)
          mapping = document.mapping_for_line(number)
          title = mapping && (mapping[:pointer] || "#{mapping[:symbol]} (no source span)")
          line("<div class=\"#{line_class(mapping)}\" id=\"L#{h(number)}\"#{title ? " title=\"#{h(title)}\"" : ''}>")
          if mapping
            line("<a class=\"no\" href=\"##{h(mapping[:anchor])}\">#{h(number)}</a>")
          else
            line("<span class=\"no\">#{h(number)}</span>")
          end
          line("<span class=\"tx\">#{h(text)}</span>")
          line("</div>")
        end

        def line_class(mapping)
          return "ln" if mapping.nil?

          mapping[:pointer] ? "ln prov" : "ln sect"
        end
      end
    end
  end
end
