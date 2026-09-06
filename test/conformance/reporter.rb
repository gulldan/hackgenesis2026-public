# frozen_string_literal: true

require_relative "conformance_loop"

# The human-readable face of the generated self-consistency regression, behind
# `rake conformance`. It is not independent provider certification.
# Rows stream out as each specification finishes, so a long run is never
# silent, and the details of every disagreement with expectations.yml are
# printed after the table.
module ConformanceReport
  HEADING = "spec"

  class << self
    # Returns true when every specification matched its recorded expectation.
    def call(groups: ConformanceLoop::GROUPS, out: $stdout, expectations: ConformanceLoop.expectations, environment: ENV)
      selected = ConformanceLoop.selected_expectations(expectations: expectations, groups: groups, environment: environment)
      width = [selected.map { |expectation| expectation.spec.length }.max.to_i, HEADING.length].max
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      out.puts("PayCompiler generated self-consistency regression: #{groups.join(', ')} " \
               "(split: #{ConformanceLoop.split_mode(environment)}; " \
               "independent provider certification: not_run; timeout #{ConformanceLoop.timeout_seconds}s per subprocess)")
      out.puts
      out.puts(header(width))
      verdicts = selected.map do |expectation|
        outcome = ConformanceLoop.run(expectation)
        verdict = ConformanceLoop.verdict(outcome)
        out.puts(row(width, outcome, verdict))
        out.flush
        [outcome, verdict]
      end

      summarize(out, verdicts, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
      verdicts.all? { |_outcome, verdict| verdict.ok? }
    end

    private

    def header(width)
      "  #{HEADING.ljust(width)}  #{'checks'.rjust(6)}  #{'failures'.rjust(8)}  #{'seconds'.rjust(7)}  verdict"
    end

    def row(width, outcome, verdict)
      "  #{outcome.expectation.spec.ljust(width)}  #{cell(outcome, :checks)}  #{cell(outcome, :failures, 8)}  " \
        "#{format('%.2f', outcome.seconds).rjust(7)}  #{verdict.label}#{annotation(outcome, verdict)}"
    end

    def cell(outcome, field, width = 6)
      (outcome.error? ? "-" : outcome.public_send(field).to_s).rjust(width)
    end

    # The table stays scannable; anything that needs a sentence is printed
    # below it. Only the two facts a reader would otherwise misread go here:
    # a fixed non-zero failure count, and checks that assert nothing.
    def annotation(outcome, verdict)
      return " (нет содержательных проверок)" if verdict.status == :not_applicable
      return "" unless verdict.ok?

      [
        outcome.failures.positive? ? "зафиксировано #{outcome.failures}" : nil,
        outcome.placeholder.positive? ? "#{outcome.placeholder} заглушек" : nil,
      ].compact.then { |notes| notes.empty? ? "" : " (#{notes.join(', ')})" }
    end

    def summarize(out, verdicts, seconds)
      outcomes = verdicts.map(&:first)
      drifted = verdicts.reject { |_outcome, verdict| verdict.ok? }
      out.puts
      out.puts(totals(outcomes, drifted, seconds))
      return if drifted.empty?

      out.puts
      drifted.each do |_outcome, verdict|
        out.puts(verdict.message)
        out.puts
      end
      out.puts("Расхождения выше: runtime failures нужно исправить; coverage drift требует review expectations.yml.")
    ensure
      out.flush
    end

    def totals(outcomes, drifted, seconds)
      placeholder = outcomes.sum(&:placeholder)
      substantive = placeholder.positive? ? " (содержательных #{outcomes.sum(&:substantive)})" : ""
      "  #{outcomes.length} спек, #{outcomes.sum(&:checks)} checks#{substantive}, #{outcomes.sum(&:failures)} failures, " \
        "#{drifted.length} расхождений с expectations.yml, #{format('%.1f', seconds)}s"
    end
  end
end
