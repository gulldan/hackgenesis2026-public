# frozen_string_literal: true

require "digest"
require "json"
require "optparse"
require "shellwords"
require_relative "diagnostics/russian"

module PayCompiler
  class CLI
    COMMANDS = %w[compile analyze explain why resolve diff].freeze
    INTERNAL_ERROR_DEBUG_ENV = "PAYCOMPILER_DEBUG"

    class << self
      def start(argv, out: $stdout, err: $stderr)
        new(out: out, err: err).start(argv)
      end
    end

    def initialize(out:, err:)
      @out = out
      @err = err
    end

    def start(argv)
      arguments = argv.dup
      extract_locale!(arguments)
      command = COMMANDS.include?(arguments.first) ? arguments.shift : "compile"
      return explain(arguments) if command == "explain"
      return why(arguments) if command == "why"

      options = parse_options(arguments, command)
      profile = Domain::TargetProfile.load(options.fetch(:profile))
      case command
      when "analyze" then analyze(options, profile)
      when "resolve" then resolve(options, profile)
      when "diff" then diff(options, profile)
      else compile(options, profile)
      end
    rescue HelpRequested
      0
    rescue OptionParser::ParseError, Domain::TargetProfile::Error => error
      err.puts("error: #{error.message}")
      err.puts("Run `paycompiler --help` for usage.")
      2
    rescue StandardError => error
      report_internal_error(error)
      1
    end

    private

    attr_reader :out, :err

    def extract_locale!(arguments)
      @locale = "en"
      while (index = arguments.index { |argument| argument == "--locale" || argument.start_with?("--locale=") })
        flag = arguments.delete_at(index)
        value = flag.include?("=") ? flag.split("=", 2).last : arguments.delete_at(index)
        raise OptionParser::InvalidArgument, "--locale expects en or ru" unless %w[en ru].include?(value)

        @locale = value
      end
    end

    def text_for(english, russian)
      @locale == "ru" ? russian : english
    end

    def display_diagnostic(diagnostic)
      @locale == "ru" ? Diagnostics::Russian.render(diagnostic) : diagnostic.to_s
    end

    # Unexpected exceptions are compiler defects, not malformed user input.
    # Keep their public form free of provider data, but retain a stable
    # fingerprint that lets operators correlate repeated failures. A developer
    # can opt in to Ruby's complete exception chain and backtrace locally.
    def report_internal_error(error)
      reference = internal_error_reference(error)
      err.puts("fatal [CLI-001]: internal compiler error #{error.class} (reference #{reference})")
      return unless ENV[INTERNAL_ERROR_DEBUG_ENV] == "1"

      err.puts(error.full_message(highlight: false, order: :top))
    end

    def internal_error_reference(error)
      frames = Array(error.backtrace_locations).first(8).map do |location|
        [location.path, location.lineno, location.label].join(":")
      end
      Digest::SHA256.hexdigest(([error.class.name] + frames).join("\0"))[0, 16]
    end

    def parse_options(arguments, command)
      options = {
        output: "output",
        language: "ruby",
        optimize: true,
        strict: false,
        force: false,
        emit: nil,
        lock: "decisions.lock.yml",
        lock_explicit: false,
        non_interactive: false,
        check: false,
        verbose: false,
        profile: File.expand_path("../../profiles/space_payments.v1.yml", __dir__)
      }
      parser = OptionParser.new do |flags|
        flags.banner = "Usage: paycompiler #{command} --spec FILE --provider NAME [options]"
        flags.on("--locale LOCALE", %w[en ru], "Diagnostic language: en or ru") { |value| @locale = value }
        flags.on("--spec FILE", "OpenAPI 3.0/3.1 or Swagger 2.0 YAML/JSON") { |value| options[:spec] = value }
        flags.on("--provider NAME", "Safe provider slug, e.g. novapay") { |value| options[:provider] = value }
        flags.on("--lang LANGUAGE", "Output language (ruby only)") { |value| options[:language] = value }
        flags.on("--output DIR", "Generated artifact directory") { |value| options[:output] = value }
        flags.on("--profile FILE", "Versioned target profile") { |value| options[:profile] = value }
        flags.on("--strict", "Reject unresolved or erroneous semantic decisions") { options[:strict] = true }
        flags.on("-O LEVEL", Integer, "MIR optimization level: 0 or 1 (default: 1)") do |value|
          raise OptionParser::InvalidArgument, "optimization level must be 0 or 1" unless [0, 1].include?(value)

          options[:optimize] = value == 1
        end
        flags.on("--emit FORMAT", %w[mir markdown], "Print an additional representation") { |value| options[:emit] = value }
        flags.on("--force", "resolve: ask recorded questions again (compile ignores it)") do
          options[:force] = true
        end
        flags.on("--lock FILE", "Decision lock file") do |value|
          options[:lock] = value
          options[:lock_explicit] = true
        end
        flags.on("--non-interactive", "Never read stdin; take conservative defaults") { options[:non_interactive] = true }
        flags.on("--check", "Fail when decisions are open or stale; write nothing") { options[:check] = true }
        flags.on("--verbose", "Print every diagnostic, including notes") { options[:verbose] = true }
        flags.on("--baseline FILE", "Previous specification (diff)") { |value| options[:baseline] = value }
        flags.on("--candidate FILE", "New specification (diff)") { |value| options[:candidate] = value }
        flags.on("-h", "--help", "Show this help") do
          out.puts(flags)
          raise HelpRequested
        end
      end

      parser.parse!(arguments)
      raise OptionParser::InvalidArgument, "unexpected arguments: #{arguments.join(' ')}" unless arguments.empty?
      if command == "diff"
        raise OptionParser::MissingArgument, "--baseline" unless options[:baseline]
        raise OptionParser::MissingArgument, "--candidate" unless options[:candidate]
      elsif !options[:spec]
        raise OptionParser::MissingArgument, "--spec"
      end
      raise OptionParser::MissingArgument, "--provider" unless options[:provider]
      raise OptionParser::InvalidArgument, "only --lang ruby is supported" unless options[:language] == "ruby"

      options
    end

    HelpRequested = Class.new(StandardError)

    REQUIRED_ARTIFACTS = %w[INTEGRATION.md fixtures.json].freeze

    def compile(options, profile)
      out.puts(text_for("Parsing #{options[:spec]}...", "Читаю спецификацию #{options[:spec]}..."))
      result = Application::GenerateIntegration.new.call(
        spec_path: options[:spec],
        provider_name: options[:provider],
        profile: profile,
        output_dir: options[:output],
        optimize: options[:optimize],
        strict: options[:strict],
        lock_path: compilation_lock_path(options),
        on_compiled: ->(compilation) { report_detection(compilation) }
      )
      unless result.success?
        report_failure(result.diagnostics)
        return 1
      end

      report_diagnostics_summary(result.diagnostics, options)
      if options[:emit] == "mir"
        out.puts
        out.puts(IR::Printer.new.print(result.compilation.mir))
      end
      report_output(result, options)
      return 0 if result.releasable?

      report_release_block(result)
      1
    end

    # The integration exists and is on disk; what it may not do yet is move
    # money. Name the decisions that stand in the way so the next step is
    # obvious, and fail the exit code so a pipeline does not promote it.
    def report_release_block(result)
      out.puts
      out.puts("Not cleared for production. Artifacts were written; resolve these first:")
      result.blocking_diagnostics.group_by(&:code).each do |code, entries|
        occurrences = entries.length > 1 ? " (#{entries.length} occurrences)" : ""
        out.puts("  [#{code}] #{entries.first.message}#{occurrences}")
      end
      out.puts("  `paycompiler explain <CODE>`, or record the decision with `paycompiler resolve`")
    end

    def report_detection(compilation)
      dialect = compilation.metadata[:source_dialect] == "swagger" ? "Swagger" : "OpenAPI"
      out.puts("  #{dialect} #{compilation.metadata[:source_version]}, target profile #{compilation.profile.id}")
      out.puts
      out.puts("Found #{compilation.operations.length} operations:")
      compilation.operations.each do |operation|
        out.puts(format("  %-8s %-6s %-34s %s", operation.direction, operation.method, operation.path, operation.role))
      end
      out.puts
      out.puts("Auth: #{describe_auth(compilation)}")
      out.puts("Money: #{format_money(compilation.mappings[:money])}")
      out.puts("Statuses: #{compilation.mappings[:statuses].length} mapped")
      signature = describe_signature(compilation)
      out.puts("Webhook signature: #{signature}") if signature
      out.puts
      out.puts("Generating service...")
      out.puts("Generating integration guide...")
      out.puts("Generating test fixtures...")
      out.puts("Generating tests, safety audit and conformance harness...")
    end

    def describe_auth(compilation)
      operation = compilation.operations.find { |candidate| candidate.auth.any? }
      scheme = operation&.auth&.first
      return "none declared" unless scheme

      name = scheme[:name] || scheme["name"]
      location = scheme[:parameter_name] || scheme["parameter_name"] || scheme[:in] || scheme["in"]
      location ? "#{name} (header #{location})" : name.to_s
    end

    def describe_signature(compilation)
      webhook = compilation.mappings[:webhook] || {}
      header = webhook[:signature_header] || webhook["signature_header"]
      return nil if header.to_s.empty?

      algorithm = webhook[:signature_algorithm] || webhook["signature_algorithm"]
      algorithm.to_s.empty? ? header.to_s : "#{header} (#{algorithm.to_s.upcase})"
    end

    # Notes and warnings live in diagnostics.json; the terminal shows the count
    # and how to read them, so a successful run stays readable.
    def report_diagnostics_summary(diagnostics, options)
      out.puts
      if diagnostics.empty?
        out.puts(text_for("Diagnostics: none", "Диагностика: замечаний нет"))
        return
      end

      counts = diagnostics.group_by(&:severity).transform_values(&:length)
      summary = %i[fatal error warning info]
        .filter_map { |severity| "#{counts[severity]} #{severity}" if counts[severity] }
        .join(", ")
      out.puts(text_for("Diagnostics: #{summary}", "Диагностика: #{summary}"))
      report_assumptions(diagnostics)
      if options[:verbose]
        diagnostics.each { |diagnostic| out.puts("  #{display_diagnostic(diagnostic)}") }
        return
      end

      # One line per code: a repeated finding is one fact about the
      # specification, not twelve things to read.
      diagnostics
        .reject { |diagnostic| diagnostic.severity == :info }
        .group_by(&:code)
        .each do |code, entries|
          first = entries.first
          occurrences = entries.length > 1 ? " (#{entries.length} occurrences)" : ""
          message = @locale == "ru" ? display_diagnostic(first) : "[#{code}] #{first.message}"
          out.puts("  #{first.severity.to_s.upcase} #{message}#{occurrences}")
        end
      out.puts(text_for("  full detail in diagnostics.json; `paycompiler explain <CODE>`; --verbose for notes", "  Подробности: diagnostics.json; paycompiler explain <КОД> --locale ru; --verbose для всех сообщений"))
    end

    # An assumption is a decision the compiler made instead of the operator.
    # It is an info diagnostic, but it is never left to the info tier: a
    # best-effort reading that is not said out loud is a guess.
    def report_assumptions(diagnostics)
      assumed = diagnostics.select { |diagnostic| diagnostic.code == "DECISION-ASSUMED-001" }
      return if assumed.empty?

      out.puts
      out.puts("Assumed #{assumed.length} decision(s) the specification does not state:")
      # English prints the bare message: the header above already names the
      # tier, and README.md quotes these lines verbatim.
      assumed.each do |diagnostic|
        out.puts("  #{@locale == 'ru' ? display_diagnostic(diagnostic) : diagnostic.message}")
      end
      out.puts("  each is listed in INTEGRATION.md and overridable with `paycompiler resolve`")
    end

    def report_failure(diagnostics)
      out.puts
      out.puts(text_for("Compilation failed.", "Компиляция не завершена."))
      diagnostics.each { |diagnostic| out.puts("  #{display_diagnostic(diagnostic)}") }
    end

    def report_output(result, options)
      out.puts
      out.puts("Output: #{options[:output]}")
      names = result.artifacts.keys
      required = [result.compilation.provider_name.downcase.gsub(/[^a-z0-9]+/, "_") + "_service.rb"] + REQUIRED_ARTIFACTS
      required.each { |name| out.puts("  #{name}") if names.include?(name) }
      extra = names - required
      out.puts("  + #{extra.length} supporting artifacts (#{extra.first(3).join(', ')}, ...)") unless extra.empty?
    end

    def analyze(options, profile)
      result = Application::CompileSpecification.new.call(
        spec_path: options[:spec],
        provider_name: options[:provider],
        profile: profile,
        optimize: options[:optimize],
        strict: options[:strict],
        lock_path: compilation_lock_path(options)
      )
      print_diagnostics(result.diagnostics)
      return 1 unless result.compilation

      compilation = result.compilation
      out.puts("\nOperations (#{compilation.operations.length}):")
      compilation.operations.each do |operation|
        out.puts("  #{operation.direction.to_s.ljust(8)} #{operation.method.ljust(6)} #{operation.path.ljust(32)} #{operation.role} (#{operation.id})")
      end
      out.puts("\nMoney: #{format_money(compilation.mappings[:money])}")
      out.puts("Statuses: #{compilation.mappings[:statuses].map { |from, to| "#{from}->#{to}" }.join(', ')}")
      out.puts("\n#{IR::Printer.new.print(compilation.mir)}") if options[:emit] == "mir"
      result.success? ? 0 : 1
    end

    def resolve(options, profile)
      result = Application::CompileSpecification.new.call(
        spec_path: options[:spec], provider_name: options[:provider], profile: profile, optimize: options[:optimize]
      )
      print_diagnostics(result.diagnostics)
      return 1 unless result.compilation

      compilation = result.compilation
      resolver = Decisions::Resolver.new(compilation)
      lock = Decisions::Lockfile.load(options[:lock])
      if resolver.questions.empty?
        out.puts("No open decisions for #{options[:provider]}.")
        return 0 if options[:check]

        # Still write the lock: `compile --lock` is fatal on a file that does
        # not exist, and "nothing to decide" is itself worth recording against
        # this specification digest.
        resolver.lockfile_with({}, lockfile: lock).write(options[:lock])
        report_next_step(options, resolver.apply(lock))
        return 0
      end

      report_axes(resolver.questions)
      session = Decisions::Prompter.new(
        input: $stdin, output: out, interactive: !options[:non_interactive], force: options[:force],
        excerpt: Decisions::SpecExcerpt.new(options[:spec])
      ).call(resolver.questions, lockfile: lock, spec_digest: compilation.spec_digest)

      updated = resolver.lockfile_with(session.answers, lockfile: lock)
      resolution = resolver.apply(updated)
      print_diagnostics(resolution.diagnostics)
      return resolution.complete? ? 0 : 1 if options[:check]

      updated.write(options[:lock])
      out.puts("Wrote #{updated.size} decision(s) to #{options[:lock]}")
      report_next_step(options, resolution)
      resolution.complete? ? 0 : 1
    end

    # A recorded decision is worth nothing until it is compiled in. The next
    # move after `resolve` is always the same command, so print it ready to
    # paste rather than describing it.
    def report_next_step(options, resolution)
      blocking = resolution.blocking
      out.puts
      if blocking.empty?
        out.puts("Nothing blocks release any more. Compile with:")
      else
        out.puts("#{blocking.length} decision(s) still block release: #{blocking.map(&:subject).sort.join(', ')}")
        out.puts("Answer them with `paycompiler resolve` (interactively), then compile with:")
      end
      out.puts("  ./bin/paycompiler compile #{compile_arguments(options).shelljoin}")
    end

    def compile_arguments(options)
      [
        "--spec", options[:spec].to_s,
        "--provider", options[:provider].to_s,
        "--lock", options[:lock].to_s,
        "--output", File.join(options[:output].to_s, options[:provider].to_s)
      ]
    end

    # The overrides file is organised by axis, so the run says which axes are
    # open before it asks anything.
    def report_axes(questions)
      grouped = questions.group_by(&:axis).transform_values(&:length).sort
      out.puts("Open decisions by axis: #{grouped.map { |axis, count| "#{axis} (#{count})" }.join(', ')}")
      out.puts
    end

    def diff(options, profile)
      compile = Application::CompileSpecification.new
      baseline = compile.call(spec_path: options[:baseline], provider_name: options[:provider], profile: profile)
      candidate = compile.call(spec_path: options[:candidate], provider_name: options[:provider], profile: profile)
      print_diagnostics(baseline.diagnostics + candidate.diagnostics)
      return 1 unless baseline.success? && candidate.success?

      changes = Drift::Comparator.call(baseline: baseline.compilation, candidate: candidate.compilation)
      renderer = Drift::ReportRenderer.new(changes, baseline: baseline.compilation, candidate: candidate.compilation)
      out.puts(renderer.render(options[:emit] == "markdown" ? :markdown : :text))
      renderer.breaking? ? 1 : 0
    end

    def explain(arguments)
      code = arguments.shift
      raise OptionParser::MissingArgument, "diagnostic code" unless code
      raise OptionParser::InvalidArgument, "unexpected arguments: #{arguments.join(' ')}" unless arguments.empty?

      entry = Diagnostics::Catalog.fetch(code)
      unless entry
        err.puts("Unknown diagnostic code #{code.inspect}")
        return 1
      end

      if @locale == "ru"
        out.puts("#{code}: #{Diagnostics::Russian.title(code)}")
        out.puts(Diagnostics::Russian.hint(code))
        out.puts("Техническое пояснение в оригинале: #{entry[:explanation]}")
        out.puts("Подробное исправление в оригинале: #{entry[:remediation]}")
        return 0
      end

      normalized = code.tr("_", "-").upcase
      out.puts("#{normalized}: #{entry[:title]}")
      out.puts(entry[:explanation])
      out.puts("Remediation: #{entry[:remediation]}")
      0
    end

    def why(arguments)
      target = arguments.shift
      raise OptionParser::MissingArgument, "FILE:LINE" unless target
      raise OptionParser::InvalidArgument, "unexpected arguments: #{arguments.join(' ')}" unless arguments.empty?

      answer = Application::ExplainGeneratedLine.new.call(target: target)
      print_excerpt(answer.generated_excerpt)
      out.puts

      unless answer.pointer
        out.puts("No provenance recorded for this line.")
        return 0
      end

      out.puts("  lowered from  #{answer.symbol}")
      out.puts("  pointer       #{answer.pointer}")
      out.puts("  specification #{answer.source_file}")
      out.puts("  spec sha256   #{answer.spec_digest}") if answer.spec_digest

      if answer.source_excerpt
        out.puts
        print_excerpt(answer.source_excerpt)
      end

      unless answer.diagnostics.empty?
        out.puts
        out.puts("Diagnostics covering this construct:")
        answer.diagnostics.each do |diagnostic|
          out.puts("  [#{diagnostic['code']}] #{diagnostic['message']}")
          entry = Diagnostics::Catalog.fetch(diagnostic["code"].to_s)
          out.puts("      #{entry[:explanation]}") if entry
        end
        out.puts
        out.puts("Run `paycompiler explain <CODE>` for the full rule.")
      end
      0
    rescue Application::ExplainGeneratedLine::Error => error
      err.puts("error: #{error.message}")
      2
    end

    def print_excerpt(excerpt)
      width = excerpt.map { |row| row["line"].to_s.length }.max
      excerpt.each do |row|
        if row["line"].nil?
          out.puts("  #{' ' * width}   #{row['text']}")
          next
        end

        marker = row["focus"] ? ">" : " "
        out.puts("#{marker} #{row['line'].to_s.rjust(width)} | #{row['text']}")
      end
    end

    def print_diagnostics(diagnostics)
      return out.puts(text_for("Diagnostics: none", "Диагностика: замечаний нет")) if diagnostics.empty?

      out.puts(text_for("Diagnostics (#{diagnostics.length}):", "Диагностика (#{diagnostics.length}):"))
      diagnostics.each { |diagnostic| out.puts("  #{display_diagnostic(diagnostic)}") }
    end

    def compilation_lock_path(options)
      path = options[:lock]
      return path if options[:lock_explicit]

      File.lstat(path)
      path
    rescue Errno::ENOENT
      nil
    end

    def format_money(money)
      "#{money[:currency]} platform=#{money[:platform_scale]}/#{money[:platform_representation]} " \
        "provider=#{money[:provider_scale]}/#{money[:provider_representation]} factor=#{money[:factor] || 'unresolved'}"
    end
  end
end
