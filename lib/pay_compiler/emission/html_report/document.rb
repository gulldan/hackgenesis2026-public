# frozen_string_literal: true

module PayCompiler
  module Emission
    module HtmlReport
      class Document
        DECISION_ORDER = %w[explicit inferred unresolved].freeze

        attr_reader :context, :compilation, :ruby, :spec, :mappings

        def initialize(source, ruby: nil, compilation: nil)
          @context = source.respond_to?(:provider_slug) ? source : Context.new(source)
          @compilation = compilation || (source.respond_to?(:mir) ? source : nil)
          @ruby = ruby || RubyServiceRenderer.new(@context).render
          @spec = SpecIndex.new(
            @context.source_path,
            source_map: @compilation.respond_to?(:source_map) ? @compilation.source_map : nil,
            schema_count: @context.schemas.size
          )
          @mappings = build_mappings
          @out = []
        end

        def reset
          @out = []
          self
        end

        def line(text = "")
          @out << text
          self
        end

        def to_s
          @out.join("\n") << "\n"
        end

        def h(value)
          CGI.escapeHTML(value.to_s)
        end

        def meta(label, value, klass: nil)
          line("<div class=\"meta#{klass ? " #{h(klass)}" : ''}\">")
          line("<dt>#{h(label)}</dt>")
          line("<dd>#{h(value)}</dd>")
          line("</div>")
        end

        def badge(text, kind)
          "<span class=\"badge b-#{h(kind)}\">#{h(text)}</span>"
        end

        def section(id, title, subtitle = nil)
          line("<section id=\"#{h(id)}\"><div class=\"wrap\">")
          line("<h2>#{h(title)}</h2>")
          line("<p class=\"lede\">#{h(subtitle)}</p>") if subtitle
          yield
          line("</div></section>")
        end

        def diagnostic_pointer(diagnostic)
          source = diagnostic["source"]
          return nil unless source.is_a?(Hash)

          pointer = source["pointer"] || source[:pointer]
          pointer.to_s.empty? ? nil : pointer.to_s
        end

        def sort_diagnostics(entries)
          Array(entries).sort_by do |diagnostic|
            [diagnostic["code"].to_s, diagnostic_pointer(diagnostic).to_s, diagnostic["message"].to_s]
          end
        end

        def provenance_records
          @provenance_records ||= begin
            entries = case context.provenance
                      when Array then context.provenance
                      when Hash then context.provenance.values
                      else []
                      end
            entries.filter_map { |entry| provenance_record(entry) }
              .sort_by { |record| [record[:rule], record[:pointer].to_s, record[:evidence]] }
              .uniq
          end
        end

        def ruby_lines
          @ruby_lines ||= ruby.content.to_s.split("\n", -1).tap { |lines| lines.pop if lines.last == "" }
        end

        def mapping_for_line(number)
          line_index[number]
        end

        def provenance_line_count
          line_index.count { |_number, mapping| mapping[:pointer] }
        end

        def spec_name
          name = File.basename(context.source_path.to_s)
          name.empty? ? "not recorded" : name
        end

        def compiler_version
          recorded = Support.read(context.metadata, :compiler_version, default: nil)
          return recorded.to_s unless recorded.to_s.empty?
          return PayCompiler::VERSION if defined?(PayCompiler::VERSION)

          "not recorded"
        end

        def short_digest
          digest = context.spec_digest.to_s
          digest.empty? ? "not recorded" : digest[0, 16]
        end

        private

        def provenance_record(entry)
          return nil unless entry.is_a?(Hash)

          rule = Support.read(entry, :rule, default: nil)
          decision = Support.read(entry, :decision, default: nil)
          return nil if rule.nil? && decision.nil?

          source = Support.read(entry, :source, default: {})
          pointer = Support.read(source, :pointer, default: nil)
          evidence = Support.read(entry, :evidence, default: {})
          {
            rule: rule.to_s,
            decision: DECISION_ORDER.include?(decision.to_s) ? decision.to_s : "inferred",
            pointer: pointer.to_s.empty? ? nil : pointer.to_s,
            evidence: format_evidence(evidence)
          }
        end

        def format_evidence(evidence)
          plain = Support.plain(evidence)
          return collapse(plain.to_s) unless plain.is_a?(Hash)

          Support.canonical(plain).map do |key, value|
            rendered = value.is_a?(Array) ? value.join("/") : value.to_s
            "#{key}=#{collapse(rendered)}"
          end.join(" · ")
        end

        def collapse(text, limit = 200)
          value = text.to_s.gsub(/\s+/, " ").strip
          value.length > limit ? "#{value[0, limit]}…" : value
        end

        def line_index
          @line_index ||= mappings.each_with_object({}) do |mapping, index|
            (mapping[:start_line]..mapping[:end_line]).each do |number|
              current = index[number]
              index[number] = mapping if current.nil? || mapping[:length] < current[:length]
            end
          end
        end

        def build_mappings
          Array(ruby.mappings).filter_map do |mapping|
            start_line = Support.read(Support.read(mapping, :generated, default: {}), :start_line, default: nil)
            next nil unless start_line

            end_line = Support.read(Support.read(mapping, :generated, default: {}), :end_line, default: start_line) || start_line
            source = Support.plain(Support.read(mapping, :source, default: {}))
            pointer = source.is_a?(Hash) ? source["pointer"] : nil
            {
              symbol: Support.read(mapping, :symbol, default: "section").to_s,
              start_line: Integer(start_line),
              end_line: Integer(end_line),
              length: Integer(end_line) - Integer(start_line),
              pointer: pointer.to_s.empty? ? nil : pointer.to_s
            }
          end.sort_by { |mapping| [mapping[:start_line], mapping[:symbol]] }
            .each_with_index { |mapping, index| mapping[:anchor] = "prov-#{index + 1}" }
        end
      end
    end
  end
end
