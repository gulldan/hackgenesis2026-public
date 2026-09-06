# frozen_string_literal: true

require_relative "conformance_loop"

# Rewrites the coverage numbers in expectations.yml from a fresh generated
# self-consistency run, behind `rake conformance:record`. Runtime failures are
# never recordable: zero failures is a categorical gate, not a baseline field
# that can be ratcheted upward.
#
# Only the number lines of each recorded specification are rewritten, so the
# header comments and the layout of the file survive untouched. A specification
# whose loop did not run at all keeps its recorded numbers, as do explicit
# `not_applicable` and `rejected` lifecycles: moving into or out of either mode
# needs a human-reviewed reason, not a measurement.
module ConformanceRecorder
  NUMBERS = /^(\s*)(checks|failures|placeholder):\s*\d+\s*$/
  PROVIDER = /^\s*-?\s*provider:\s*(\S+)\s*$/

  class << self
    # Returns the specifications whose numbers moved, as provider => numbers.
    def call(
      groups: ConformanceLoop::GROUPS,
      out: $stdout,
      path: ConformanceLoop::EXPECTATIONS_PATH,
      runner: ConformanceLoop.method(:run),
      environment: ENV
    )
      expectations = ConformanceLoop.selected_expectations(
        expectations: ConformanceLoop.expectations(path), groups: groups, environment: environment
      )
      recorded = expectations.to_h { |expectation| [expectation.provider, measure(expectation, out, runner)] }.compact

      persist(path, recorded)
      changed = drift(expectations, recorded)
      report(out, changed, path)
      changed
    end

    private

    def persist(path, recorded)
      return if recorded.empty?

      original = File.read(path)
      updated = rewrite(original.lines, recorded)
      File.write(path, updated) unless updated == original
    end

    def measure(expectation, out, runner)
      if expectation.not_applicable? || expectation.rejected?
        out.puts("  #{expectation.spec}: не трогаю, lifecycle требует решения человека")
        return
      end

      outcome = runner.call(expectation)
      if outcome.error?
        out.puts("  #{expectation.spec}: не записано, прогон не состоялся — #{outcome.error}")
        return
      end
      if outcome.create_unresolved
        out.puts("  #{expectation.spec}: не записано, роль create не разрешена — нужно решение человека, см. `rake conformance`")
        return
      end
      unless outcome.failures.zero?
        out.puts(
          "  #{expectation.spec}: не записано, #{outcome.failures} runtime failure(s) — " \
          "zero-failure gate нельзя превратить в baseline"
        )
        return
      end

      out.puts("  #{expectation.spec}: #{outcome.checks} checks, #{outcome.failures} failures")
      { checks: outcome.checks, failures: outcome.failures, placeholder: outcome.placeholder }
    end

    def drift(expectations, recorded)
      expectations.each_with_object({}) do |expectation, changed|
        numbers = recorded[expectation.provider]
        next if numbers.nil?
        next if numbers.all? { |field, value| expectation.public_send(field) == value }

        changed[expectation.provider] = numbers
      end
    end

    def rewrite(lines, recorded)
      provider = nil
      lines.map do |line|
        provider = Regexp.last_match(1) if PROVIDER.match(line)
        numbers = recorded[provider]
        match = NUMBERS.match(line)
        next line unless numbers && match

        "#{match[1]}#{match[2]}: #{numbers.fetch(match[2].to_sym)}\n"
      end.join
    end

    def report(out, changed, path)
      out.puts
      if changed.empty?
        out.puts("#{path}: числа не изменились")
        return
      end

      out.puts("#{path}: обновлено записей — #{changed.length}")
      changed.each do |provider, numbers|
        out.puts("  #{provider}: #{numbers.map { |field, value| "#{field}: #{value}" }.join(', ')}")
      end
      out.puts("Прочитай diff перед коммитом: coverage может меняться, runtime failures всегда обязаны оставаться нулём.")
    end
  end
end
