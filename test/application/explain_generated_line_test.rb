# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Application
    class ExplainGeneratedLineTest < Minitest::Test
      def setup
        @use_case = ExplainGeneratedLine.new
      end

      def test_resolves_a_generated_line_back_to_the_specification
        with_generated_output do |dir|
          service = File.join(dir, "novapay_service.rb")
          line = line_of(service, "def create_request")
          answer = @use_case.call(target: "#{service}:#{line}")

          assert_equal "create_request", answer.symbol
          assert_equal "#/paths/~1payouts/post", answer.pointer
          assert_equal SPEC, answer.source_file
          refute_empty answer.source_excerpt
          assert answer.generated_excerpt.any? { |row| row["focus"] && row["text"].include?("create_request") }
        end
      end

      def test_reports_the_diagnostics_covering_the_construct
        with_generated_output do |dir|
          service = File.join(dir, "novapay_service.rb")
          line = line_of(service, "def create_request")
          codes = @use_case.call(target: "#{service}:#{line}").diagnostics.map { |entry| entry["code"] }

          assert_includes codes, "MONEY-UNIT-001"
          assert_includes codes, "IDEMP-001"
        end
      end

      def test_truncates_a_span_that_covers_a_whole_operation
        with_generated_output do |dir|
          service = File.join(dir, "novapay_service.rb")
          line = line_of(service, "def create_request")
          excerpt = @use_case.call(target: "#{service}:#{line}").source_excerpt

          assert_operator excerpt.count { |row| row["focus"] }, :<=, ExplainGeneratedLine::MAX_FOCUS_LINES
          assert excerpt.last["text"].start_with?("…"), "expected an elision marker, got #{excerpt.last.inspect}"
        end
      end

      def test_rejects_a_malformed_target
        error = assert_raises(ExplainGeneratedLine::Error) { @use_case.call(target: "no-line-here") }
        assert_match(/expected FILE:LINE/, error.message)
      end

      def test_rejects_a_missing_generated_file
        error = assert_raises(ExplainGeneratedLine::Error) { @use_case.call(target: "/nonexistent/service.rb:1") }
        assert_match(/no such generated file/, error.message)
      end

      def test_requires_a_source_map_beside_the_generated_file
        Dir.mktmpdir do |dir|
          orphan = File.join(dir, "orphan.rb")
          File.write(orphan, "# frozen_string_literal: true\n")

          error = assert_raises(ExplainGeneratedLine::Error) { @use_case.call(target: "#{orphan}:1") }
          assert_match(/no source map/, error.message)
        end
      end

      def test_source_excerpt_redacts_password_format_even_for_an_unknown_alias
        Dir.mktmpdir do |dir|
          spec = File.join(dir, "provider.yaml")
          File.write(spec, <<~YAML)
            openapi: 3.1.0
            info: { title: Redaction, version: "1" }
            paths: {}
            components:
              schemas:
                auth_material:
                  example: explain-leak-canary
                  type: string
                  format: password
          YAML

          excerpt = @use_case.send(:source_excerpt, spec, "#/components/schemas/auth_material")
          text = excerpt.map { |row| row.fetch("text") }.join("\n")

          refute_includes text, "explain-leak-canary"
          assert_includes text, "[REDACTED]"
        end
      end

      private

      SPEC = File.expand_path("../../docs/provider_api.yaml", __dir__)

      def with_generated_output
        Dir.mktmpdir do |root|
          destination = File.join(root, "novapay")
          result = GenerateIntegration.new.call(
            spec_path: SPEC,
            provider_name: "novapay",
            profile: Domain::TargetProfile.load(File.expand_path("../../profiles/space_payments.v1.yml", __dir__)),
            output_dir: destination
          )
          assert result.success?, "generation failed: #{result.diagnostics.join("\n")}"
          yield destination
        end
      end

      def line_of(path, needle)
        index = File.readlines(path).index { |text| text.include?(needle) }
        refute_nil index, "#{needle.inspect} not found in #{path}"
        index + 1
      end
    end
  end
end
