# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require "tmpdir"
require "yaml"

# The generated self-consistency loop, driven exactly the way a person drives
# it: compile a specification into a throwaway directory with the real CLI,
# then execute the generated `conformance/run.rb` in a subprocess so the
# generated service talks to the generated mock provider over real HTTP.
#
# This is a regression harness, not independent provider certification: the
# service and the mock are generated from the same verified compilation.
#
# `test/conformance/end_to_end_test.rb` and `rake conformance` both go through
# this module, so the ratchet and the printed report can never disagree about
# what "green" means. Nothing here touches the repository's `output/`
# directory, and no port is ever pinned: the generated runner binds port 0.
module ConformanceLoop
  ROOT = File.expand_path("../..", __dir__)
  EXPECTATIONS_PATH = File.join(__dir__, "expectations.yml")
  SPLITS_PATH = File.join(ROOT, "docs/specs/SPLITS.tsv")
  CLI = File.join(ROOT, "bin", "paycompiler")
  LOCKS_DIR = File.join(ROOT, "docs/specs/locks")
  GROUPS = %w[synthetic real].freeze
  DEFAULT_TIMEOUT_SECONDS = 90
  # The generated runner closes with exactly this line; see
  # PayCompiler::Conformance::RunnerRenderer.
  SUMMARY = /^(\d+) checks, (\d+) failures$/
  # Generated scenarios that assert nothing are counted by the runner but are
  # not evidence of anything, so they are tracked apart
  # from the substantive checks. The suffix is a literal in the renderer
  # template, not a guess about wording.
  PLACEHOLDER_CHECK = /^  (?:ok|FAIL) .*, so process_callback is not exercised here$/
  # Why a specification may have no full lifecycle. The mock seeds a resource
  # when nothing creates one, so this no longer implies "no scenarios" — it is
  # printed to explain a result, never to decide one.
  UNRESOLVED_CODE = "ROLE-UNRESOLVED-001"
  CREATE_ROLE = "create"
  # A killed subprocess still holds the read end of the pipe for a moment; the
  # reader thread gets this long to drain it before it is abandoned.
  DRAIN_SECONDS = 5
  # Fallback for stripping `bundle exec` from a child when Bundler itself is
  # not loaded in this process.
  BUNDLER_VARIABLES = %w[BUNDLE_BIN_PATH BUNDLE_GEMFILE BUNDLER_SETUP BUNDLER_VERSION RUBYLIB RUBYOPT].freeze
  SPLIT_MODES = %w[train validation test review_test all].freeze
  # Real specification name => split. Synthetic specifications are always train.
  SPLITS = File.readlines(SPLITS_PATH, chomp: true).reject { |line| line.empty? || line.start_with?("#") }
    .to_h { |line| line.split("\t").first(2).reverse }.freeze

  # One recorded entry of expectations.yml. It records zero-failure scenario
  # counts, an explicitly inapplicable lifecycle, or an expected compiler
  # rejection with its exact diagnostics.
  Expectation = Data.define(:provider, :spec, :group, :checks, :failures, :placeholder, :reason, :rejections) do
    def rejected?
      !rejections.empty?
    end

    def not_applicable?
      checks.nil? && !rejected?
    end

    # Checks that assert something. This, not the presence of a create
    # operation, is what "applicable" means.
    def substantive
      checks.to_i - placeholder.to_i
    end

    def spec_path
      File.join(ROOT, spec)
    end

    def to_s
      "#{provider} (#{spec})"
    end

    def split
      return "train" unless group == "real"

      SPLITS.fetch(File.basename(spec)) { raise ArgumentError, "#{spec} is not assigned in docs/specs/SPLITS.tsv" }
    end
  end

  # What actually happened. `error` is set only when the loop could not produce
  # a summary at all: a compile failure, a crash, or a timeout.
  Outcome = Data.define(
    :expectation, :checks, :failures, :placeholder, :create_unresolved, :rejections, :error, :seconds, :output
  ) do
    def error?
      !error.nil?
    end

    # Checks that actually assert something about the integration.
    def substantive
      checks - placeholder
    end
  end

  # Verdicts that let the suite stay green: the numbers matched, the
  # specification still has no lifecycle, or its compile rejection is exact.
  PASSING_STATUSES = %i[ok not_applicable rejected].freeze

  Verdict = Data.define(:status, :label, :message) do
    def ok?
      PASSING_STATUSES.include?(status)
    end
  end

  ProcessResult = Data.define(:output, :status, :timed_out) do
    def ok?
      !timed_out && status.success?
    end

    def reason
      return "timed out" if timed_out
      return "killed by signal #{status.termsig}" if status.signaled?

      "exit status #{status.exitstatus}"
    end

    def expected_rejection_exit?
      !timed_out && status.exited? && status.exitstatus == 1
    end
  end

  # Statuses whose message carries the tail of the run, because someone has to
  # look at what broke.
  NOISY_STATUSES = %i[regression scenarios_lost placeholder_drift].freeze
  LABELS = {
    ok: "ok",
    not_applicable: "n/a",
    rejected: "rejected",
    unexpected_release: "РЕГРЕССИЯ",
    rejection_drift: "РЕГРЕССИЯ",
    regression: "РЕГРЕССИЯ",
    scenarios_lost: "РЕГРЕССИЯ",
    scenarios_gained: "ОБНОВИ",
    placeholder_drift: "ЗАГЛУШКИ",
    scenarios_collapsed: "РАЗБЕРИСЬ",
    scenarios_appeared: "ОБНОВИ",
    error: "ОШИБКА",
  }.freeze

  class << self
    def expectations(path = EXPECTATIONS_PATH)
      YAML.safe_load_file(path).fetch("specifications").map { |entry| expectation(entry, path) }.freeze
    end

    # Which groups run. `rake conformance` passes every group explicitly; under
    # `rake test` the environment decides, and the default is the cheap
    # synthetic group only.
    def selected_groups(environment = ENV)
      case environment["PAYCOMPILER_CONFORMANCE"].to_s.strip.downcase
      when "", "default", "synthetic" then ["synthetic"]
      when "all" then GROUPS
      when "real" then ["real"]
      when "none", "off", "0" then []
      else
        raise ArgumentError,
          "PAYCOMPILER_CONFORMANCE must be one of: synthetic, real, all, none"
      end
    end

    def split_mode(environment = ENV)
      mode = environment["PAYCOMPILER_SPLIT"].to_s.strip.downcase
      mode = "train" if mode.empty?
      return mode if SPLIT_MODES.include?(mode)

      raise ArgumentError, "PAYCOMPILER_SPLIT must be one of: #{SPLIT_MODES.join(', ')}"
    end

    def selected_expectations(expectations:, groups:, environment: ENV)
      mode = split_mode(environment)
      expectations.select do |expectation|
        groups.include?(expectation.group) && (mode == "all" || expectation.split == mode)
      end
    end

    def timeout_seconds(environment = ENV, path = EXPECTATIONS_PATH)
      override = environment["PAYCOMPILER_CONFORMANCE_TIMEOUT"].to_s.strip
      return Integer(override) unless override.empty?

      @timeout_seconds ||= Integer(YAML.safe_load_file(path).fetch("timeout_seconds", DEFAULT_TIMEOUT_SECONDS))
    end

    # Compiles into a temporary directory, runs the generated loop, and reports
    # the summary. Every temporary file is removed before returning.
    def run(expectation, timeout: timeout_seconds)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Dir.mktmpdir("paycompiler-conformance-") do |workspace|
        output = File.join(workspace, expectation.provider)
        compilation = compile(expectation, output, timeout)
        unless compilation.ok?
          rejections = rejection_codes(compilation.output)
          if expectation.rejected? && compilation.expected_rejection_exit? && !rejections.empty?
            return Outcome.new(
              expectation: expectation, checks: 0, failures: 0, placeholder: 0,
              create_unresolved: false, rejections: rejections, error: nil,
              seconds: elapsed(started), output: compilation.output
            )
          end
          return failed(expectation, started, "compilation #{compilation.reason}", compilation.output)
        end

        if expectation.rejected?
          return Outcome.new(
            expectation: expectation, checks: 0, failures: 0, placeholder: 0,
            create_unresolved: false, rejections: [], error: nil,
            seconds: elapsed(started), output: compilation.output
          )
        end

        # A non-zero exit with a parseable summary is a measured regression,
        # not an infrastructure error; verdict() applies the zero-failure gate.
        execution = execute([RbConfig.ruby, File.join("conformance", "run.rb")], chdir: output, timeout: timeout)
        summary = execution.output.scan(SUMMARY).last
        if execution.timed_out
          return failed(expectation, started, "conformance/run.rb timed out after #{timeout}s and was killed", execution.output)
        end
        unless summary
          return failed(expectation, started, "conformance/run.rb printed no summary (#{execution.reason})", execution.output)
        end

        Outcome.new(
          expectation: expectation,
          checks: Integer(summary[0]),
          failures: Integer(summary[1]),
          placeholder: execution.output.lines.count { |line| PLACEHOLDER_CHECK.match?(line.chomp) },
          create_unresolved: create_unresolved?(File.join(output, "diagnostics.json")),
          rejections: [],
          error: nil,
          seconds: elapsed(started),
          output: execution.output,
        )
      end
    end

    # The ratchet. Any coverage drift fails in both directions, while even one
    # runtime failure is categorically a regression and can never be accepted
    # as a baseline.
    def verdict(outcome)
      return Verdict.new(status: :error, label: LABELS[:error], message: error_message(outcome)) if outcome.error?

      status = classify(outcome.expectation, outcome)
      Verdict.new(status: status, label: LABELS.fetch(status), message: message_for(status, outcome))
    end

    # The compiler records its refusal to bind a create operation; that fact,
    # not a check count of zero, is what makes a lifecycle inapplicable.
    # ROLE-AMBIGUOUS-001 is deliberately not accepted here: it says the role WAS
    # assigned and the candidates merely tied, so the lifecycle exists.
    def create_unresolved?(diagnostics_path)
      return false unless File.file?(diagnostics_path)

      Array(JSON.parse(File.read(diagnostics_path))).any? do |diagnostic|
        diagnostic.is_a?(Hash) &&
          diagnostic["code"] == UNRESOLVED_CODE &&
          diagnostic.dig("details", "role") == CREATE_ROLE
      end
    rescue JSON::ParserError
      false
    end

    private

    def expectation(entry, path)
      group = entry.fetch("group")
      raise ArgumentError, "#{path}: unknown group #{group.inspect}" unless GROUPS.include?(group)

      numbers = lifecycle_numbers(entry, path)
      Expectation.new(provider: entry.fetch("provider"), spec: entry.fetch("spec"), group: group, **numbers)
    end

    # `lifecycle: not_applicable` replaces the numbers and demands a reason;
    # anything else must carry the numbers and nothing else.
    def lifecycle_numbers(entry, path)
      where = "#{path}: #{entry.fetch("provider")}"
      lifecycle = entry.fetch("lifecycle", "present")
      unless %w[present not_applicable rejected].include?(lifecycle)
        raise ArgumentError, "#{where}: lifecycle must be `present`, `not_applicable` or `rejected`, got #{lifecycle.inspect}"
      end

      if lifecycle == "not_applicable"
        reason = entry["reason"].to_s.strip
        raise ArgumentError, "#{where}: `lifecycle: not_applicable` requires a non-empty `reason`" if reason.empty?
        if lifecycle_numbers_present?(entry)
          raise ArgumentError, "#{where}: `lifecycle: not_applicable` cannot carry checks/failures/placeholder"
        end

        return { checks: nil, failures: nil, placeholder: nil, reason: reason, rejections: [] }
      end

      if lifecycle == "rejected"
        reason = entry["reason"].to_s.strip
        rejections = Array(entry["diagnostics"]).map(&:to_s).reject(&:empty?).uniq.sort
        raise ArgumentError, "#{where}: `lifecycle: rejected` requires a non-empty `reason`" if reason.empty?
        raise ArgumentError, "#{where}: `lifecycle: rejected` requires `diagnostics`" if rejections.empty?
        if lifecycle_numbers_present?(entry)
          raise ArgumentError, "#{where}: `lifecycle: rejected` cannot carry checks/failures/placeholder"
        end

        return { checks: nil, failures: nil, placeholder: nil, reason: reason, rejections: rejections.freeze }
      end

      failures = Integer(entry.fetch("failures"))
      unless failures.zero?
        raise ArgumentError,
          "#{where}: `failures` must be 0; generated self-consistency failures cannot be recorded as a passing baseline"
      end

      {
        checks: Integer(entry.fetch("checks")),
        failures: failures,
        placeholder: Integer(entry.fetch("placeholder", 0)),
        reason: nil,
        rejections: [],
      }
    end

    def lifecycle_numbers_present?(entry)
      %w[checks failures placeholder].any? { |field| entry.key?(field) }
    end

    def classify(expectation, outcome)
      # Zero failures is a categorical gate. Keep this before every lifecycle
      # or coverage branch so no expectation shape can turn a failing run green.
      return :regression unless outcome.failures.zero?

      if expectation.rejected?
        return :unexpected_release if outcome.rejections.empty?
        return outcome.rejections == expectation.rejections ? :rejected : :rejection_drift
      end
      return classify_without_scenarios(outcome) if expectation.not_applicable?
      # Losing every substantive scenario is not an ordinary count regression:
      # the harness stopped exercising the integration at all. It may be
      # correct for this specification, so a person decides — but never
      # silently, and never because a diagnostic said so.
      return :scenarios_collapsed if expectation.substantive.positive? && outcome.substantive.zero?

      if outcome.checks < expectation.checks then :scenarios_lost
      elsif outcome.checks > expectation.checks then :scenarios_gained
      elsif outcome.placeholder != expectation.placeholder then :placeholder_drift
      else :ok
      end
    end

    # `not_applicable` claims one thing only: nothing substantive ran. The
    # diagnostic explains why; it is not the test.
    def classify_without_scenarios(outcome)
      outcome.substantive.zero? ? :not_applicable : :scenarios_appeared
    end

    def message_for(status, outcome)
      return ok_message(status, outcome) if PASSING_STATUSES.include?(status)

      [
        "#{outcome.expectation}: #{headline(status)}",
        "  зафиксировано: #{expected(outcome.expectation)}",
        "  получено:      #{observed(outcome)}",
        "  #{advice(status, outcome)}",
        # Progress needs no evidence; a regression does.
        NOISY_STATUSES.include?(status) ? tail(outcome.output) : nil,
      ].compact.join("\n")
    end

    def ok_message(status, outcome)
      return "#{outcome.expectation}: #{observed(outcome)}, как зафиксировано" if status == :ok
      if status == :rejected
        return "#{outcome.expectation}: compilation rejected by #{outcome.rejections.join(', ')}, как зафиксировано"
      end

      "#{outcome.expectation}: содержательных проверок нет#{because(outcome)}, " \
        "как зафиксировано — #{outcome.expectation.reason}"
    end

    def headline(status)
      case status
      when :regression then "РЕГРЕССИЯ — падений стало больше"
      when :scenarios_lost then "РЕГРЕССИЯ — сценарии перестали генерироваться"
      when :scenarios_gained then "появились новые сценарии, обнови ожидание"
      when :placeholder_drift then "изменилось число проверок-заглушек, которые ничего не проверяют"
      when :scenarios_collapsed then "не осталось ни одной содержательной проверки"
      when :scenarios_appeared then "появились содержательные проверки, спека больше не n/a"
      when :unexpected_release then "неполная спецификация неожиданно прошла production gate"
      when :rejection_drift then "изменился набор причин, блокирующих production release"
      end
    end

    # Every failing verdict ends with the exact edit that resolves it.
    def advice(status, outcome)
      if status == :unexpected_release
        return "review the specification and remove `lifecycle: rejected` only after every recorded ambiguity is resolved"
      end
      if status == :rejection_drift
        return "review the new production-gate diagnostics; do not update them without validating the semantic change"
      end
      if status == :regression && !outcome.failures.zero?
        return "fix the generated integration; runtime failures must be zero and cannot be recorded as a baseline"
      end
      return numeric_advice(outcome) unless status == :scenarios_collapsed

      [
        "если харнесс действительно не может прогнать на этой спецификации ничего — замени числа на",
        "    lifecycle: not_applicable",
        "    reason: <почему на этой спецификации нечего прогонять>",
        "  иначе сценарии потеряны и это регрессия — чини компилятор, а не ожидание",
      ].join("\n")
    end

    def numeric_advice(outcome)
      placeholder = outcome.placeholder.positive? ? ", placeholder: #{outcome.placeholder}" : ""
      "обнови запись #{outcome.expectation.provider} в test/conformance/expectations.yml: " \
        "checks: #{outcome.checks}, failures: #{outcome.failures}#{placeholder}"
    end

    def error_message(outcome)
      ["#{outcome.expectation}: прогон не состоялся — #{outcome.error}", tail(outcome.output)].compact.join("\n")
    end

    def expected(expectation)
      return "compile rejected by #{expectation.rejections.join(', ')} (#{expectation.reason})" if expectation.rejected?
      return "содержательных проверок нет (#{expectation.reason})" if expectation.not_applicable?

      numbers(expectation.checks, expectation.failures, expectation.placeholder)
    end

    def observed(outcome)
      return "compile rejected by #{outcome.rejections.join(', ')}" unless outcome.rejections.empty?

      "#{numbers(outcome.checks, outcome.failures, outcome.placeholder)}#{because(outcome)}"
    end

    # The diagnostic annotates a result; it never decides one.
    def because(outcome)
      outcome.create_unresolved ? " [#{UNRESOLVED_CODE} для role=create]" : ""
    end

    def numbers(checks, failures, placeholder)
      text = "#{checks} checks, #{failures} failures"
      placeholder.to_i.positive? ? "#{text} (из них #{placeholder} заглушек)" : text
    end

    def tail(output, lines: 30)
      return if output.nil? || output.strip.empty?

      "  --- последние строки прогона ---\n" + output.lines.last(lines).map { |line| "  #{line}" }.join.chomp
    end

    def failed(expectation, started, error, output)
      Outcome.new(
        expectation: expectation,
        checks: 0,
        failures: 0,
        placeholder: 0,
        create_unresolved: false,
        rejections: [],
        error: error,
        seconds: elapsed(started),
        output: output,
      )
    end

    def elapsed(started)
      Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
    end

    def rejection_codes(output)
      output.to_s.scan(/^\s*(?:ERROR|FATAL) \[([A-Z0-9-]+)\]/).flatten.uniq.sort.freeze
    end

    def compile(expectation, output, timeout)
      lock = File.join(LOCKS_DIR, "#{File.basename(expectation.spec)}.lock.yml")
      execute(
        [
          RbConfig.ruby, CLI, "compile",
          "--spec", expectation.spec_path,
          "--provider", expectation.provider,
          "--output", output,
          *(File.file?(lock) ? ["--lock", lock] : [])
        ],
        chdir: ROOT,
        timeout: timeout,
      )
    end

    # Runs a command with a hard deadline. The child gets its own process
    # group, so a mock server that refuses to die takes the whole group with it
    # instead of hanging `rake test`.
    def execute(command, chdir:, timeout:)
      buffer = +""
      timed_out = false
      status = nil
      Open3.popen2e(child_environment, *command, chdir: chdir, pgroup: true) do |stdin, stream, wait_thread|
        stdin.close
        reader = drain(stream, buffer)
        if wait_thread.join(timeout)
          reader.join(DRAIN_SECONDS) || reader.kill
        else
          timed_out = true
          kill_group(wait_thread.pid)
          wait_thread.join
          reader.join(DRAIN_SECONDS) || reader.kill
        end
        status = wait_thread.value
      end
      ProcessResult.new(output: buffer, status: status, timed_out: timed_out)
    end

    # The compiler and everything it generates run on the standard library
    # alone. Driven from inside `bundle exec`, a child would inherit
    # RUBYOPT=-rbundler/setup and lose the bundled gems the generated code
    # requires (bigdecimal), so the bundler environment is stripped instead.
    def child_environment
      @child_environment ||=
        if defined?(Bundler) && Bundler.respond_to?(:unbundled_env)
          clean = Bundler.unbundled_env
          removed = ENV.keys.reject { |key| clean.key?(key) }.to_h { |key| [key, nil] }
          removed.merge(clean.reject { |key, value| ENV[key] == value })
        else
          BUNDLER_VARIABLES.to_h { |key| [key, nil] }
        end
    end

    def drain(stream, buffer)
      Thread.new do
        stream.each_line { |line| buffer << line }
      rescue IOError, Errno::EIO
        nil
      end
    end

    def kill_group(pid)
      Process.kill("KILL", -pid)
    rescue Errno::ESRCH, Errno::EPERM
      begin
        Process.kill("KILL", pid)
      rescue Errno::ESRCH
        nil
      end
    end
  end
end
