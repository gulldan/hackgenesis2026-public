# frozen_string_literal: true

require "cgi/escape"
require_relative "context"
require_relative "ruby_service_renderer"
require_relative "support"
require_relative "../diagnostics/catalog"
require_relative "../source/json_pointer"
require_relative "../source/map_builder"
require_relative "html_report/assets"
require_relative "html_report/spec_index"
require_relative "html_report/document"
require_relative "html_report/fragment_renderer"
require_relative "html_report/layout_renderer"
require_relative "html_report/compilation_sections"
require_relative "html_report/diagnostics_section"
require_relative "html_report/provenance_section"
require_relative "html_report/code_section"

module PayCompiler
  module Emission
    class HtmlReportRenderer
      def initialize(source, ruby: nil, compilation: nil)
        @document = HtmlReport::Document.new(source, ruby: ruby, compilation: compilation)
        @layout = HtmlReport::LayoutRenderer.new(@document)
        @compilation_sections = HtmlReport::CompilationSections.new(@document)
        @diagnostics_section = HtmlReport::DiagnosticsSection.new(@document)
        @provenance_section = HtmlReport::ProvenanceSection.new(@document)
        @code_section = HtmlReport::CodeSection.new(@document)
      end

      def render
        document.reset
        document.line("<!DOCTYPE html>")
        document.line("<html lang=\"en\">")
        layout.emit_head
        document.line("<body>")
        layout.emit_header
        layout.emit_nav
        document.line("<main>")
        compilation_sections.emit_pipeline
        compilation_sections.emit_verification
        compilation_sections.emit_operations
        compilation_sections.emit_type_map
        diagnostics_section.render
        provenance_section.render
        code_section.render
        document.line("</main>")
        layout.emit_footer
        layout.emit_script
        document.line("</body>")
        document.line("</html>")
        document.to_s
      end

      private

      attr_reader :document, :layout, :compilation_sections, :diagnostics_section,
        :provenance_section, :code_section
    end
  end
end
