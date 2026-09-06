# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "tmpdir"
require_relative "recorder"

class ConformanceRecorderTest < Minitest::Test
  def test_nonzero_failures_are_never_written_into_the_baseline
    Dir.mktmpdir("paycompiler-conformance-recorder-") do |directory|
      path = File.join(directory, "expectations.yml")
      original = <<~YAML
        ---
        specifications:
          - provider: example
            spec: docs/example.yaml
            group: synthetic
            checks: 10
            failures: 0
      YAML
      File.write(path, original)
      out = StringIO.new
      runner = lambda do |expectation|
        ConformanceLoop::Outcome.new(
          expectation: expectation,
          checks: 12,
          failures: 2,
          placeholder: 0,
          create_unresolved: false,
          rejections: [],
          error: nil,
          seconds: 0.1,
          output: ""
        )
      end

      changed = ConformanceRecorder.call(path: path, out: out, runner: runner)

      assert_empty(changed)
      assert_equal(original, File.read(path))
      assert_includes(out.string, "не записано, 2 runtime failure(s)")
      assert_includes(out.string, "zero-failure gate")
    end
  end

  def test_zero_failure_run_updates_coverage_but_not_the_failure_gate
    Dir.mktmpdir("paycompiler-conformance-recorder-") do |directory|
      path = File.join(directory, "expectations.yml")
      File.write(path, <<~YAML)
        ---
        specifications:
          - provider: example
            spec: docs/example.yaml
            group: synthetic
            checks: 10
            failures: 0
      YAML
      out = StringIO.new
      runner = lambda do |expectation|
        ConformanceLoop::Outcome.new(
          expectation: expectation,
          checks: 12,
          failures: 0,
          placeholder: 1,
          create_unresolved: false,
          rejections: [],
          error: nil,
          seconds: 0.1,
          output: ""
        )
      end

      changed = ConformanceRecorder.call(path: path, out: out, runner: runner)

      assert_equal({ "example" => { checks: 12, failures: 0, placeholder: 1 } }, changed)
      updated = File.read(path)
      assert_includes(updated, "checks: 12")
      assert_includes(updated, "failures: 0")
      refute_includes(updated, "failures: 1")
    end
  end
end
