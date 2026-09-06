# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "ripper"
require "stringio"
require "timeout"
require "tmpdir"

require_relative "mutator"

module PayCompilerFuzz
  ROOT = File.expand_path("../..", __dir__)

  # Specifications the fuzzer mutates. All small, all valid, all in-repo, so a
  # run needs no network and stays fast.
  BASE_SPECS = [
    "docs/provider_api.yaml",
    "docs/specs/fintrail.yaml",
    "docs/specs/steppepay.yaml",
    "docs/specs/cascade.yaml",
    "docs/specs/certgate.yaml",
    "docs/specs/novapay.v1.1.yaml",
  ].map { |relative| File.join(ROOT, relative) }.freeze

  Violation = Data.define(:invariant, :number, :detail) do
    def to_s
      "I#{number} #{invariant}: #{detail}"
    end
  end

  Outcome = Data.define(:sample, :mode, :exit_code, :duration, :stdout, :stderr, :error, :artifacts, :violations) do
    def clean?
      violations.empty?
    end

    def signature
      violations.map { |violation| "#{violation.number}:#{violation.invariant}" }.uniq.sort.join(",")
    end
  end

  # Runs the compiler over one generated input and checks the nine invariants
  # the compiler is supposed to hold for *any* byte string on --spec.
  #
  #   1  the run terminates inside the budget
  #   2  no unhandled exception and no backtrace ever reaches the caller
  #   3  the exit status is one of {0, 1, 2}
  #   4  a successful compile emits Ruby that Ripper.sexp accepts
  #   5  the same input compiled twice produces byte-identical artifacts
  #   6  nothing is written outside the --output allocation
  #   7  no credential-shaped value from the specification lands in an artifact
  #   8  publication follows the verdict: nothing on disk when the compilation
  #      failed, everything on disk plus exit 1 when it compiled but is not
  #      cleared for release
  #   9  a successful compilation never publishes an UNSAFE safety verdict
  class Runner
    ALLOWED_EXIT_CODES = [0, 1, 2].freeze
    DEFAULT_TIMEOUT = Float(ENV.fetch("FUZZ_TIMEOUT", "20"))

    # A stderr line that looks like a Ruby backtrace frame.
    BACKTRACE = %r{^\s*(from )?[^\s]+\.rb:\d+:in }

    # The two verdicts the CLI prints, one of which every compile run reaches.
    FAILED_MARKER = "Compilation failed."
    BLOCKED_MARKER = "Not cleared for production."
    # The published manifest of what the compiler decided. Reading the verdict
    # out of the artifacts, rather than out of the prose, keeps the oracle
    # independent of how the CLI phrases itself.
    DIAGNOSTICS_ARTIFACT = "diagnostics.json"
    # Open decisions block a release without being errors: nobody answered the
    # question, so there is nothing to call wrong. Mirrors
    # PayCompiler::Compilation::UNRESOLVED_DECISION_CODES, and
    # fuzz_test.rb asserts the two lists stay identical.
    UNRESOLVED_DECISION_CODES = %w[
      MONEY-FORMAT-UNRESOLVED
      MONEY-UNIT-UNRESOLVED
      STATUS-UNMAPPED-001
    ].freeze

    class << self
      def call(sample, **options)
        new(**options).call(sample)
      end
    end

    def initialize(mode: :inline, timeout: DEFAULT_TIMEOUT, provider: "fuzzprovider", check_determinism: true)
      @mode = mode
      @timeout = timeout
      @provider = provider
      @check_determinism = check_determinism
    end

    def call(sample)
      Dir.mktmpdir("paycompiler-fuzz-") do |sandbox|
        spec_path = File.join(sandbox, "spec#{sample.extension}")
        File.binwrite(spec_path, sample.content)
        before = tree(sandbox)
        run = execute(spec_path, File.join(sandbox, "out"))
        violations = check(sample, run, sandbox: sandbox, spec_path: spec_path, before: before)
        Outcome.new(
          sample: sample,
          mode: @mode,
          exit_code: run[:exit_code],
          duration: run[:duration],
          stdout: truncate(run[:stdout]),
          stderr: truncate(run[:stderr]),
          error: run[:error],
          artifacts: run[:artifacts],
          violations: violations,
        )
      end
    end

    private

    def truncate(text, limit: 4000)
      text.to_s.length > limit ? "#{text.to_s[0, limit]}\n...[truncated]" : text.to_s
    end

    # ------------------------------------------------------------- execution

    def execute(spec_path, output_dir)
      started = monotonic
      result = @mode == :subprocess ? run_subprocess(spec_path, output_dir) : run_inline(spec_path, output_dir)
      result.merge(
        duration: monotonic - started,
        artifacts: collect(output_dir),
        output_exists: File.exist?(output_dir),
      )
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def argv(spec_path, output_dir)
      ["compile", "--spec", spec_path, "--provider", @provider, "--output", output_dir]
    end

    def run_inline(spec_path, output_dir)
      out = StringIO.new
      err = StringIO.new
      code = nil
      error = nil
      begin
        Timeout.timeout(@timeout) do
          code = PayCompilerFuzz.cli.start(argv(spec_path, output_dir), out: out, err: err)
        end
      rescue Timeout::Error
        error = "TIMEOUT after #{@timeout}s"
      rescue SystemExit => exit_error
        code = exit_error.status
      rescue Exception => raised
        # Invariant 2 lives here: anything that escapes CLI#start is by
        # definition an unhandled exception, including SystemStackError and
        # NoMemoryError, which are exactly what a fuzzer is looking for.
        error = "#{raised.class}: #{raised.message}\n#{Array(raised.backtrace).first(8).join("\n")}"
      end
      { exit_code: code, stdout: out.string, stderr: err.string, error: error }
    end

    def run_subprocess(spec_path, output_dir)
      command = [RbConfig.ruby, File.join(ROOT, "bin", "paycompiler"), *argv(spec_path, output_dir)]
      stdout_read, stdout_write = IO.pipe
      stderr_read, stderr_write = IO.pipe
      pid = Process.spawn(*command, out: stdout_write, err: stderr_write, chdir: File.dirname(spec_path), pgroup: true)
      stdout_write.close
      stderr_write.close
      reader = Thread.new { [stdout_read.read, stderr_read.read] }
      status = wait_with_timeout(pid)
      stdout, stderr = reader.value
      [stdout_read, stderr_read].each(&:close)
      {
        exit_code: status&.exitstatus,
        stdout: stdout,
        stderr: stderr,
        error: status.nil? ? "TIMEOUT after #{@timeout}s" : signal_note(status),
      }
    end

    def signal_note(status)
      return nil if status.exited?

      "terminated by signal #{status.termsig}"
    end

    def wait_with_timeout(pid)
      deadline = monotonic + @timeout
      loop do
        _, status = Process.waitpid2(pid, Process::WNOHANG)
        return status if status
        break if monotonic > deadline

        sleep(0.01)
      end
      kill_group(pid)
      nil
    end

    def kill_group(pid)
      Process.kill("KILL", -Process.getpgid(pid))
      Process.waitpid2(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end

    # ------------------------------------------------------------- invariants

    def check(sample, run, sandbox:, spec_path:, before:)
      violations = []
      violations.concat(termination(run))
      violations.concat(unhandled(run))
      violations.concat(exit_code(run))
      violations.concat(syntax(run))
      violations.concat(sandboxed(sandbox, spec_path, before))
      violations.concat(determinism(spec_path, run)) if @check_determinism
      violations.concat(secrets(sample, run))
      violations.concat(release_publication(run))
      violations.concat(unsafe_publication(run))
      violations
    end

    def violation(number, name, detail)
      Violation.new(invariant: name, number: number, detail: detail)
    end

    def termination(run)
      return [] unless run[:error].to_s.start_with?("TIMEOUT")

      [violation(1, :termination, "did not finish within #{@timeout}s")]
    end

    def unhandled(run)
      found = []
      error = run[:error]
      found << violation(2, :unhandled_exception, error) if error && !error.start_with?("TIMEOUT")

      stderr = run[:stderr].to_s
      frames = stderr.lines.grep(BACKTRACE)
      found << violation(2, :backtrace_on_stderr, frames.first(3).join.strip) unless frames.empty?

      stderr.scan(/^fatal \[CLI-001\]: (.*)$/) do |(message)|
        reference = message.match(/\breference ([0-9a-f]{16})\b/)&.captures&.first
        detail = reference ? "CLI-001 reference #{reference}" : "CLI-001 without a correlation reference"
        found << violation(2, :internal_compiler_error, detail)
      end
      found
    end

    def exit_code(run)
      code = run[:exit_code]
      return [] if code.nil? # already reported as a timeout
      return [] if ALLOWED_EXIT_CODES.include?(code)

      [violation(3, :exit_code, "exit status #{code.inspect} is outside {0, 1, 2}")]
    end

    def syntax(run)
      run[:artifacts].filter_map do |name, digest_and_body|
        next unless name.end_with?(".rb")

        body = digest_and_body[:body]
        next if Ripper.sexp(body)

        violation(4, :generated_ruby_parses, "#{name} is not parseable Ruby (#{digest_and_body[:bytes]} bytes)")
      end
    end

    def determinism(spec_path, run)
      return [] unless run[:exit_code] == 0

      second = File.join(File.dirname(spec_path), "out-again")
      repeat = @mode == :subprocess ? run_subprocess(spec_path, second) : run_inline(spec_path, second)
      again = collect(second)
      FileUtils.remove_entry(second) if File.directory?(second)
      return [violation(5, :determinism, "second run exited #{repeat[:exit_code].inspect}, first exited 0")] if repeat[:exit_code] != 0

      first_digests = run[:artifacts].transform_values { |entry| entry[:digest] }
      second_digests = again.transform_values { |entry| entry[:digest] }
      return [] if first_digests == second_digests

      differing = (first_digests.keys | second_digests.keys).reject { |name| first_digests[name] == second_digests[name] }
      [violation(5, :determinism, "artifacts differ between two identical runs: #{differing.sort.join(', ')}")]
    end

    def sandboxed(sandbox, spec_path, before)
      outputs = [File.join(sandbox, "out"), File.join(sandbox, "out-again")]
      stray = tree(sandbox).reject do |path|
        path == spec_path || before.include?(path) || outputs.any? do |output|
          path.start_with?("#{output}/") || managed_release_path?(path, output)
        end
      end
      return [] if stray.empty?

      [violation(6, :sandboxed_writes, "wrote outside --output: #{stray.first(5).map { |path| path.delete_prefix("#{sandbox}/") }.join(', ')}")]
    end

    def secrets(sample, run)
      return [] unless sample.mutations.include?(:plant_secret)

      leaked = Mutator::CANARIES.each_with_object({}) do |(label, canary), found|
        hits = run[:artifacts].select { |_, entry| entry[:body].include?(canary) }.keys
        found[label] = hits unless hits.empty?
      end
      return [] if leaked.empty?

      detail = leaked.map { |label, files| "#{label} -> #{files.sort.join(', ')}" }.join("; ")
      [violation(7, :secret_leak, detail)]
    end

    # Invariant 8. Compiling and clearing for release are separate verdicts,
    # and publication has to follow the right one:
    #
    #   * a run that never produced a verified program publishes nothing — no
    #     artifact, not even an empty output directory;
    #   * a run that did produce one publishes the whole tree, and exits 1
    #     unless the published diagnostics are free of blockers, so a pipeline
    #     cannot promote an integration nobody cleared.
    #
    # Both halves are failures of the same contract, so both are reported here.
    def release_publication(run)
      code = run[:exit_code]
      return [] if code.nil? # already reported as a timeout

      return withheld_publication(run) if run[:artifacts].empty?

      published_release(run, code)
    end

    # Nothing was published. That is correct exactly when the compiler did not
    # reach a verified program. Saying the artifacts were written and writing
    # none is the same broken promise as publishing after a fatal, and an empty
    # output directory left behind is still a half-publication.
    # (Exit 0 with no artifacts at all is invariant 9's missing SAFETY.md.)
    def withheld_publication(run)
      if run[:stdout].to_s.include?(BLOCKED_MARKER)
        return [violation(8, :blocked_release_withheld_output, "announced written artifacts but published none")]
      end
      return [violation(8, :failed_compilation_left_output_path, "left the output path behind")] if run[:output_exists]

      []
    end

    def published_release(run, code)
      diagnostics = published_diagnostics(run)
      return [violation(8, :published_release_without_its_diagnostics, "published without a readable #{DIAGNOSTICS_ARTIFACT}")] if diagnostics.nil?

      names = run[:artifacts].keys.sort.first(5).join(", ")
      fatal = diagnostics.select { |entry| entry["severity"].to_s == "fatal" }.map { |entry| entry["code"] }.uniq
      blocking = blocking_codes(diagnostics)
      found = []
      if fatal.any?
        found << violation(8, :failed_compilation_published_output, "published #{names} after fatal #{fatal.sort.join(', ')}")
      elsif run[:stdout].to_s.include?(FAILED_MARKER)
        found << violation(8, :failed_compilation_published_output, "published #{names} after reporting a failed compilation")
      end
      if code.zero? && blocking.any?
        found << violation(8, :blocked_release_published_as_success, "exit 0 while #{blocking.join(', ')} still blocks the release")
      end
      if !code.zero? && blocking.empty? && fatal.empty? && !internal_error?(run)
        found << violation(8, :release_blocked_without_a_reason, "exit #{code} but #{DIAGNOSTICS_ARTIFACT} names nothing that blocks a release")
      end
      found
    end

    # An error-severity finding, or a decision nobody answered: either one
    # keeps `releasable?` false, so either one has to keep the exit code at 1.
    # A decision code demoted to information was settled by a stated assumption
    # - the finding stands, the decision does not - which is exactly what
    # PayCompiler::Compilation#unresolved? reads, so the oracle reads it too.
    def blocking_codes(diagnostics)
      diagnostics.select do |entry|
        severity = entry["severity"].to_s
        %w[error fatal].include?(severity) ||
          (UNRESOLVED_DECISION_CODES.include?(entry["code"]) && severity != "info")
      end.map { |entry| entry["code"] }.uniq.sort
    end

    def published_diagnostics(run)
      entry = run[:artifacts][DIAGNOSTICS_ARTIFACT]
      return nil unless entry

      parsed = JSON.parse(entry[:body])
      parsed.is_a?(Array) && parsed.all?(Hash) ? parsed : nil
    rescue JSON::ParserError
      nil
    end

    def internal_error?(run)
      run[:stderr].to_s.include?("[CLI-001]")
    end

    def unsafe_publication(run)
      return [] unless run[:exit_code] == 0

      safety = run[:artifacts]["SAFETY.md"]
      return [violation(9, :missing_safety_report, "successful compile did not publish SAFETY.md")] unless safety
      return [] unless safety[:body].match?(/(?:\A|\n)(?:- Result:|[^\n:]+:) UNSAFE(?:\s|$)/)

      [violation(9, :unsafe_build_published, "successful compile published an UNSAFE safety verdict")]
    end

    # ------------------------------------------------------------------ files

    def tree(directory)
      Dir.glob(File.join(directory, "**", "*"), File::FNM_DOTMATCH)
        .reject { |path| File.basename(path).start_with?(".", "..") && File.directory?(path) }
        .select { |path| File.file?(path) }
        .sort
    end

    def collect(directory)
      return {} unless File.directory?(directory)

      Dir.glob("**/*", base: directory).sort.each_with_object({}) do |name, found|
        path = File.join(directory, name)
        next unless File.file?(path)

        body = File.binread(path)
        found[name] = { digest: Digest::SHA256.hexdigest(body), bytes: body.bytesize, body: body.force_encoding(Encoding::UTF_8) }
      end
    end

    def managed_release_path?(path, output)
      parent = File.dirname(output)
      relative = path.delete_prefix("#{parent}/")
      release_name, child = relative.split("/", 2)
      if relative == ".#{File.basename(output)}.paycompiler-publish.lock"
        return File.lstat(path).file? && File.size(path).zero?
      end
      return false unless child

      release = managed_release_root(output, release_name)
      release && path.start_with?("#{release}/")
    end

    def managed_release_root(output, target)
      return unless File.basename(target) == target

      return unless target == ".#{File.basename(output)}.paycompiler-previous"

      release = File.join(File.dirname(output), target)
      return unless File.lstat(release).directory?

      marker = File.join(release, ".paycompiler-output")
      return unless File.lstat(marker).file?
      return unless File.binread(marker) == "paycompiler-output-v1\n"

      release
    rescue Errno::ENOENT
      nil
    end
  end

  class << self
    # Loads the compiler once per process. Inline mode runs roughly 25 ms per
    # sample against 100 ms for a fresh interpreter, which is the difference
    # between a fuzz suite that runs in `rake test` and one that does not.
    def cli
      @cli ||= begin
        $LOAD_PATH.unshift(File.join(ROOT, "lib")) unless $LOAD_PATH.include?(File.join(ROOT, "lib"))
        require "pay_compiler"
        require "pay_compiler/application/generate_integration"
        require "pay_compiler/cli"
        PayCompiler::CLI
      end
    end

    def base_specs
      BASE_SPECS.select { |path| File.file?(path) }
    end
  end
end
