# frozen_string_literal: true

require "fileutils"
require "pathname"
require "ripper"
require_relative "../atomic_file"
require_relative "context"
require_relative "documentation_renderer"
require_relative "fixture_renderer"
require_relative "html_report_renderer"
require_relative "receipt_renderer"
require_relative "rspec_renderer"
require_relative "ruby_service_renderer"
require_relative "source_map_renderer"
require_relative "../compilation"
require_relative "../application/release_policy"
require_relative "../application/build_identity"
require_relative "../ir/verifier"
require_relative "../conformance/mock_server_renderer"
require_relative "../conformance/harness_renderer"
require_relative "../conformance/runner_renderer"
require_relative "../safety/report_renderer"

module PayCompiler
  module Emission
    class EmissionError < StandardError; end

    EmissionResult = Struct.new(:output_dir, :artifacts, keyword_init: true) do
      def paths
        artifacts.values.freeze
      end

      def [](name)
        artifacts.fetch(name.to_s)
      end
    end

    class Pipeline
      CONFORMANCE_ARTIFACTS = %w[
        conformance/mock_provider.rb
        conformance/platform_contract.rb
        conformance/run.rb
      ].freeze

      class << self
        def call(compilation:, output_dir:, release_policy: Application::ReleasePolicy.new)
          new(compilation: compilation, output_dir: output_dir, release_policy: release_policy).call
        end
      end

      def initialize(compilation:, output_dir:, release_policy: Application::ReleasePolicy.new)
        unless compilation.is_a?(PayCompiler::Compilation)
          raise InvalidCompilation, "emission requires a verified PayCompiler::Compilation"
        end

        @release_policy = release_policy
        @compilation = compilation
        @output_dir = Pathname.new(output_dir.to_s).expand_path
        raise ArgumentError, "output_dir must not be empty" if output_dir.to_s.strip.empty?
      end

      def call
        validate_emittable_compilation!
        @context = Context.new(compilation, strict_mir: true)
        ruby = RubyServiceRenderer.new(context).render
        rspec = RSpecRenderer.new(context)
        rspec_content = rspec.render
        contents = {
          context.service_filename => ruby.content,
          rspec.filename => rspec_content,
          "INTEGRATION.md" => DocumentationRenderer.new(context).render,
          "fixtures.json" => FixtureRenderer.new(context).render,
          "INTEGRATION_RECEIPT.md" => ReceiptRenderer.new(context).render,
          context.source_map_filename => SourceMapRenderer.new(context, ruby.mappings).render,
          "report.html" => HtmlReportRenderer.new(context, ruby: ruby, compilation: compilation).render,
          "SAFETY.md" => safety_report,
          "conformance/mock_provider.rb" => Conformance::MockServerRenderer.new(context).render,
          "conformance/platform_contract.rb" => Conformance::HarnessRenderer.new(context).render,
          "conformance/run.rb" => Conformance::RunnerRenderer.new(context).render
        }
        validate_ruby!(ruby.content)
        validate_ruby!(rspec_content)
        CONFORMANCE_ARTIFACTS.each { |name| validate_ruby!(contents.fetch(name)) }
        validate_artifact_names!(contents.keys)
        write_artifacts(contents)
      rescue InvalidCompilation, ArgumentError
        raise
      rescue StandardError => error
        raise EmissionError, "could not emit #{emission_subject}: #{error.message}"
      end

      private

      attr_reader :compilation, :context, :output_dir

      def emission_subject
        context&.provider_name || Support.read(compilation, :provider_name, default: "compilation")
      end

      def validate_ruby!(source)
        return if Ripper.sexp(source)

        raise EmissionError, "generated Ruby failed syntax validation"
      end

      # Preconditions for emitting correctly, and nothing more. An unmapped
      # status or an open decision does not stop a renderer from producing a
      # faithful service, guide and safety report; it stops the result from being
      # promoted, which the caller decides and reports. Withholding the files
      # would hide the very evidence needed to resolve those findings.
      def validate_emittable_compilation!
        verify_mir!
        verify_safety_projection_consistency!
      end

      def verify_mir!
        unless compilation.mir.is_a?(IR::Program)
          raise InvalidCompilation, "emission requires compilation.mir to be an IR::Program"
        end

        verification = IR::Verifier.new.call(compilation.mir)
        first_error = verification.diagnostics.find(&:error?)
        if first_error
          raise InvalidCompilation,
            "compilation MIR failed verification: #{first_error.code}: #{first_error.message}"
        end

        expected_digest = compilation.metadata[:mir_sha256].to_s
        actual_digest = Application::BuildIdentity.mir_digest(compilation.mir)
        unless expected_digest.match?(/\A[0-9a-f]{64}\z/) && expected_digest == actual_digest
          raise InvalidCompilation, "compilation MIR digest does not match the verified compiler output"
        end
      rescue InvalidCompilation
        raise
      rescue StandardError => error
        raise InvalidCompilation, "compilation MIR could not be verified: #{error.message}"
      end

      def verify_safety_projection_consistency!
        metadata = compilation.mir.metadata
        hir = compilation.hir
        projections = {
          operations: [compilation.operations, metadata[:operations]],
          mappings: [compilation.mappings, metadata[:mappings]],
          schemas: [hir&.schemas, metadata[:schemas]],
          target_contract: [compilation.profile&.contract, metadata[:target_contract]]
        }
        divergent = projections.filter_map { |name, (outer, lowered)| name unless outer == lowered }
        return if divergent.empty?

        raise InvalidCompilation,
          "compilation safety projections diverge from MIR metadata: #{divergent.sort.join(', ')}"
      rescue NoMethodError, TypeError
        raise InvalidCompilation, "compilation safety projections cannot be compared with MIR metadata"
      end

      def release_assessment
        @release_assessment ||= @release_policy.call(compilation)
      end

      def safety_report
        Safety::ReportRenderer.new(context, release_assessment.report).render
      end

      # Artifacts may sit one directory deep (conformance/), never deeper and
      # never outside the output directory.
      def validate_artifact_names!(names)
        invalid = names.find do |name|
          path = Pathname.new(name)
          path.absolute? ||
            path.each_filename.any? { |segment| segment == "." || segment == ".." } ||
            path.each_filename.count > 2
        end
        raise EmissionError, "unsafe artifact name: #{invalid.inspect}" if invalid
      end

      def write_artifacts(contents)
        FileUtils.mkdir_p(output_dir)
        paths = contents.each_with_object({}) do |(name, content), written|
          destination = output_dir.join(name)
          FileUtils.mkdir_p(destination.dirname)
          AtomicFile.write(destination, content)
          written[name] = destination.to_s.freeze
        end
        EmissionResult.new(output_dir: output_dir.to_s.freeze, artifacts: paths.freeze).freeze
      end
    end
  end
end
