#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "tmpdir"
require_relative "support/evidence"

root = File.expand_path("..", __dir__)
mutations = [
  {
    name: "drop_money_reconciliation", file: "lib/pay_compiler/emission/ruby_service/response_emitter.rb",
    target: '          writer << "        validate_response_amount!(decoded_amount, operation)"',
    replacement: '          writer << "        # reconciliation removed by mutation test"',
    test: "test/emission/pipeline_test.rb", pattern: "test_successful_responses_enforce_operation_correlation_and_money_echoes"
  },
  {
    name: "drop_terminal_snapshot_guard", file: "lib/pay_compiler/emission/ruby_service/contracts_emitter.rb",
    target: '          writer << "    return nil unless #{deep_frozen_literal(context.poll_final_statuses)}.include?(status)"', # rubocop:disable Lint/InterpolationCheck -- literal source anchor
    replacement: '          writer << "    return nil"',
    test: "test/emission/pipeline_test.rb", pattern: "test_polling_preserves_final_snapshots_before_and_during_transport"
  },
  {
    name: "accept_non_finite_example", file: "lib/pay_compiler/emission/schema_examples.rb",
    target: "return finite_numeric_example(schema)", replacement: "return value",
    test: "test/emission/schema_examples_test.rb", pattern: "test_non_finite_numbers_are_replaced_with_json_safe_schema_examples"
  },
].freeze
results = mutations.map do |mutation|
  command = [RbConfig.ruby, "-Itest", mutation.fetch(:test), "--name", mutation.fetch(:pattern)]
  baseline_out, baseline_err, baseline = Open3.capture3(*command, chdir: root)
  abort("baseline failed: #{mutation[:name]}\n#{baseline_out}#{baseline_err}") unless baseline.success?
  result = nil
  Dir.mktmpdir("paycompiler-mutation-") do |directory|
    %w[lib test profiles docs].each { |name| FileUtils.cp_r(File.join(root, name), directory) }
    file = File.join(directory, mutation.fetch(:file))
    source = File.read(file)
    abort("mutation anchor changed: #{mutation[:name]}") unless source.scan(mutation.fetch(:target)).length == 1
    File.write(file, source.sub(mutation.fetch(:target), mutation.fetch(:replacement)))
    stdout, stderr, status = Open3.capture3(*command, chdir: directory)
    # A syntax/load failure does not prove the behavior assertion caught it.
    assertions_failed = stdout.match?(/[1-9]\d* failures, 0 errors/)
    result = { name: mutation[:name], baseline_passed: true, mutant_rejected: !status.success? && assertions_failed,
               exit_status: status.exitstatus, output_sha256: Digest::SHA256.hexdigest(stdout + stderr) }
  end
  puts JSON.generate(result)
  result
end
receipt = { source: PayCompilerEvidence.source, runtime: PayCompilerEvidence.runtime, mutations: results }
PayCompilerEvidence.write(ARGV.fetch(0, "tmp/mutation-review.json"), receipt)
exit(results.all? { |result| result[:mutant_rejected] } ? 0 : 1)
