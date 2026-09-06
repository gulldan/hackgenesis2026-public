# frozen_string_literal: true

require_relative "../emission/support"
require_relative "change"

module PayCompiler
  module Drift
    # Renders a drift comparison for two audiences without changing a single
    # fact between them: `render_text` for the terminal, `render_markdown` for
    # a change record attached to the upgrade ticket.
    class ReportRenderer
      SEVERITY_NOTES = {
        breaking: "traffic that works today stops working",
        risky: "behaviour changes in a way that needs a decision",
        compatible: "no action required"
      }.freeze

      def initialize(changes, baseline: nil, candidate: nil)
        @changes = Array(changes).sort_by(&:sort_key).freeze
        @baseline = baseline
        @candidate = candidate
      end

      def render(format = :text)
        format.to_sym == :markdown ? render_markdown : render_text
      end

      def render_text
        lines = []
        lines << "Semantic drift: #{provider_name}  #{version(baseline)} -> #{version(candidate)}"
        lines << "  baseline   #{source_path(baseline)}"
        lines << "  candidate  #{source_path(candidate)}"
        lines << "  #{counts_sentence}"
        lines << ""
        if changes.empty?
          lines << "No semantic change. The two versions compile to the same integration meaning."
          lines << ""
        else
          code_width = changes.map { |change| change.code.length }.max
          label_width = changes.map { |change| change.label.length }.max
          changes.each do |change|
            lines << "#{change.label.ljust(label_width)}  #{change.code.ljust(code_width)}  #{change.subject}"
            lines << "  before   #{change.before}"
            lines << "  after    #{change.after}"
            lines << "  pointer  #{change.pointer || '(not recorded)'}"
            wrap(change.remediation).each_with_index do |part, index|
              lines << "  #{index.zero? ? 'fix     ' : '        '} #{part}"
            end
            lines << ""
          end
        end
        lines << verdict_line
        lines.join("\n") << "\n"
      end

      def render_markdown
        lines = []
        lines << "# Semantic Drift: #{provider_name} #{version(baseline)} -> #{version(candidate)}"
        lines << ""
        lines << "This is a diff of meaning, not of text. Both versions were compiled to the same typed model and compared construct by construct, so a threshold is reported in the platform's own units and a change is reported once, at the source that caused it."
        lines << ""
        lines << "- Baseline: `#{md(source_path(baseline))}`#{digest_suffix(baseline)}"
        lines << "- Candidate: `#{md(source_path(candidate))}`#{digest_suffix(candidate)}"
        lines << "- Result: #{counts_sentence}"
        lines << ""
        emit_table(lines)
        emit_details(lines)
        lines << "## Verdict"
        lines << ""
        lines << "```text"
        lines << verdict_line
        lines << "```"
        lines << ""
        lines.join("\n") << "\n"
      end

      def breaking?
        changes.any?(&:breaking?)
      end

      def counts
        {
          breaking: changes.count(&:breaking?),
          risky: changes.count(&:risky?),
          compatible: changes.count(&:compatible?)
        }.freeze
      end

      private

      attr_reader :changes, :baseline, :candidate

      def emit_table(lines)
        lines << "## Changes"
        lines << ""
        if changes.empty?
          lines << "No semantic change was detected."
          lines << ""
          return
        end

        lines << "| Severity | Code | Subject | Before | After |"
        lines << "| --- | --- | --- | --- | --- |"
        changes.each do |change|
          lines << "| #{change.label} | `#{md(change.code)}` | #{md(change.subject)} | #{md(change.before)} | #{md(change.after)} |"
        end
        lines << ""
      end

      def emit_details(lines)
        return if changes.empty?

        lines << "## Detail"
        lines << ""
        changes.each do |change|
          lines << "### #{change.label}  #{md(change.code)}  #{md(change.subject)}"
          lines << ""
          lines << "- Before: `#{md(change.before)}`"
          lines << "- After: `#{md(change.after)}`"
          lines << "- Source: `#{md(change.pointer || 'not recorded')}`"
          lines << "- Kind: `#{md(change.kind)}` (#{SEVERITY_NOTES.fetch(change.severity)})"
          lines << ""
          if change.remediation && !change.remediation.empty?
            lines << "Fix: #{md(change.remediation)}"
            lines << ""
          end
        end
      end

      def counts_sentence
        totals = counts
        "#{totals[:breaking]} breaking, #{totals[:risky]} risky, #{totals[:compatible]} compatible"
      end

      def verdict_line
        totals = counts
        return "Verdict: BREAKING - #{totals[:breaking]} change#{totals[:breaking] == 1 ? '' : 's'} must be resolved before this version is compiled for production." if totals[:breaking].positive?
        return "Verdict: REVIEW - no breaking change, but #{totals[:risky]} change#{totals[:risky] == 1 ? '' : 's'} need#{totals[:risky] == 1 ? 's' : ''} a decision." if totals[:risky].positive?

        "Verdict: COMPATIBLE - the upgrade changes nothing the integration depends on."
      end

      def provider_name
        [candidate, baseline].compact.map { |compilation| read(compilation, :provider_name) }.find { |name| !name.to_s.empty? } || "integration"
      end

      def version(compilation)
        hir = read(compilation, :hir)
        value = hir.respond_to?(:version) ? hir.version : nil
        value.to_s.empty? ? "unknown" : value.to_s
      end

      def source_path(compilation)
        value = read(compilation, :source_path)
        value.to_s.empty? ? "not recorded" : value.to_s
      end

      def digest_suffix(compilation)
        digest = read(compilation, :spec_digest).to_s
        digest.empty? ? "" : " (sha256 `#{md(digest)}`)"
      end

      def read(compilation, name)
        compilation.respond_to?(name) ? compilation.public_send(name) : nil
      end

      def wrap(text, width = 92)
        return [] if text.nil? || text.to_s.strip.empty?

        words = text.to_s.split(/\s+/)
        words.each_with_object([]) do |word, rows|
          if rows.empty? || (rows.last.length + word.length + 1) > width
            rows << word
          else
            rows[-1] = "#{rows.last} #{word}"
          end
        end
      end

      def md(value)
        Emission::Support.markdown(value)
      end
    end
  end
end
