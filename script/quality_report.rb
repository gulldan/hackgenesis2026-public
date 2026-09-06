#!/usr/bin/env ruby
# frozen_string_literal: true

# Runs the repository quality gates and optionally records their complete output
# with the source revision and runtime that produced it.
#
#   bundle exec ruby script/quality_report.rb
#   bundle exec ruby script/quality_report.rb --checks test,lint,conformance \
#     --receipt quality-receipt.json

require "open3"
require "optparse"

require_relative "support/evidence"

CHECKS = {
  "test" => %w[bundle exec rake test],
  "lint" => %w[bundle exec rake lint],
  "conformance" => %w[bundle exec rake conformance],
}.freeze

options = { checks: %w[test lint], receipt: nil }
OptionParser.new do |flags|
  flags.banner = "Usage: bundle exec ruby script/quality_report.rb [options]"
  flags.on("--checks LIST", "Comma-separated: #{CHECKS.keys.join(', ')}") { |value| options[:checks] = value.split(",") }
  flags.on("--receipt FILE", "Write a machine-readable receipt") { |value| options[:receipt] = value }
  flags.on("-h", "--help") do
    puts flags
    exit(0)
  end
end.parse!(ARGV)

unknown = options[:checks] - CHECKS.keys
abort("unknown checks: #{unknown.join(', ')}") unless unknown.empty?
abort("no checks selected") if options[:checks].empty?

source = PayCompilerEvidence.source
runtime = PayCompilerEvidence.runtime
results = options[:checks].map do |name|
  command = CHECKS.fetch(name)
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  stdout, stderr, status = Open3.capture3(*command, chdir: PayCompilerEvidence::ROOT)
  seconds = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

  puts("[#{name}] #{status.success? ? 'PASS' : 'FAIL'} (#{format('%.2f', seconds)}s)")
  puts(stdout) unless stdout.empty?
  warn(stderr) unless stderr.empty?

  summary = case name
  when "test"
    match = stdout.match(/(\d+) runs, (\d+) assertions, (\d+) failures, (\d+) errors, (\d+) skips/)
    match && %w[runs assertions failures errors skips].zip(match.captures.map(&:to_i)).to_h
  when "lint"
    output = "#{stdout}\n#{stderr}"
    files = output[/([0-9]+) files inspected/, 1]
    offenses = output[/([0-9]+) offenses? detected/, 1]
    offenses = "0" if output.include?("no offenses detected")
    files && offenses && { "files" => files.to_i, "offenses" => offenses.to_i }
  when "conformance"
    match = stdout.match(/(\d+) спек, (\d+) checks(?: \(содержательных (\d+)\))?, (\d+) failures, (\d+) расхождений/)
    match && {
      "specifications" => match[1].to_i,
      "checks" => match[2].to_i,
      "substantive_checks" => match[3]&.to_i || match[2].to_i,
      "failures" => match[4].to_i,
      "expectation_drifts" => match[5].to_i,
    }
  end

  {
    "name" => name,
    "command" => command,
    "exit" => status.exitstatus,
    "signal" => status.signaled? ? status.termsig : nil,
    "seconds" => seconds.round(2),
    "summary" => summary,
    "stdout" => stdout,
    "stderr" => stderr,
  }
end

payload = {
  "schema_version" => 1,
  "generated_at" => PayCompilerEvidence.generated_at,
  "source" => source,
  "runtime" => runtime,
  "passed" => results.all? { |result| result["exit"] == 0 && result["signal"].nil? },
  "checks" => results,
}

if options[:receipt]
  PayCompilerEvidence.write(options[:receipt], payload)
  puts("Wrote #{options[:receipt]}")
end

exit(payload["passed"] ? 0 : 1)
