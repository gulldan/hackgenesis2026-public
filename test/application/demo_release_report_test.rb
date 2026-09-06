# frozen_string_literal: true

require "json"
require "open3"
require "rbconfig"
require_relative "test_helper"

module PayCompiler
  module Application
    # `script/demo.rb` is the surface a reviewer watches. Whatever it says about
    # release clearance has to be the verdict the same run recorded in
    # `generation.json`; a screen that grants a release the manifest withheld is
    # worse than no screen at all.
    class DemoReleaseReportTest < Minitest::Test
      ROOT = File.expand_path("../..", __dir__)
      LABELS = {
        "artifacts_written" => "Артефакты записаны",
        "decisions_closed" => "Решения закрыты",
        "manual_review_required" => "Требуется ручная проверка рисков",
        "cleared" => "Допуск к выпуску"
      }.freeze

      def test_the_demo_reports_the_blocked_verdict_its_own_manifest_records
        stdout, release = run_demo

        refute release.fetch("cleared"), "the demo specification is expected to need manual review"
        assert release.fetch("manual_review_required")
        assert_equal expected_report(release), reported(stdout)
      end

      def test_the_demo_reports_a_cleared_verdict_when_the_safety_audit_leaves_no_residual
        stdout, release = run_demo(clear_safety: true)

        assert release.fetch("cleared")
        refute release.fetch("manual_review_required")
        assert_equal expected_report(release), reported(stdout)
      end

      private

      def expected_report(release)
        LABELS.to_h { |field, label| [label, release.fetch(field) ? "да" : "нет"] }
      end

      def reported(stdout)
        LABELS.each_value.with_object({}) do |label, found|
          value = stdout[/^#{Regexp.escape(label)}: (\S+)$/, 1]
          found[label] = value if value
        end
      end

      def run_demo(clear_safety: false)
        Dir.mktmpdir("paycompiler-demo-report") do |directory|
          command = [RbConfig.ruby]
          command << "-r#{safety_override(directory)}" if clear_safety
          command.push(File.join(ROOT, "script/demo.rb"), directory)
          stdout, stderr, status = Open3.capture3(*command, chdir: ROOT)
          assert status.success?, "#{stdout}\n#{stderr}"
          manifest = JSON.parse(File.binread(File.join(directory, "integration/generation.json")))
          return [stdout, manifest.fetch("release")]
        end
      end

      # The corpus has no specification whose payment-safety audit is residual
      # free, so the cleared branch is reached by making the audit report one.
      # Nothing else about the run changes.
      def safety_override(directory)
        path = File.join(directory, "clear_safety.rb")
        File.write(path, <<~RUBY)
          require #{File.join(ROOT, 'lib/pay_compiler').inspect}

          class << PayCompiler::Safety::Auditor
            alias_method :audit_with_residuals, :call
            def call(...) = audit_with_residuals(...).with(status: :ok)
          end
        RUBY
        path
      end
    end
  end
end
