# frozen_string_literal: true

require "json"
require_relative "test_helper"

module PayCompiler
  module Application
    class ReleaseVerdictTest < Minitest::Test
      ROOT = File.expand_path("../..", __dir__)

      def test_novapay_manifest_does_not_claim_cleared_while_manual_review_is_required
        profile = Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
        compiled = CompileSpecification.new.call(
          spec_path: File.join(ROOT, "docs/provider_api.yaml"),
          provider_name: "novapay",
          profile: profile
        )
        raise compiled.diagnostics.map(&:message).join("\n") unless compiled.success?

        Dir.mktmpdir("paycompiler-release-verdict") do |directory|
          GenerateIntegration.new.send(:write_compiler_artifacts, directory, compiled.compilation)
          manifest = JSON.parse(File.binread(File.join(directory, "generation.json")))
          release = manifest.fetch("release")
          safety_status = compiled.compilation.metadata.dig(:safety, :status).to_s

          assert release.fetch("artifacts_written")
          assert_equal safety_status, release.fetch("safety_status")
          refute release.fetch("contract_verified")
          if safety_status == "manual_review_required"
            assert release.fetch("manual_review_required")
            refute release.fetch("cleared")
          end
        end
      end
    end
  end
end
