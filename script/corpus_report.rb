#!/usr/bin/env ruby
# frozen_string_literal: true

# Blackbox sweep of the compiler over the whole specification corpus.
#
#   ruby script/corpus_report.rb                     # everything that is on disk
#   ruby script/corpus_report.rb --only real         # one group
#   ruby script/corpus_report.rb --conformance       # also boot each generated harness
#   ruby script/corpus_report.rb --json report.json  # machine readable
#   ruby script/corpus_report.rb --receipt receipt.json
#   ruby script/corpus_report.rb --split test --receipt receipt.json
#
# This is a tool, not a test. It never fails the build: it compiles every
# specification in a scratch directory as a real subprocess with a hard
# timeout, reads the machine-readable artifacts the compiler leaves behind and
# prints one row per specification plus a summary of why things fail.
#
# Everything it reports comes from outside the compiler: the process exit
# status, `<output>/diagnostics.json`, `Ripper` over the generated service and
# the exit status of the generated conformance runner. Nothing is required
# from lib/, so a change to the CLI's console output cannot make this lie.
#
# For the specifications labelled in `docs/specs/labels/*.yml` it also says
# whether the integration is *right*, which the exit code cannot: an answer that
# disagrees with the hand-written ground truth while being cleared for release
# is the one outcome nothing downstream will catch.

require "json"
require "optparse"
require "ripper"
require "tmpdir"
require "fileutils"
require "digest"
require "yaml"

require_relative "support/evidence"

ROOT = File.expand_path("..", __dir__)

options = {
  only: nil,
  filter: nil,
  timeout: 120.0,
  conformance: false,
  conformance_timeout: 90.0,
  json: nil,
  keep: nil,
  strict: false,
  verbose: false,
  split: "train",
  receipt: nil,
  list: false,
}

OptionParser.new do |flags|
  flags.banner = "Usage: ruby script/corpus_report.rb [options]"
  flags.on("--only GROUP", "synthetic|broken|real|fuzz (repeatable, comma separated)") { |value| options[:only] = value.split(",") }
  flags.on("--filter SUBSTRING", "Only specifications whose name contains SUBSTRING") { |value| options[:filter] = value }
  flags.on("--timeout SEC", Float, "Per-specification compile budget (default 120)") { |value| options[:timeout] = value }
  flags.on("--conformance", "Also run each generated conformance harness") { options[:conformance] = true }
  flags.on("--conformance-timeout SEC", Float, "Budget per harness (default 90)") { |value| options[:conformance_timeout] = value }
  flags.on("--strict", "Pass --strict to the compiler") { options[:strict] = true }
  flags.on("--json FILE", "Also write the rows as JSON") { |value| options[:json] = value }
  flags.on("--receipt FILE", "Write rows with source, runtime, input hashes and summary") { |value| options[:receipt] = value }
  flags.on("--split NAME", %w[train validation test review_test all], "train (default), validation, test, review_test, or all") do |value|
    options[:split] = value
  end
  flags.on("--list", "Print selected specifications and hashes without compiling") { options[:list] = true }
  flags.on("--keep DIR", "Keep generated artifacts under DIR instead of a temp dir") { |value| options[:keep] = value }
  flags.on("--verbose", "Print the compiler's stderr for failures") { options[:verbose] = true }
  flags.on("-h", "--help") do
    puts flags
    exit(0)
  end
end.parse!(ARGV)

# --------------------------------------------------------------------- corpus

GROUPS = {
  "synthetic" => ["docs/provider_api.yaml", "docs/specs/*.yaml"],
  "broken" => ["docs/specs/broken/*.yaml", "docs/specs/broken/*.yml", "docs/specs/broken/*.json"],
  "real" => ["docs/specs/real/*.yaml", "docs/specs/real/*.yml", "docs/specs/real/*.json"],
  "fuzz" => ["test/fuzz/corpus/*.yaml", "test/fuzz/corpus/*.json"],
}.freeze

SPLITS_PATH = File.join(ROOT, "docs/specs/SPLITS.tsv")
SPLIT_NAMES = %w[train validation test review_test].freeze
# name => [split, sha256] for every real specification the corpus knows.
SPLITS = File.readlines(SPLITS_PATH, chomp: true).reject { |line| line.empty? || line.start_with?("#") }.to_h do |line|
  split, name, digest = line.split("\t")
  abort("#{SPLITS_PATH}: bad row #{line.inspect}") unless SPLIT_NAMES.include?(split) && name && digest
  [name, [split, digest]]
end.freeze

def split_of(group, path)
  return "train" unless group == "real"

  SPLITS.fetch(File.basename(path)) { abort("#{File.basename(path)} is not assigned in docs/specs/SPLITS.tsv") }.first
end

# A measurement is only comparable with another one on the same bytes, so
# every selected real specification must match the digest its split pins.
# The measurement splits must also be complete: a number for half of the
# test split is not a number for the test split.
def verify_split!(specs, split, require_all:)
  wanted = SPLITS.select { |_, (assigned, _)| split == "all" || assigned == split }.keys
  missing = wanted - specs.map { |_, path| File.basename(path) }
  if require_all
    abort("#{split} specifications are missing: #{missing.join(', ')}") unless missing.empty?
  elsif !missing.empty?
    warn("note: #{missing.length} of #{wanted.length} #{split} specifications are not on disk, " \
         "so this sweep is not a #{split} measurement; fetch them or pass --receipt to require the whole split")
  end
  changed = specs.filter_map do |group, path|
    next unless group == "real"

    name = File.basename(path)
    name unless SPLITS.fetch(name).last == Digest::SHA256.file(path).hexdigest
  end
  abort("specifications differ from docs/specs/SPLITS.tsv: #{changed.join(', ')}") unless changed.empty?
end

def collect_specs(options)
  wanted = options[:only] || GROUPS.keys
  specs = wanted.flat_map do |group|
    patterns = GROUPS.fetch(group) { abort("unknown group #{group.inspect}; pick from #{GROUPS.keys.join(', ')}") }
    patterns.flat_map { |pattern| Dir.glob(File.join(ROOT, pattern)) }.sort.map { |path| [group, path] }
  end.uniq { |_, path| path }.select do |_, path|
    options[:filter].nil? || File.basename(path).include?(options[:filter])
  end

  selected = specs.select { |group, path| options[:split] == "all" || split_of(group, path) == options[:split] }
  requested_real = (options[:only] || GROUPS.keys).include?("real")
  # --receipt is what turns a sweep into a published number, and only a
  # published number has to cover its whole split. train is the default split,
  # and a clone that has not fetched the corpus can only hold part of it.
  measured = requested_real && options[:filter].nil? && (options[:split] != "train" || !options[:receipt].nil?)
  verify_split!(selected, options[:split], require_all: measured)
  selected
end

# The version key is not always near the top: Stripe puts `openapi:` on line
# 63870 and Increase starts its JSON with `components`. Scanning the whole file
# costs a few milliseconds and is the difference between a real answer and
# "unknown", so the head is only a fast path.
def sniff_version(path)
  text = File.binread(path).to_s.force_encoding(Encoding::UTF_8).scrub
  %w[openapi swagger].each do |key|
    match = text.match(/^\s{0,4}["']?#{key}["']?\s*:\s*["']?([0-9][^"'\s,}]*)/) ||
      text.match(/"#{key}"\s*:\s*"([0-9][^"]*)"/)
    return "#{key} #{match[1]}" if match
  end
  text.lstrip.start_with?("{", "[") ? "json, no version key" : "unknown"
end

def slug(path)
  File.basename(path).sub(/\.[^.]+\z/, "").downcase.gsub(/[^a-z0-9]+/, "_").sub(/\A_+/, "").sub(/_+\z/, "")
end

def monotonic
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

# Runs a command with a hard wall-clock budget. Returns [status_or_nil, stdout,
# stderr, seconds]; a nil status means the budget was exhausted and the whole
# process group was killed, which is how a hang shows up as data instead of a
# stuck report.
def run(command, timeout:, chdir: ROOT)
  out_read, out_write = IO.pipe
  err_read, err_write = IO.pipe
  started = monotonic
  pid = Process.spawn(*command, out: out_write, err: err_write, chdir: chdir, pgroup: true)
  out_write.close
  err_write.close
  reader = Thread.new { [out_read.read, err_read.read] }

  status = nil
  deadline = started + timeout
  loop do
    _, waited = Process.waitpid2(pid, Process::WNOHANG)
    if waited
      status = waited
      break
    end
    break if monotonic > deadline

    sleep(0.02)
  end

  unless status
    begin
      Process.kill("KILL", -Process.getpgid(pid))
      Process.waitpid2(pid)
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    end
  end

  stdout, stderr = reader.value
  [out_read, err_read].each(&:close)
  [status, stdout.to_s, stderr.to_s, monotonic - started]
end

def read_diagnostics(output_dir)
  path = File.join(output_dir, "diagnostics.json")
  return [] unless File.file?(path)

  JSON.parse(File.read(path))
rescue JSON::ParserError
  []
end

# When the compiler refuses to emit anything the diagnostics never reach disk,
# so the console output is the only record. Parsing it back is best effort and
# clearly marked as such in the row.
def diagnostics_from_console(stdout, stderr)
  text = "#{stdout}\n#{stderr}"
  found = text.scan(/^\s*(FATAL|ERROR|WARNING|INFO|NOTE)\s+\[([A-Z][A-Z0-9]*(?:-[A-Z0-9]+)+)\]/i)
    .map { |severity, code| { "code" => code, "severity" => severity.downcase } }
  return found unless found.empty?

  # `fatal [CLI-001]: ...` and bare `[CODE]` mentions are the last resort.
  text.scan(/\[([A-Z][A-Z0-9]*(?:-[A-Z0-9]+)+)\]/).flatten.uniq.map do |code|
    { "code" => code, "severity" => "error" }
  end
end

def severity_counts(diagnostics)
  counts = Hash.new(0)
  diagnostics.each { |diagnostic| counts[diagnostic["severity"].to_s] += 1 }
  counts
end

def format_counts(counts)
  return "-" if counts.empty?

  %w[fatal error warning info note].filter_map do |severity|
    next if counts[severity].to_i.zero?

    "#{severity[0].upcase}#{counts[severity]}"
  end.join("/")
end

def human_size(bytes)
  return "#{bytes}B" if bytes < 1024
  return "#{(bytes / 1024.0).round}K" if bytes < 1024 * 1024

  "#{(bytes / 1024.0 / 1024.0).round(1)}M"
end

def outcome_sets(rows)
  cleared = rows.select { |row| row["exit"] == 0 }
  blocked = rows.select { |row| row["exit"] == 1 && row["artifacts"].to_i.positive? }
  refused = rows.select { |row| row["exit"] == 1 && row["artifacts"].to_i.zero? }
  usage = rows.select { |row| row["exit"] == 2 }
  {
    "cleared" => cleared,
    "blocked" => blocked,
    "refused" => refused,
    "usage" => usage,
    "abnormal" => rows - cleared - blocked - refused - usage,
  }
end

def receipt(rows, options)
  outcomes = outcome_sets(rows)
  labelled = rows.reject { |row| row["truth"] == "-" }
  {
    "schema_version" => 1,
    "generated_at" => PayCompilerEvidence.generated_at,
    "source" => PayCompilerEvidence.source,
    "runtime" => PayCompilerEvidence.runtime,
    "selection" => {
      "groups" => options[:only] || GROUPS.keys,
      "filter" => options[:filter],
      "split" => options[:split],
      "strict" => options[:strict],
      "conformance" => options[:conformance],
      "compile_timeout_seconds" => options[:timeout],
      "conformance_timeout_seconds" => options[:conformance_timeout],
    },
    "summary" => {
      "specifications" => rows.length,
      "integration_written" => outcomes["cleared"].length + outcomes["blocked"].length,
      "with_create_operation" => rows.count { |row| row["creates"] },
      "cleared_for_release" => outcomes["cleared"].length,
      "blocked_on_decision" => outcomes["blocked"].length,
      "nothing_written" => outcomes["refused"].length,
      "usage_error" => outcomes["usage"].length,
      "abnormal" => outcomes["abnormal"].length,
      "crashed" => rows.count { |row| row["crashed"] },
      "generated_ruby_parsed" => rows.count { |row| row["syntax"] == "ok" },
      "generated_ruby_total" => rows.count { |row| row["syntax"] != "-" },
      "conformance_passed" => rows.count { |row| row["conformance"] == "pass" },
      "conformance_total" => rows.count { |row| row["conformance"] != "-" },
      "with_recorded_decisions" => rows.count { |row| row["lock"] },
      "labelled" => labelled.length,
      "labelled_wrong_and_cleared" => labelled.count { |row| row["truth"] == "WRONG" },
      "wall_seconds" => rows.sum { |row| row["seconds"] }.round(2),
    },
    "inputs" => rows.map do |row|
      { "group" => row["group"], "spec" => row["spec"], "bytes" => row["bytes"], "sha256" => row["sha256"] }
    end,
    "rows" => rows,
  }
end

# ---------------------------------------------------------------- ground truth

# Hand-written expectations for a few specifications: what the integration
# *should* say, read out of the specification text and the provider's own
# documentation. Nothing here comes from this compiler, otherwise the yardstick
# would be a copy of the thing it measures.
#
# A label value of "?" marks a place the specification does not determine. There
# the compiler is expected to ask an operator; a confident answer is a defect.
# A null value means the specification is silent and entitled to be, so the
# field is not compared at all.
UNKNOWN = "?"
LABELS = Dir.glob(File.join(ROOT, "docs/specs/labels/*.yml")).to_h do |file|
  label = YAML.safe_load_file(file)
  [File.expand_path(label.fetch("spec"), ROOT), label]
end

def mir_proc(mir, name)
  mir[/^proc #{name}\b.*?^\}/m].to_s
end

def http_step(body)
  line = body[/^\s*%response = http_request .*$/].to_s
  { "method" => line[/method: "([^"]*)"/, 1], "path" => line[/path: "([^"]*)"/, 1] }
end

def service_const(source, name)
  source[/^\s*#{name} = "([^"]*)"/, 1]
end

# The service publishes its whole signature contract as constants, in both
# directions. The MIR models only the inbound half, so asking the MIR about
# outbound signing returns a confident "none" that is merely out of scope.
#
# ponytail: when a provider signs in both directions the values reported are the
# outbound ones; split the label section per direction if that ever shows up.
def read_signature(source)
  inbound = service_const(source, "CALLBACK_SIGNATURE_HEADER")
  outbound = service_const(source, "REQUEST_SIGNATURE_HEADER")
  digest = service_const(source, "REQUEST_SIGNATURE_DIGEST")
  encoding = service_const(source, "REQUEST_SIGNATURE_ENCODING")
  {
    "direction" => [inbound && "inbound", outbound && "outbound"].compact.join("+").then { |d| d.empty? ? "none" : d },
    "header" => outbound || inbound,
    "algorithm" => outbound ? "hmac-#{digest.to_s.downcase}" : service_const(source, "CALLBACK_SIGNATURE_ALGORITHM"),
    # `digest.unpack1("H*")` is lowercase hex; the outbound constant just spells it shorter.
    "encoding" => outbound ? { "hex" => "hex_lower" }.fetch(encoding, encoding) : service_const(source, "CALLBACK_SIGNATURE_ENCODING"),
    "material" => outbound ? "raw_body" : service_const(source, "CALLBACK_SIGNATURE_MATERIAL"),
  }
end

def status_table(body)
  body[/map_status[^\n]*table: \{([^}]*)\}/, 1].to_s.scan(/([\w.]+): "([^"]*)"/).to_h
end

# Everything the label can be checked against, read back out of the artifacts:
# the MIR for the shape of the program, diagnostics.json for the role bindings
# and the money inference, and the generated service for what the signature
# check actually executes.
def read_oracle(output_dir, diagnostics)
  mir_path = File.join(output_dir, "program.mir")
  return nil unless File.file?(mir_path)

  mir = File.read(mir_path)
  create = mir_proc(mir, "create_request")
  callback = mir_proc(mir, "process_callback")
  service = Dir.glob(File.join(output_dir, "*_service.rb")).first
  source = service ? File.read(service) : ""

  roles = diagnostics.each_with_object({}) do |diagnostic, store|
    match = diagnostic["message"].to_s.match(/role=(\w+) to (\S+) \((\w+) ([^)]+)\)/)
    store[match[1]] = match[2] if match
  end
  money = diagnostics.find { |diagnostic| diagnostic["code"] == "MONEY-UNIT-001" }
  unit = money && money["message"].to_s.match(/ as (\S+) (\S+) (\S+); scale factor/)
  factor = money&.dig("details", "factor")

  schemes = create[/authorization: \{.*?schemes: \[(.*?)\], alternatives:/m, 1].to_s
  signature = read_signature(source)
  # A statement about the generated service is checked against the generated
  # service. Preconditions are where a missing field is actually rejected, so a
  # name that only appears in a comment or a payload map does not count.
  # A conditional requirement reaches the service as a compiled table as well
  # as through check_conditions; reading only the method call it absent.
  guards = source[/^  def check_conditions\b.*?(?=^  def )/m].to_s +
    source.scan(/"preconditions"=>\[[^\]]*\]/).join +
    source[/^  CONDITIONAL_REQUIREMENTS = .*$/].to_s

  {
    "create" => http_step(create).merge("operation" => roles["create"]),
    "status" => http_step(mir_proc(mir, "fetch_status")).merge("operation" => roles["status"]),
    "callback" => { "present" => !callback.include?("unsupported"), "header" => service_const(source, "CALLBACK_SIGNATURE_HEADER") },
    "money" => { "unit" => unit && unit[2], "representation" => unit && unit[3],
                 "scale" => factor.nil? ? "dynamic" : factor.to_i },
    "status_map" => status_table(create),
    "auth" => {
      "header" => create.scan(/([\w-]+): \$credential\.\w+/).flatten.uniq.sort.join("+"),
      "credentials" => schemes.scan(/name: "(\w+)"/).flatten.uniq.sort,
    },
    "signature" => signature,
    "guards" => guards,
  }
end

def normalize(value)
  value.is_a?(Array) ? value.map(&:to_s).sort.join(",") : value&.to_s
end

# Splits every labelled field into two piles. `wrong` is an answer that differs
# from the truth, including a confident answer where the label says the
# specification does not determine one. `open` is the compiler declining to
# answer something the specification does determine: annoying, never dangerous.
def compare_label(label, actual)
  wrong = []
  open = []
  label.each do |section, expected_section|
    next if section == "spec"

    expected_section.each do |key, expected|
      next if expected.nil?

      want = normalize(expected)
      got =
        if section == "conditional_required"
          actual["guards"].include?(key) ? "enforced" : "absent"
        else
          normalize(actual.dig(section, key))
        end
      next if got == want

      unresolved = got.nil? || got == "unresolved" || got.empty?
      if want == UNKNOWN
        wrong << ["#{section}.#{key}", "must ask an operator", got] unless unresolved
      elsif unresolved
        open << ["#{section}.#{key}", want, got.to_s.empty? ? "not emitted" : got]
      else
        wrong << ["#{section}.#{key}", want, got]
      end
    end
  end
  [wrong, open]
end

# --------------------------------------------------------------------- sweep

specs = collect_specs(options)
abort("no specifications matched") if specs.empty?

if options[:list]
  specs.each do |group, path|
    puts("#{group}\t#{File.basename(path)}\t#{Digest::SHA256.file(path).hexdigest}")
  end
  exit(0)
end

workdir = options[:keep] ? File.expand_path(options[:keep]) : Dir.mktmpdir("paycompiler-corpus-")
FileUtils.mkdir_p(workdir)
rows = []

specs.each do |group, path|
  name = File.basename(path)
  output_dir = File.join(workdir, "#{group}-#{slug(path)}")
  # Recorded operator decisions travel with the specification they were given
  # for. The lock pins the spec digest and the provider slug, so a drifted input
  # is refused rather than applied, and the slug comes from the lock.
  lock = File.join(ROOT, "docs/specs/locks", "#{name}.lock.yml")
  provider = File.file?(lock) ? YAML.safe_load_file(lock).fetch("provider") : slug(path)[0, 40]
  command = [RbConfig.ruby, File.join(ROOT, "bin", "paycompiler"), "compile",
    "--spec", path, "--provider", provider, "--output", output_dir]
  command << "--strict" if options[:strict]
  command.push("--lock", lock) if File.file?(lock)

  status, stdout, stderr, seconds = run(command, timeout: options[:timeout])
  exit_code = status&.exitstatus
  diagnostics = read_diagnostics(output_dir)
  from_console = diagnostics.empty?
  diagnostics = diagnostics_from_console(stdout, stderr) if from_console

  service = Dir.glob(File.join(output_dir, "*_service.rb")).first
  generated = Dir.glob(File.join(output_dir, "**", "*.rb")).sort
  syntax =
    if service.nil?
      "-"
    else
      generated.all? { |file| Ripper.sexp(File.read(file)) } ? "ok" : "FAIL"
    end

  # "An integration was written" and "the integration can create a payment" are
  # different facts, and only the second one is what a platform wants. A
  # specification whose create role stayed unresolved still gets its artifacts -
  # they are what explain the blockage - but the emitted service answers
  # create_request with provider.create_not_supported, so it must not be counted
  # as if it could move money.
  creates = service && !File.read(service).include?("CREATE_PATH = nil")

  conformance = "-"
  if options[:conformance] && File.file?(File.join(output_dir, "conformance", "run.rb"))
    harness_status, harness_out, harness_err, = run(
      [RbConfig.ruby, File.join(output_dir, "conformance", "run.rb")],
      timeout: options[:conformance_timeout],
      chdir: output_dir,
    )
    conformance =
      if harness_status.nil?
        "hang"
      elsif harness_status.exitstatus == 0
        "pass"
      else
        summary = "#{harness_out}#{harness_err}"[/(\d+) checks?, (\d+) failures?/, 0]
        summary ? summary.sub(" checks", "c").sub(" check", "c").sub(" failures", "f").sub(" failure", "f").delete(" ") : "fail"
      end
  end

  crashed = stderr.match?(%r{^\s*(from )?[^\s]+\.rb:\d+:in }) || stderr.include?("fatal [CLI-001]")

  artifacts = Dir.glob(File.join(output_dir, "**", "*")).count { |file| File.file?(file) }
  label = LABELS[File.expand_path(path)]
  oracle = label && artifacts.positive? ? read_oracle(output_dir, diagnostics) : nil
  wrong, open_fields = oracle ? compare_label(label, oracle) : [[], []]
  truth =
    if label.nil? then "-"
    elsif artifacts.zero? || oracle.nil? then "refusal"
    elsif wrong.any? then exit_code == 0 ? "WRONG" : "wrong!"
    elsif exit_code == 0 then "ok"
    else "operator"
    end

  rows << {
    "group" => group,
    "spec" => name,
    "version" => sniff_version(path),
    "bytes" => File.size(path),
    "sha256" => Digest::SHA256.file(path).hexdigest,
    "lock" => File.file?(lock),
    "seconds" => seconds.round(2),
    "exit" => exit_code,
    "timeout" => status.nil?,
    "signal" => status && !status.exited? ? status.termsig : nil,
    "diagnostics" => severity_counts(diagnostics),
    "diagnostics_source" => from_console ? "console" : "diagnostics.json",
    "codes" => diagnostics.map { |diagnostic| diagnostic["code"] }.tally,
    "blocking_codes" => diagnostics.select { |diagnostic| %w[fatal error].include?(diagnostic["severity"].to_s) }
      .map { |diagnostic| diagnostic["code"] }.uniq,
    "artifacts" => artifacts,
    "truth" => truth,
    "wrong" => wrong,
    "open_fields" => open_fields,
    "syntax" => syntax,
    "creates" => creates ? true : false,
    "conformance" => conformance,
    "crashed" => crashed,
    "stderr" => stderr[0, 500],
  }

  warn("#{name}: #{stderr[0, 400]}") if options[:verbose] && !stderr.empty?
end

FileUtils.remove_entry(workdir) unless options[:keep]

# -------------------------------------------------------------------- report

HEADER = ["spec", "version", "size", "time", "exit", "diagnostics", "art", "ruby -c", "conf", "truth"].freeze
widths = [38, 15, 7, 7, 5, 16, 4, 8, 9, 8]

def cell(text, width)
  text = text.to_s
  text.length > width ? "#{text[0, width - 1]}…" : text.ljust(width)
end

puts
puts("PayCompiler corpus sweep — #{rows.length} specifications")
puts
puts(HEADER.each_with_index.map { |title, index| cell(title, widths[index]) }.join(" "))
puts(widths.map { |width| "-" * width }.join(" "))

rows.group_by { |row| row["group"] }.each do |group, group_rows|
  puts("[#{group}]")
  group_rows.each do |row|
    exit_cell =
      if row["timeout"]
        "HANG"
      elsif row["signal"]
        "sig#{row['signal']}"
      else
        row["exit"].to_s
      end
    exit_cell = "#{exit_cell}!" if row["crashed"]
    puts([
      cell(row["spec"], widths[0]),
      cell(row["version"], widths[1]),
      cell(human_size(row["bytes"]), widths[2]),
      cell("#{row['seconds']}s", widths[3]),
      cell(exit_cell, widths[4]),
      cell(format_counts(row["diagnostics"]), widths[5]),
      cell(row["artifacts"], widths[6]),
      cell(row["syntax"], widths[7]),
      cell(row["conformance"], widths[8]),
      cell(row["truth"], widths[9]),
    ].join(" "))
  end
end

# An exit code alone stopped describing the outcome once compiling and
# clearing for release became separate verdicts: exit 1 with a service on
# disk is an integration waiting on a decision, not a rejection.
outcomes = outcome_sets(rows)
cleared = outcomes["cleared"]
blocked = outcomes["blocked"]
refused = outcomes["refused"]
usage = outcomes["usage"]
odd = outcomes["abnormal"]

puts
puts("Summary")
puts("  specifications      #{rows.length}")
puts("  integration written #{cleared.length + blocked.length}")
puts("    cleared           #{cleared.length}")
puts("    blocked on a decision #{blocked.length}")
puts("  nothing written     #{refused.length}")
puts("  usage    (exit 2)   #{usage.length}")
puts("  other/hang/signal   #{odd.length}#{odd.empty? ? '' : " -> #{odd.map { |row| row['spec'] }.join(', ')}"}")
puts("  crashed (traceback or CLI-001)  #{rows.count { |row| row['crashed'] }}")
puts("  generated Ruby parses           #{rows.count { |row| row['syntax'] == 'ok' }}/#{rows.count { |row| row['syntax'] != '-' }}")
if options[:conformance]
  puts("  conformance pass                #{rows.count { |row| row['conformance'] == 'pass' }}/#{rows.count { |row| row['conformance'] != '-' }}")
end
puts(format("  total wall time                 %.1fs (slowest %s at %.1fs)",
  rows.sum { |row| row["seconds"] },
  rows.max_by { |row| row["seconds"] }["spec"],
  rows.map { |row| row["seconds"] }.max))

# The three-way summary above says whether an integration was written, never
# whether it is right. `docs/specs/labels/*.yml` says what right looks like, so
# for those specifications the outcome splits four ways. Only one of the four is
# dangerous: cleared for release while disagreeing with the ground truth. Asking
# an operator is a fine answer; answering wrongly in silence is not.
labelled = rows.reject { |row| row["truth"] == "-" }
unless labelled.empty?
  silent = labelled.select { |row| row["truth"] == "WRONG" }
  loud = labelled.select { |row| row["truth"] == "wrong!" }
  puts
  puts("Against the ground truth (#{labelled.length} labelled specifications)")
  puts("  matches, cleared for release   #{labelled.count { |row| row['truth'] == 'ok' }}")
  puts("  needs an operator, blocked     #{labelled.count { |row| row['truth'] == 'operator' }}")
  puts("  WRONG AND SILENT (cleared)     #{silent.length}#{silent.empty? ? '' : "  <<<<<<  #{silent.map { |row| row['spec'] }.join(', ')}"}")
  puts("  wrong, but blocked             #{loud.length}#{loud.empty? ? '' : "  (#{loud.map { |row| row['spec'] }.join(', ')})"}")
  puts("  nothing written                #{labelled.count { |row| row['truth'] == 'refusal' }}")

  unless silent.empty?
    puts
    puts("  " + ("!" * 68))
    puts("  #{silent.length} specification(s) were cleared for production with a wrong answer.")
    puts("  This is the only outcome that cannot be caught downstream.")
    puts("  " + ("!" * 68))
  end

  disagreements = labelled.reject { |row| row["wrong"].empty? }
  unless disagreements.empty?
    puts
    puts("Wrong answers")
    disagreements.each do |row|
      puts("  #{row['spec']}#{row['truth'] == 'WRONG' ? ' (cleared)' : ' (blocked)'}")
      row["wrong"].each { |field, want, got| puts(format("    %-28s truth %-26s we said %s", field, want, got)) }
    end
  end

  gaps = labelled.reject { |row| row["open_fields"].empty? }
  unless gaps.empty?
    puts
    puts("Declined to answer something the specification does determine (safe, not correct)")
    gaps.each do |row|
      puts("  #{row['spec']}")
      row["open_fields"].each { |field, want, got| puts(format("    %-28s truth %-26s we said %s", field, want, got)) }
    end
  end
end

failures = rows.select { |row| row["exit"] == 1 && row["artifacts"].to_i.zero? }
unless failures.empty?
  puts
  puts("Top reasons no integration is written")
  reasons = Hash.new { |store, key| store[key] = [] }
  failures.each do |row|
    codes = row["blocking_codes"]
    codes = ["(no diagnostic recorded)"] if codes.empty?
    codes.each { |code| reasons[code] << row["spec"] }
  end
  reasons.sort_by { |code, specs_hit| [-specs_hit.length, code] }.each do |code, specs_hit|
    puts(format("  %-26s %2d  %s", code, specs_hit.length, specs_hit.first(4).join(", ")))
  end
end

swagger = rows.select { |row| row["version"].start_with?("swagger") }
unless swagger.empty?
  puts
  puts("Swagger 2.0 inputs")
  swagger.each do |row|
    outcome = row["artifacts"].to_i.positive? ? "integration written" : "nothing written"
    puts(format(
      "  %-38s %-19s exit %-4s %s",
      row["spec"], outcome, row["exit"], row["blocking_codes"].join(", ")
    ))
  end
end

if options[:json]
  PayCompilerEvidence.write(options[:json], rows)
  puts
  puts("Wrote #{options[:json]}")
end

if options[:receipt]
  PayCompilerEvidence.write(options[:receipt], receipt(rows, options))
  puts
  puts("Wrote #{options[:receipt]}")
end
