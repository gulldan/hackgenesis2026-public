# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "tmpdir"
require_relative "../atomic_file"
require_relative "release_publisher"

module PayCompiler
  module Application
    class GenerateIntegration
      # Artifacts are written whenever a verified program exists, so an operator
      # always holds the service, the guide and the safety report. Release
      # clearance is the separate verdict `generation.json` publishes in its
      # `release` block and SAFETY.md explains. `releasable?` answers only the
      # narrower question the exit code asks - no blocking diagnostic, no open
      # decision - so it says nothing about residual payment risk and must not
      # be reported as clearance.
      Result = Data.define(:compilation, :artifacts, :diagnostics) do
        def success?
          !compilation.nil? && !artifacts.nil? && diagnostics.none?(&:fatal?)
        end

        def releasable?
          success? && diagnostics.none?(&:error?) && !compilation.unresolved?
        end

        def blocking_diagnostics
          diagnostics.select(&:error?)
        end
      end

      def initialize(compiler: CompileSpecification.new, emitter: Emission::Pipeline, publisher: ReleasePublisher.new)
        @compiler = compiler
        @emitter = emitter
        @publisher = publisher
      end

      def call(spec_path:, provider_name:, profile:, output_dir:, optimize: true, strict: false, lock_path: nil, on_compiled: nil)
        compiled = compiler.call(
          spec_path: spec_path,
          provider_name: provider_name,
          profile: profile,
          optimize: optimize,
          strict: strict,
          lock_path: lock_path
        )
        unless compiled.success?
          return Result.new(compilation: compiled.compilation, artifacts: nil, diagnostics: compiled.diagnostics)
        end

        on_compiled&.call(compiled.compilation)
        destination = File.expand_path(output_dir)
        publisher.validate_destination(destination)
        FileUtils.mkdir_p(File.dirname(destination))
        stage = Dir.mktmpdir(".paycompiler-stage-", File.dirname(destination))

        emitter.call(compilation: compiled.compilation, output_dir: stage)
        write_compiler_artifacts(stage, compiled.compilation)
        AtomicFile.write(File.join(stage, ReleasePublisher::OWNER_MARKER), ReleasePublisher::OWNER_MARKER_CONTENT)
        publisher.publish(stage: stage, destination: destination)
        stage = nil

        artifacts = Dir.glob("**/*", base: destination)
          .select { |name| File.file?(File.join(destination, name)) }
          .reject { |name| name == ReleasePublisher::OWNER_MARKER }
          .sort
          .to_h { |name| [name, File.join(destination, name)] }
          .freeze
        Result.new(compilation: compiled.compilation, artifacts: artifacts, diagnostics: compiled.diagnostics)
      rescue Emission::EmissionError, Emission::InvalidCompilation,
        ReleasePublisher::DestinationError, SystemCallError => error
        diagnostic = Diagnostics::Diagnostic.new(
          code: "EMIT-001",
          severity: :fatal,
          message: error.message,
          pointer: output_dir.to_s,
          details: {}
        )
        Result.new(
          compilation: compiled&.compilation,
          artifacts: nil,
          diagnostics: Array(compiled&.diagnostics) + [diagnostic]
        )
      ensure
        best_effort { FileUtils.remove_entry(stage) } if stage
      end

      private

      attr_reader :compiler, :emitter, :publisher

      def write_compiler_artifacts(directory, compilation)
        mir = IR::Printer.new.print(compilation.mir)
        AtomicFile.write(File.join(directory, "program.mir"), mir)
        AtomicFile.write(
          File.join(directory, "diagnostics.json"),
          JSON.pretty_generate(compilation.diagnostics.map(&:to_h)) + "\n"
        )
        manifest = {
          compiler: "paycompiler",
          compiler_version: PayCompiler::VERSION,
          compiler_sha256: compilation.metadata[:compiler_sha256],
          mir_sha256: compilation.metadata[:mir_sha256],
          provider: compilation.provider_name,
          source_dialect: compilation.metadata[:source_dialect],
          source_version: compilation.metadata[:source_version],
          target_profile: compilation.profile.id,
          target_profile_sha256: compilation.metadata[:profile_sha256],
          source: File.basename(compilation.source_path),
          source_sha256: compilation.spec_digest,
          decision_lock: {
            present: compilation.metadata[:decision_lock_present],
            sha256: compilation.metadata[:decision_lock_sha256]
          },
          decisions: compilation.metadata[:decision_resolution],
          safety: compilation.metadata[:safety],
          optimization: compilation.metadata[:optimization],
          release: release_verdict(compilation)
        }
        AtomicFile.write(File.join(directory, "generation.json"), JSON.pretty_generate(manifest) + "\n")
      end

      # The manifest states the verdict itself rather than leaving a reader to
      # re-derive it from the sibling diagnostics file.
      def release_verdict(compilation)
        blockers = compilation.diagnostics.select(&:error?).map(&:code).uniq.sort
        safety = compilation.metadata[:safety] || compilation.metadata["safety"] || {}
        safety = {} unless safety.is_a?(Hash)
        safety_status = (safety[:status] || safety["status"]).to_s
        decisions_closed = !compilation.unresolved?
        review = safety_status == "manual_review_required"
        unsafe = safety_status == "unsafe"
        {
          artifacts_written: true,
          decisions_closed: decisions_closed,
          contract_verified: false,
          safety_status: safety_status.empty? ? nil : safety_status,
          manual_review_required: review,
          cleared: blockers.empty? && decisions_closed && !review && !unsafe,
          blockers: blockers,
          unresolved_decisions: compilation.unresolved?
        }
      end

      def best_effort
        yield
      rescue StandardError
        nil
      end
    end
  end
end
