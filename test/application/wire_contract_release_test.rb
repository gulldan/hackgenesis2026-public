# frozen_string_literal: true

require "psych"
require_relative "test_helper"

module PayCompiler
  module Application
    class WireContractReleaseTest < Minitest::Test
      ROOT = File.expand_path("../..", __dir__)

      def test_every_wire_rejection_leaves_existing_output_byte_for_byte_untouched
        profile = Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
        cases = {
          "WIRE-MEDIA-TYPE-001" => lambda do |document|
            create = document.dig("paths", "/payouts", "post")
            original_media = create.dig("requestBody", "content", "application/json")
            create["requestBody"]["content"] = { "application/xml" => original_media }
          end,
          "WIRE-PARAM-UNBOUND-001" => lambda do |document|
            create = document.dig("paths", "/payouts", "post")
            create.fetch("parameters") << { "name" => "merchant", "in" => "query", "required" => true }
          end,
          "WIRE-STATUS-RANGE-001" => lambda do |document|
            create = document.dig("paths", "/payouts", "post")
            create.fetch("responses")["2XX"] = create.fetch("responses").delete("201")
          end,
          "WIRE-SERVER-SCOPE-001" => lambda do |document|
            document.dig("paths", "/payouts", "post")["servers"] = [{ "url" => "https://create.example/v1" }]
            document.dig("paths", "/payouts/{payout_id}", "get")["servers"] = [
              { "url" => "https://status.example/v1" }
            ]
          end
        }

        cases.each do |expected_code, mutate|
          document = Psych.safe_load(File.binread(File.join(ROOT, "docs/provider_api.yaml")), aliases: false)
          mutate.call(document)
          Dir.mktmpdir do |directory|
            spec_path = File.join(directory, "provider.yaml")
            File.binwrite(spec_path, Psych.dump(document))
            destination = File.join(directory, "output")
            FileUtils.mkdir_p(File.join(destination, "nested"))
            File.binwrite(File.join(destination, "sentinel"), "old\x00bytes")
            File.binwrite(File.join(destination, "nested", "state"), "unchanged\n")
            before = snapshot(destination)

            result = GenerateIntegration.new.call(
              spec_path: spec_path,
              provider_name: "wire_fixture",
              profile: profile,
              output_dir: destination
            )

            refute_predicate result, :success?, expected_code
            assert_nil result.artifacts, expected_code
            assert_includes result.diagnostics.map(&:code), expected_code
            assert_equal before, snapshot(destination), expected_code
          end
        end
      end

      private

      def snapshot(directory)
        Dir.glob("**/*", File::FNM_DOTMATCH, base: directory)
          .reject { |name| [".", ".."].include?(name) }
          .sort
          .to_h do |name|
            path = File.join(directory, name)
            [name, File.directory?(path) ? :directory : File.binread(path)]
          end
      end
    end
  end
end
