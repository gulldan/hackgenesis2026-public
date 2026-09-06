#!/usr/bin/env ruby
# frozen_string_literal: true

# Long-running deterministic fuzz driver.
#
#   ruby script/fuzz.rb --iterations 2000
#   ruby script/fuzz.rb --iterations 500 --mode subprocess
#   ruby script/fuzz.rb --iterations 5000 --save        # record counterexamples
#   ruby script/fuzz.rb --iterations 200 --receipt fuzz-receipt.json
#
# `rake test` runs a small fixed slice of the same generator (test/fuzz).
# This script is the soak version: it walks seeds 0..N-1 over every base
# specification, checks the nine invariants and prints one reproduction line
# per distinct finding. Nothing here is random: seed N always produces the same
# bytes, so a finding printed on one machine reproduces on another.
#
# The invariants are documented on PayCompilerFuzz::Runner. Invariant 8 is the
# one that says what a compiler owes an operator: artifacts whenever there is a
# verified program to write, nothing at all when there is not, and exit 1
# whenever the published diagnostics still block the release.

require "optparse"
require "yaml"

require_relative "../test/fuzz/runner"
require_relative "support/evidence"

options = {
  iterations: 200,
  seed: 0,
  mode: :inline,
  timeout: Float(ENV.fetch("FUZZ_TIMEOUT", "20")),
  save: false,
  quiet: false,
  base: nil,
  mutations: nil,
  receipt: nil,
}

OptionParser.new do |flags|
  flags.banner = "Usage: ruby script/fuzz.rb [options]"
  flags.on("--iterations N", Integer, "Seeds per base specification (default 200)") { |value| options[:iterations] = value }
  flags.on("--seed N", Integer, "First seed (default 0)") { |value| options[:seed] = value }
  flags.on("--mode MODE", %w[inline subprocess], "inline (fast) or subprocess (real exit codes)") { |value| options[:mode] = value.to_sym }
  flags.on("--timeout SEC", Float, "Per-sample budget in seconds") { |value| options[:timeout] = value }
  flags.on("--base FILE", "Restrict to one base specification") { |value| options[:base] = value }
  flags.on("--mutations LIST", "Force a comma-separated mutation list") { |value| options[:mutations] = value.split(",") }
  flags.on("--save", "Write new counterexamples into test/fuzz/corpus") { options[:save] = true }
  flags.on("--receipt FILE", "Write source, settings, input hashes and findings as JSON") { |value| options[:receipt] = value }
  flags.on("--quiet", "Only print the summary") { options[:quiet] = true }
  flags.on("-h", "--help") do
    puts flags
    exit(0)
  end
end.parse!(ARGV)

# --base accepts a path or a bare file name; a bare name is looked up in the
# repository so the repro lines the fuzzer prints can be pasted back verbatim.
def resolve_base(name)
  return File.expand_path(name) if File.file?(name)

  found = PayCompilerFuzz.base_specs.find { |path| File.basename(path) == name } ||
    Dir.glob(File.join(PayCompilerFuzz::ROOT, "docs/**/#{name}")).first ||
    Dir.glob(File.join(PayCompilerFuzz::ROOT, "test/fuzz/corpus/#{name}")).first
  found || abort("no such specification: #{name}")
end

bases = options[:base] ? [resolve_base(options[:base])] : PayCompilerFuzz.base_specs
abort("no base specifications found") if bases.empty?

evidence_source = PayCompilerEvidence.source
runner = PayCompilerFuzz::Runner.new(mode: options[:mode], timeout: options[:timeout])
findings = Hash.new { |store, key| store[key] = [] }
slowest = []
total = 0
failed = 0

started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
bases.each do |base|
  options[:iterations].times do |offset|
    seed = options[:seed] + offset
    sample = PayCompilerFuzz::Mutator.sample(base, seed: seed, mutations: options[:mutations])
    outcome = runner.call(sample)
    total += 1
    slowest << [outcome.duration, sample]
    next if outcome.clean?

    failed += 1
    outcome.violations.each { |violation| findings["#{violation.number} #{violation.invariant}"] << [sample, violation, outcome] }
    unless options[:quiet]
      warn("seed #{seed} #{File.basename(base)} [#{sample.mutations.join(',')}]")
      outcome.violations.each { |violation| warn("    #{violation}") }
    end
  end
  print(".") unless options[:quiet]
end
elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

puts
puts("=" * 96)
puts(format("%d samples, %d with violations, %.1fs (%.0f ms/sample), mode=%s", total, failed, elapsed, elapsed / total * 1000, options[:mode]))
puts

if findings.empty?
  puts("No invariant violations.")
else
  puts("Violations by invariant")
  findings.sort_by { |key, hits| [-hits.length, key] }.each do |key, hits|
    puts(format("  %-34s %4d samples", key, hits.length))
    grouped = hits.group_by { |_, violation, _| violation.detail.gsub(/\d+/, "N")[0, 120] }
    grouped.sort_by { |_, list| -list.length }.first(4).each do |detail, list|
      sample = list.first[0]
      puts(format("      %-100s x%d", detail, list.length))
      forced = options[:mutations] ? " --mutations #{sample.mutations.join(',')}" : ""
      puts("        repro: ruby script/fuzz.rb --base #{sample.base} --seed #{sample.seed} --iterations 1#{forced}")
    end
  end
end

puts
puts("Slowest samples")
slowest.sort_by { |duration, _| -duration }.first(5).each do |duration, sample|
  puts(format("  %6.0f ms  %s seed=%d [%s]", duration * 1000, sample.base, sample.seed, sample.mutations.join(",")))
end

if options[:save] && !findings.empty?
  corpus = File.join(PayCompilerFuzz::ROOT, "test", "fuzz", "corpus")
  manifest_path = File.join(corpus, "cases.yml")
  manifest = File.file?(manifest_path) ? (YAML.safe_load_file(manifest_path) || {}) : {}
  cases = manifest["cases"] ||= []
  known = cases.flat_map { |entry| [entry["signature"], *Array(entry["aliases"])] }.compact.uniq
  added = 0

  findings.each_value do |hits|
    # The smallest input that shows the problem is the one worth keeping.
    sample, violation, outcome = hits.min_by { |candidate, _, _| candidate.content.bytesize }
    signature = "#{violation.number}-#{violation.invariant}"
    next if known.include?(signature)

    name = "#{signature}-#{sample.base.sub(/\.[^.]+\z/, '')}-#{sample.seed}"
    File.binwrite(File.join(corpus, "#{name}#{sample.extension}"), sample.content)
    cases << {
      "signature" => signature,
      "file" => "#{name}#{sample.extension}",
      "base" => sample.base,
      "seed" => sample.seed,
      "mutations" => sample.mutations.map(&:to_s),
      "invariant" => violation.number,
      "detail" => violation.detail[0, 200],
      "exit_code" => outcome.exit_code,
      "status" => "open",
    }
    added += 1
  end

  File.write(manifest_path, YAML.dump("cases" => cases))

  # corpus_test.rb insists every recorded case is described in the README, so a
  # save writes the stub itself. The prose is for a human to finish; the point
  # is that a saved counterexample can never be undocumented.
  readme_path = File.join(corpus, "README.md")
  if added.positive?
    stubs = cases.last(added).map do |entry|
      <<~MD

        ---

        ## `#{entry['file']}` — инвариант #{Array(entry['invariant']).join(', ')}

        **Что ломает.** #{entry['detail']} (код возврата #{entry['exit_code'].inspect}).

        **Вход.** `#{entry['base']}`, сид #{entry['seed']}, мутации: #{Array(entry['mutations']).join(', ')}.

        **Причина.** TODO: дописать после разбора.
      MD
    end
    File.write(readme_path, File.read(readme_path) + stubs.join)
  end

  puts
  puts("Recorded #{added} new corpus case(s) in #{manifest_path}")
  puts("Describe them in #{readme_path} — corpus_test.rb requires it.") if added.positive?
end

if options[:receipt]
  payload = {
    "schema_version" => 1,
    "generated_at" => PayCompilerEvidence.generated_at,
    "source" => evidence_source,
    "runtime" => PayCompilerEvidence.runtime,
    "settings" => {
      "iterations_per_base" => options[:iterations],
      "first_seed" => options[:seed],
      "mode" => options[:mode],
      "timeout_seconds" => options[:timeout],
      "forced_mutations" => options[:mutations],
      "save_counterexamples" => options[:save],
    },
    "inputs" => bases.map { |base| PayCompilerEvidence.input(base) },
    "summary" => {
      "samples" => total,
      "samples_with_violations" => failed,
      "wall_seconds" => elapsed.round(2),
    },
    "findings" => findings.map do |signature, hits|
      {
        "signature" => signature,
        "samples" => hits.length,
        "examples" => hits.first(4).map do |sample, violation, outcome|
          {
            "base" => sample.base,
            "seed" => sample.seed,
            "mutations" => sample.mutations.map(&:to_s),
            "detail" => violation.detail,
            "exit" => outcome.exit_code,
          }
        end,
      }
    end,
    "slowest" => slowest.sort_by { |duration, _sample| -duration }.first(5).map do |duration, sample|
      {
        "seconds" => duration.round(3),
        "base" => sample.base,
        "seed" => sample.seed,
        "mutations" => sample.mutations.map(&:to_s),
      }
    end,
  }
  PayCompilerEvidence.write(options[:receipt], payload)
  puts
  puts("Wrote #{options[:receipt]}")
end

exit(failed.zero? ? 0 : 1)
