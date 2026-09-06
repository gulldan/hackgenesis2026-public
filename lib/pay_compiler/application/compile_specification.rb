# frozen_string_literal: true

require "digest"
require_relative "../analysis/response_contract_validator"
require_relative "apply_decision_lock"
require_relative "build_identity"
require_relative "release_policy"

module PayCompiler
  module Application
    class CompileSpecification
      # Compiling and clearing for release are different questions. The
      # compiler succeeds once it holds a verified program; whether that program
      # may move real money is a separate verdict. Conflating them leaves an
      # operator with no artifacts to read and nothing to act on.
      Result = Data.define(:compilation, :diagnostics) do
        def success?
          !compilation.nil? && diagnostics.none?(&:fatal?)
        end

        def releasable?
          success? && diagnostics.none?(&:error?) && !compilation.unresolved?
        end

        def blocking_diagnostics
          diagnostics.select(&:error?)
        end
      end

      InputError = Class.new(StandardError)
      PROVIDER_NAME = /\A[a-z][a-z0-9]*(?:_[a-z][a-z0-9]*)*\z/
      MAX_PROVIDER_NAME_BYTES = 64
      def initialize(
        loader: Ingestion::Loader,
        analyzer_class: Analysis::Analyzer,
        verifier: IR::Verifier.new,
        decision_applier: ApplyDecisionLock.new,
        release_policy: ReleasePolicy.new
      )
        @loader = loader
        @analyzer_class = analyzer_class
        @verifier = verifier
        @decision_applier = decision_applier
        @release_policy = release_policy
      end

      def call(spec_path:, provider_name:, profile:, optimize: true, strict: false, lock_path: nil)
        validate_provider_name!(provider_name)
        source_path = File.expand_path(spec_path)
        ingestion = loader.call(source_path)
        bag = Diagnostics::Bag.new(normalize_ingestion_diagnostics(ingestion.diagnostics))
        return Result.new(compilation: nil, diagnostics: bag.to_a) unless ingestion.processable?

        spec_digest = ingestion.source_digest || Digest::SHA256.file(source_path).hexdigest

        hir = analyzer_class.new(
          document: ingestion.document,
          source_path: source_path,
          provider_name: provider_name,
          diagnostics: bag
        ).call
        decision_result = decision_applier.call(
          hir: hir,
          provider_name: provider_name,
          source_path: source_path,
          spec_digest: spec_digest,
          diagnostics: bag,
          lock_path: lock_path,
          profile: profile
        )
        hir = decision_result.hir
        bag = decision_result.diagnostics

        mir_o0 = IR::Lowerer.new(hir, profile: profile).call
        Analysis::StatusVocabularyValidator.new(
          document: ingestion.document,
          hir: hir,
          mir: mir_o0,
          diagnostics: bag,
          source_map: ingestion.source_map
        ).call
        Analysis::ResponseContractValidator.new(hir: hir, mir: mir_o0, diagnostics: bag).call
        optimization = IR::PassManager.new(
          level: optimize ? :O1 : :O0,
          verifier: verifier,
          profile: profile
        ).call(mir_o0)
        bag.concat(optimization.diagnostics)
        return Result.new(compilation: nil, diagnostics: bag.to_a) unless optimization.success?

        mir = optimization.program

        source_dialect = ingestion.document.key?("openapi") ? "openapi" : "swagger"
        source_version = ingestion.document[source_dialect]
        metadata = {
          compiler_version: PayCompiler::VERSION,
          compiler_sha256: BuildIdentity.compiler_digest,
          mir_sha256: BuildIdentity.mir_digest(mir),
          profile: profile.id,
          profile_sha256: BuildIdentity.profile_digest(profile),
          decision_lock_present: !decision_result.lockfile.source_digest.nil?,
          decision_lock_sha256: decision_result.lockfile.source_digest,
          decision_resolution: decision_result.resolution.to_h,
          optimization: optimize ? "O1" : "O0",
          optimization_statistics: optimization.statistics.to_h,
          openapi: source_version,
          source_dialect: source_dialect,
          source_version: source_version
        }
        compilation = build_compilation(
          provider_name: provider_name,
          source_path: source_path,
          spec_digest: spec_digest,
          profile: profile,
          hir: hir,
          mir: mir,
          diagnostics: bag.to_a,
          metadata: metadata,
          source_map: ingestion.source_map
        )

        assessment = release_policy.call(compilation, strict: strict)
        bag.concat(assessment.diagnostics)

        metadata = metadata.merge(safety: assessment.manifest).freeze
        compilation = build_compilation(
          provider_name: provider_name,
          source_path: source_path,
          spec_digest: spec_digest,
          profile: profile,
          hir: hir,
          mir: mir,
          diagnostics: bag.to_a,
          metadata: metadata,
          source_map: ingestion.source_map
        )
        Result.new(compilation: compilation, diagnostics: bag.to_a)
      rescue Errno::ENOENT, Errno::EACCES, InputError, Decisions::Lockfile::Error => error
        diagnostic = Diagnostics::Diagnostic.new(
          code: "COMPILE-INPUT-001",
          severity: :fatal,
          message: error.message,
          pointer: spec_path.to_s,
          details: {}
        )
        Result.new(compilation: nil, diagnostics: [diagnostic])
      end

      private

      attr_reader :loader, :analyzer_class, :verifier, :decision_applier, :release_policy

      def validate_provider_name!(provider_name)
        name = provider_name.to_s
        return if name.bytesize <= MAX_PROVIDER_NAME_BYTES && name.match?(PROVIDER_NAME)

        raise InputError,
          "provider must be at most #{MAX_PROVIDER_NAME_BYTES} bytes and match #{PROVIDER_NAME.inspect}; " \
            "got #{provider_name.inspect}"
      end

      # Analysis proposes a contract role from specification evidence; lowering
      # is the last stage that can refuse one, and it does refuse the roles it
      # cannot build a request for. The compilation - and with it the safety
      # audit and every emitted artifact - reports the program's own operation
      # table, so the auditor and the emitter never read different roles for the
      # same endpoint.
      def build_compilation(provider_name:, source_path:, spec_digest:, profile:, hir:, mir:, diagnostics:, metadata:, source_map: nil)
        Compilation.new(
          provider_name: provider_name,
          source_path: source_path,
          spec_digest: spec_digest,
          profile: profile,
          hir: hir,
          mir: mir,
          operations: lowered_operations(hir, mir),
          mappings: hir.mappings,
          diagnostics: diagnostics,
          provenance: hir.provenance,
          metadata: metadata,
          source_map: source_map
        )
      end

      def lowered_operations(hir, mir)
        lowered = mir.respond_to?(:metadata) ? mir.metadata[:operations] : nil
        lowered.is_a?(Array) ? lowered : hir.operations
      end

      def normalize_ingestion_diagnostics(entries)
        Array(entries).map do |entry|
          next entry if entry.is_a?(Diagnostics::Diagnostic)

          Diagnostics::Diagnostic.new(
            code: read(entry, :code) || "SPEC-LOAD-001",
            severity: read(entry, :severity) || :error,
            message: read(entry, :message) || entry.to_s,
            pointer: presence(read(entry, :pointer)) || read_span_pointer(entry),
            details: read(entry, :details) || {}
          )
        end
      end

      def read(value, key)
        return value.public_send(key) if value.respond_to?(key)
        return value[key] || value[key.to_s] if value.respond_to?(:[])

        nil
      end

      def presence(value)
        value unless value.to_s.strip.empty?
      end

      # A parse failure has no JSON Pointer yet, so fall back to the file
      # position: an unusable location is worse than a verbose one.
      def read_span_pointer(entry)
        span = read(entry, :source_span)
        return unless span

        file = presence(read(span, :file) || read(span, :path))
        location = [file && File.basename(file), read(span, :line), read(span, :column)].compact
        presence(location.join(":"))
      end
    end
  end
end
