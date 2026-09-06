# frozen_string_literal: true

require "digest"
require "json"
require "psych"
require "stringio"
require_relative "test_helper"
require "pay_compiler/cli"
require_relative "../support/target_profile_fixture"

module PayCompiler
  module Application
    class CompilerReleaseIntegrityTest < Minitest::Test
      ROOT = File.expand_path("../..", __dir__)
      PROFILE_PATH = File.join(ROOT, "profiles/space_payments.v1.yml")
      NOVAPAY_PATH = File.join(ROOT, "docs/provider_api.yaml")
      CASCADE_PATH = File.join(ROOT, "docs/specs/cascade.yaml")
      VAGUE_PATH = File.join(ROOT, "docs/specs/broken/no-money-evidence.yaml")

      def setup
        @profile = Domain::TargetProfile.load(PROFILE_PATH)
        @compiler = CompileSpecification.new
      end

      # A failing safety audit does not unmake the program the compiler built;
      # it withholds clearance to move money with it. `success?` answers the
      # first question, `releasable?` the second.
      def test_a_failing_safety_audit_blocks_release_without_discarding_the_program
        finding = Safety::Finding.new(
          code: "PAY-TEST-001",
          title: "unsafe test path",
          status: :fail,
          message: "unsafe"
        )
        report = Safety::Report.build(provider_name: "novapay", findings: [finding])
        auditor = Object.new
        auditor.define_singleton_method(:call) { |_compilation| report }
        compiler = CompileSpecification.new(release_policy: ReleasePolicy.new(auditor: auditor))
        result = compiler.call(spec_path: NOVAPAY_PATH, provider_name: "novapay", profile: @profile)

        assert_predicate result, :success?, result.diagnostics.join("\n")
        refute_predicate result, :releasable?
        refute_nil result.compilation, "the blocked model remains inspectable"
        assert_equal ["COMPILE-SAFETY-001"], result.blocking_diagnostics.map(&:code)
        assert_equal :unsafe, result.compilation.metadata.dig(:safety, :status)
      end

      def test_an_internal_argument_error_is_not_reported_as_bad_input
        broken_analyzer = Class.new do
          def initialize(**); end

          def call
            raise ArgumentError, "compiler invariant failed"
          end
        end
        compiler = CompileSpecification.new(analyzer_class: broken_analyzer)

        error = assert_raises(ArgumentError) do
          compiler.call(spec_path: NOVAPAY_PATH, provider_name: "novapay", profile: @profile)
        end

        assert_equal "compiler invariant failed", error.message
      end

      def test_provider_slug_has_one_canonical_class_and_environment_prefix
        invalid_names = ["nova__pay", "nova_pay_", "nova_1", "a" * 65]

        invalid_names.each do |provider_name|
          result = @compiler.call(spec_path: NOVAPAY_PATH, provider_name:, profile: @profile)

          refute result.success?, provider_name
          assert_equal ["COMPILE-INPUT-001"], result.diagnostics.map(&:code), provider_name
        end
      end

      # `--strict` moves the release bar, not the compile bar: a finding that
      # only asks for a human read still leaves a compiled program behind.
      def test_strict_compilation_blocks_release_on_manual_review_findings
        finding = Safety::Finding.new(
          code: "PAY-TEST-002",
          title: "review test path",
          status: :warn,
          message: "review"
        )
        report = Safety::Report.build(provider_name: "novapay", findings: [finding])
        auditor = Object.new
        auditor.define_singleton_method(:call) { |_compilation| report }
        compiler = CompileSpecification.new(release_policy: ReleasePolicy.new(auditor: auditor))

        result = compiler.call(
          spec_path: NOVAPAY_PATH,
          provider_name: "novapay",
          profile: @profile,
          strict: true
        )

        assert_predicate result, :success?, result.diagnostics.join("\n")
        refute_predicate result, :releasable?
        assert_equal ["COMPILE-SAFETY-REVIEW-001"], result.blocking_diagnostics.map(&:code)

        lenient = compiler.call(spec_path: NOVAPAY_PATH, provider_name: "novapay", profile: @profile)

        assert_predicate lenient, :releasable?, "without --strict a review finding does not hold the release"
      end

      def test_advisory_unresolved_diagnostics_do_not_block_other_supported_surfaces
        diagnostic = Diagnostics::Diagnostic.new(
          code: "ROLE-UNRESOLVED-001",
          severity: :warning,
          message: "No status operation was selected",
          details: { role: "status" }
        )
        compilation = Compilation.allocate
        compilation.send(
          :initialize,
          provider_name: "create_only",
          source_path: NOVAPAY_PATH,
          spec_digest: "0" * 64,
          profile: @profile,
          hir: nil,
          mir: nil,
          operations: [],
          mappings: {},
          diagnostics: [diagnostic],
          provenance: [],
          metadata: {}
        )

        refute_predicate compilation, :unresolved?
      end

      # A decimal amount whose width nobody knows has no faithful encoding. What
      # must never happen is a service that sends a number it cannot justify -
      # not the artifacts themselves. So the width is carried into the generated
      # code as a refusal: `MONEY_FORMAT_UNRESOLVED` makes `encode_money` raise
      # before any request is built, the release stays blocked through
      # `unresolved?`, and the operator holds the report that names the missing
      # declaration and can answer it with `paycompiler resolve`.
      def test_ambiguous_decimal_width_blocks_release_and_makes_the_service_refuse
        with_modified_novapay do |document, spec_path, directory|
          document.dig("components", "schemas", "CreatePayoutRequest", "properties")["amount"] = {
            "type" => "string",
            "description" => "Amount in major units",
            "pattern" => '^\d+\.\d{1,4}$',
            "example" => "1500.00"
          }
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "ambiguous_width")

          assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
          refute_predicate compiled, :releasable?
          refute_nil compiled.compilation, "the blocked MIR remains inspectable"
          assert_predicate compiled.compilation, :unresolved?
          assert_empty compiled.blocking_diagnostics,
            "the width is an open decision, not an error: it blocks release through `unresolved?`"
          diagnostic = compiled.diagnostics.find { |item| item.code == "MONEY-FORMAT-UNRESOLVED" }
          refute_nil diagnostic
          assert_equal :warning, diagnostic.severity
          conversion = compiled.compilation.mir.procedure(:create_request).instructions.find do |instruction|
            instruction.opcode == :format_decimal
          end
          assert(conversion.arguments[:format_unresolved])

          context = Emission::Context.new(compiled.compilation)

          assert_predicate context, :money_width_unresolved?
          service_source = Emission::RubyServiceRenderer.new(context).render.content
          assert_includes service_source, "MONEY_FORMAT_UNRESOLVED = true"
          assert_includes service_source, "MONEY_DECIMAL_PLACES = nil"
          assert_includes service_source, "if MONEY_DECIMAL_PLACES.nil? && MONEY_FORMAT_UNRESOLVED"
          assert_includes Emission::RSpecRenderer.new(context).render,
            "to raise_error(Provider::MoneyInputError)"

          destination = File.join(directory, "generated")
          generated = GenerateIntegration.new.call(
            spec_path: spec_path,
            provider_name: "ambiguous_width",
            profile: @profile,
            output_dir: destination
          )

          assert_predicate generated, :success?, generated.diagnostics.join("\n")
          refute_predicate generated, :releasable?, "an unresolved width may not be promoted"
          assert_includes generated.artifacts.keys, "ambiguous_width_service.rb"
          assert_path_exists File.join(destination, "SAFETY.md")
        end
      end

      def test_a_matching_lock_is_applied_before_lowering
        preliminary = compile(VAGUE_PATH, provider: "vague", optimize: false)
        resolver = Decisions::Resolver.new(preliminary.compilation)
        question = resolver.questions.find { |candidate| candidate.code == "MONEY-UNIT-UNRESOLVED" }

        Dir.mktmpdir do |directory|
          lock_path = File.join(directory, "decisions.lock.yml")
          resolver.lockfile_with({ question => "minor" }).write(lock_path)

          result = compile(VAGUE_PATH, provider: "vague", optimize: false, lock_path: lock_path)

          assert_nil result.compilation.mappings.dig(:money, :factor)
          assert_equal :dynamic, result.compilation.mappings.dig(:money, :provider_scale)
          assert_equal 1, result.compilation.metadata.dig(:decision_resolution, "applied")
          refute_includes result.diagnostics.map(&:code), "MONEY-UNIT-UNRESOLVED"
          assert_equal Digest::SHA256.file(lock_path).hexdigest, result.compilation.metadata[:decision_lock_sha256]
        end
      end

      def test_an_explicit_missing_or_non_regular_lock_fails_closed
        Dir.mktmpdir do |directory|
          missing = File.join(directory, "missing.lock.yml")
          missing_result = compile(NOVAPAY_PATH, provider: "novapay", lock_path: missing)

          refute_predicate missing_result, :success?
          assert_nil missing_result.compilation
          assert_equal ["COMPILE-INPUT-001"], missing_result.diagnostics.map(&:code)
          assert_includes missing_result.diagnostics.first.message, "does not exist"

          non_regular = File.join(directory, "lock-directory")
          Dir.mkdir(non_regular)
          directory_result = compile(NOVAPAY_PATH, provider: "novapay", lock_path: non_regular)

          refute_predicate directory_result, :success?
          assert_nil directory_result.compilation
          assert_equal ["COMPILE-INPUT-001"], directory_result.diagnostics.map(&:code)
          assert_includes directory_result.diagnostics.first.message, "regular file"

          regular = File.join(directory, "regular.lock.yml")
          File.binwrite(regular, "version: 1\nanswers: {}\n")
          symlink = File.join(directory, "symlink.lock.yml")
          File.symlink(regular, symlink)
          symlink_result = compile(NOVAPAY_PATH, provider: "novapay", lock_path: symlink)

          refute_predicate symlink_result, :success?
          assert_nil symlink_result.compilation
          assert_equal ["COMPILE-INPUT-001"], symlink_result.diagnostics.map(&:code)
          assert_includes symlink_result.diagnostics.first.message, "regular file"
        end
      end

      def test_webhook_algorithm_decision_reaches_the_signature_verifier
        preliminary = compile(CASCADE_PATH, provider: "cascade", optimize: false)
        resolver = Decisions::Resolver.new(preliminary.compilation)
        answers = resolver.questions.to_h do |question|
          value = case question.subject
                  when "status.sending" then "in_progress"
                  when "status.blocked" then "rejected"
                  when /webhook\.signature_algorithm/ then "hmac-sha256"
                  when /webhook\.unverified_callback/ then "reject"
                  end
          [question, value]
        end

        Dir.mktmpdir do |directory|
          lock_path = File.join(directory, "decisions.lock.yml")
          resolver.lockfile_with(answers).write(lock_path)
          result = compile(CASCADE_PATH, provider: "cascade", optimize: false, lock_path: lock_path)
          verifier = result.compilation.mir.procedure(:process_callback).instructions
            .find { |instruction| instruction.opcode == :verify_signature }

          assert_equal "hmac-sha256", verifier.arguments[:algorithm]
          assert_equal "hex_lower", verifier.arguments[:encoding]
          refute_includes result.diagnostics.map(&:code), "SEC-WEBHOOK-001"
        end
      end

      def test_a_lock_for_other_bytes_is_never_applied
        preliminary = compile(VAGUE_PATH, provider: "vague", optimize: false)
        resolver = Decisions::Resolver.new(preliminary.compilation)
        question = resolver.questions.find { |candidate| candidate.code == "MONEY-UNIT-UNRESOLVED" }

        Dir.mktmpdir do |directory|
          lock_path = File.join(directory, "decisions.lock.yml")
          stale = Decisions::Lockfile.empty(
            provider: "vague",
            spec: File.basename(VAGUE_PATH),
            spec_digest: "0" * 64
          ).merge({ question => "minor" }, spec_digest: "0" * 64)
          stale.write(lock_path)

          result = compile(VAGUE_PATH, provider: "vague", optimize: false, lock_path: lock_path)

          assert_nil result.compilation.mappings.dig(:money, :factor)
          assert_includes result.diagnostics.map(&:code), "DECISION-LOCK-DIGEST-001"
          assert_equal 0, result.compilation.metadata.dig(:decision_resolution, "applied")
        end
      end

      def test_ingestion_profile_and_manifest_hash_the_bytes_that_were_read
        result = compile(NOVAPAY_PATH, provider: "novapay")
        compilation = result.compilation

        assert_equal Digest::SHA256.file(NOVAPAY_PATH).hexdigest, compilation.spec_digest
        assert_equal Digest::SHA256.file(PROFILE_PATH).hexdigest, compilation.metadata[:profile_sha256]
        assert_match(/\A[0-9a-f]{64}\z/, compilation.metadata[:compiler_sha256])
        assert_equal BuildIdentity.mir_digest(compilation.mir), compilation.metadata[:mir_sha256]

        Dir.mktmpdir do |directory|
          GenerateIntegration.new.send(:write_compiler_artifacts, directory, compilation)
          manifest = JSON.parse(File.binread(File.join(directory, "generation.json")))

          assert_equal compilation.spec_digest, manifest["source_sha256"]
          assert_equal compilation.metadata[:profile_sha256], manifest["target_profile_sha256"]
          assert_equal compilation.metadata[:compiler_sha256], manifest["compiler_sha256"]
          assert_equal compilation.metadata[:mir_sha256], manifest["mir_sha256"]
          assert_equal compilation.metadata.dig(:safety, :status).to_s, manifest.dig("safety", "status")
          assert_equal({ "present" => false, "sha256" => nil }, manifest["decision_lock"])
        end

        Dir.mktmpdir do |directory|
          lock_path = File.join(directory, "decisions.lock.yml")
          Decisions::Lockfile.empty(
            provider: "novapay",
            spec: File.basename(NOVAPAY_PATH),
            spec_digest: compilation.spec_digest
          ).write(lock_path)
          locked = compile(NOVAPAY_PATH, provider: "novapay", lock_path: lock_path).compilation
          GenerateIntegration.new.send(:write_compiler_artifacts, directory, locked)
          manifest = JSON.parse(File.binread(File.join(directory, "generation.json")))

          assert manifest.dig("decision_lock", "present")
          assert_equal Digest::SHA256.file(lock_path).hexdigest, manifest.dig("decision_lock", "sha256")
        end
      end

      def test_mir_identity_handles_yaml_temporal_scalars_and_deep_metadata
        mir = compile(NOVAPAY_PATH, provider: "novapay").compilation.mir
        nested = { "leaf" => "value" }
        140.times { nested = { "child" => nested } }
        metadata = mir.metadata.merge(
          yaml_values: {
            timestamp: Time.new(2026, 4, 6, 12, 34, Rational(56_789, 1_000), "+09:00"),
            date: Date.new(2026, 4, 6),
            nested: nested
          }
        )
        temporal = mir.with(metadata: metadata)

        digest = BuildIdentity.mir_digest(temporal)
        repeated = BuildIdentity.mir_digest(temporal)
        changed = temporal.with(metadata: metadata.merge(yaml_values: metadata.fetch(:yaml_values).merge(
          date: Date.new(2026, 4, 7)
        )))

        assert_match(/\A[0-9a-f]{64}\z/, digest)
        assert_equal digest, repeated
        refute_equal digest, BuildIdentity.mir_digest(changed)
      end

      def test_generation_does_not_touch_the_destination_after_rejection
        diagnostic = Diagnostics::Diagnostic.new(
          code: "TEST-REJECTED-001",
          severity: :error,
          message: "not releasable"
        )
        rejected = CompileSpecification::Result.new(compilation: nil, diagnostics: [diagnostic])
        compiler = Object.new
        compiler.define_singleton_method(:call) { |**| rejected }
        emitter = Object.new
        emitter.define_singleton_method(:call) { |**| raise "emitter must not run" }

        Dir.mktmpdir do |directory|
          destination = File.join(directory, "output")
          Dir.mkdir(destination)
          sentinel = File.join(destination, "owned-by-user")
          File.binwrite(sentinel, "keep")

          result = GenerateIntegration.new(compiler: compiler, emitter: emitter).call(
            spec_path: NOVAPAY_PATH,
            provider_name: "novapay",
            profile: @profile,
            output_dir: destination
          )

          refute_predicate result, :success?
          assert_equal "keep", File.binread(sentinel)
          assert_equal ["owned-by-user"], Dir.children(destination)
        end
      end

      def test_local_ingestion_errors_block_release_without_discarding_a_valid_payment_program
        with_modified_novapay do |document, spec_path, directory|
          document["paths"]["/unrelated-broken"] = {
            "get" => {
              "operationId" => "unrelatedBroken",
              "responses" => { "400" => { "description" => "bad request" } }
            }
          }
          document["components"]["schemas"]["UnusedBadReference"] = { "$ref" => 42 }
          File.binwrite(spec_path, Psych.dump(document))

          output = File.join(directory, "generated")
          generated = GenerateIntegration.new.call(
            spec_path: spec_path,
            provider_name: "recoverable_ingestion",
            profile: @profile,
            output_dir: output
          )

          assert_predicate generated, :success?, generated.diagnostics.join("\n")
          refute_predicate generated, :releasable?
          assert_includes generated.diagnostics.map(&:code), "SPEC-RESPONSE-001"
          assert_includes generated.diagnostics.map(&:code), "SPEC-REF-004"
          assert_path_exists File.join(output, "recoverable_ingestion_service.rb")
          assert_path_exists File.join(output, "diagnostics.json")
        end
      end

      # A mandatory provider field with no source in the target contract holds
      # the release, and holds it identically whichever way the allOf branches
      # are ordered. The integration is still written out, because the operator
      # needs the generated service and guide to see what `settlement_note`
      # would have to be wired to.
      #
      # The field is deliberately per-operation prose: an account constant such
      # as merchant_account is answered by the field_source assumption and no
      # longer blocks anything, which would leave this test without a subject.
      def test_all_of_required_field_blocks_release_identically_for_every_branch_order
        merchant = {
          "type" => "object",
          "required" => ["settlement_note"],
          "properties" => { "settlement_note" => { "type" => "string" } }
        }
        signatures = %i[original_first merchant_first].map do |order|
          Dir.mktmpdir do |directory|
            document = Psych.safe_load(File.binread(NOVAPAY_PATH), aliases: false)
            original = document.dig("components", "schemas", "CreatePayoutRequest")
            branches = order == :original_first ? [original, merchant] : [merchant, original]
            document["components"]["schemas"]["CreatePayoutRequest"] = { "allOf" => branches }
            spec_path = File.join(directory, "provider.yaml")
            File.binwrite(spec_path, Psych.dump(document))

            compiled = @compiler.call(spec_path: spec_path, provider_name: "allof_fixture", profile: @profile)
            assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
            refute_predicate compiled, :releasable?
            refute_nil compiled.compilation
            unmapped = required_field_diagnostics(compiled).map { |diagnostic| diagnostic.details.fetch(:provider_field) }
            assert_equal ["settlement_note"], unmapped
            assert_equal ["FIELD-REQUIRED-UNMAPPED-001"], compiled.blocking_diagnostics.map(&:code).uniq

            output = File.join(directory, "generated")
            generated = GenerateIntegration.new.call(
              spec_path: spec_path,
              provider_name: "allof_fixture",
              profile: @profile,
              output_dir: output
            )
            assert_predicate generated, :success?, generated.diagnostics.join("\n")
            refute_predicate generated, :releasable?
            assert_includes generated.artifacts.keys, "allof_fixture_service.rb"
            assert_path_exists output
            required_field_diagnostics(generated).map { |diagnostic| [diagnostic.message, diagnostic.details] }
          end
        end

        assert_equal signatures.first, signatures.last
      end

      def test_all_of_with_fully_mapped_required_fields_generates_normally
        Dir.mktmpdir do |directory|
          document = Psych.safe_load(File.binread(NOVAPAY_PATH), aliases: false)
          original = document.dig("components", "schemas", "CreatePayoutRequest")
          document["components"]["schemas"]["CreatePayoutRequest"] = {
            "allOf" => [
              schema_branch(original, %w[amount currency]),
              schema_branch(original, %w[external_id recipient])
            ]
          }
          spec_path = File.join(directory, "provider.yaml")
          File.binwrite(spec_path, Psych.dump(document))

          compiled = @compiler.call(spec_path: spec_path, provider_name: "mapped_allof", profile: @profile)
          assert_predicate compiled, :success?
          assert_empty required_field_diagnostics(compiled)
          assert_equal %w[amount currency external_id recipient], compiled.compilation.mappings.fetch(:fields).keys

          output = File.join(directory, "generated")
          generated = GenerateIntegration.new.call(
            spec_path: spec_path,
            provider_name: "mapped_allof",
            profile: @profile,
            output_dir: output
          )
          assert_predicate generated, :success?
          assert generated.artifacts.keys.any? { |name| name.end_with?("_service.rb") }
          assert_path_exists output
        end
      end

      # The end-to-end shape of the release verdict. A blocking diagnostic does
      # not withhold the integration: every artifact is written, the verdict is
      # carried by SAFETY.md and generation.json, and the exit code is 1 so no
      # pipeline can promote what a person has not cleared.
      def test_a_blocking_diagnostic_does_not_stop_the_pipeline_from_emitting
        compilation = compile(NOVAPAY_PATH, provider: "novapay").compilation
        diagnostic = Diagnostics::Diagnostic.new(code: "TEST-REJECTED-001", severity: :error, message: "rejected")
        blocked = Compilation.new(**compilation.to_h.merge(diagnostics: [diagnostic]))

        Dir.mktmpdir do |directory|
          emitted = Emission::Pipeline.call(compilation: blocked, output_dir: directory)

          assert_includes emitted.artifacts.keys, "SAFETY.md"
          assert_includes emitted.artifacts.keys, "novapay_service.rb"
          assert_includes emitted.artifacts.keys, "conformance/run.rb"
          refute_empty File.binread(emitted["SAFETY.md"])
        end
      end

      # The same verdict as seen from the command line: artifacts on disk, a
      # named reason, and a non-zero status.
      def test_the_cli_writes_the_integration_and_reports_a_blocked_release
        with_modified_novapay do |document, spec_path, directory|
          # A decimal amount of unknown width: the one decision with no safe
          # value, so the release stays blocked while the artifacts are written.
          document.dig("components", "schemas", "CreatePayoutRequest", "properties")["amount"] = {
            "type" => "string",
            "description" => "Amount in major units",
            "pattern" => '^\d+\.\d{1,4}$',
            "example" => "1500.00"
          }
          File.binwrite(spec_path, Psych.dump(document))

          output = File.join(directory, "generated")
          out = StringIO.new
          status = CLI.start(
            [
              "compile", "--spec", spec_path, "--provider", "blocked_release",
              "--output", output, "--profile", PROFILE_PATH
            ],
            out: out,
            err: StringIO.new
          )

          assert_equal 1, status
          assert_includes out.string, "Not cleared for production. Artifacts were written; resolve these first:"
          assert_includes out.string, "[MONEY-FORMAT-UNRESOLVED]"
          assert_path_exists File.join(output, "blocked_release_service.rb")
          assert_path_exists File.join(output, "SAFETY.md")
          manifest = JSON.parse(File.binread(File.join(output, "generation.json")))
          assert_equal "blocked_release", manifest.fetch("provider")
          refute_nil manifest.dig("safety", "status")
        end
      end

      def test_the_cli_emits_positive_operation_samples_when_the_schema_allows_zero
        Dir.mktmpdir do |directory|
          output = File.join(directory, "generated")
          out = StringIO.new
          err = StringIO.new
          status = CLI.start(
            [
              "compile", "--spec", VAGUE_PATH, "--provider", "vague",
              "--output", output, "--profile", PROFILE_PATH
            ],
            out: out,
            err: err
          )

          assert_equal 1, status
          assert_includes out.string, "[MONEY-UNIT-UNRESOLVED]"
          assert_empty err.string
          assert_path_exists File.join(output, "vague_service.rb")
          assert_includes File.binread(File.join(output, "vague_service_spec.rb")), 'amount: BigDecimal("100.0")'
          assert_includes File.binread(File.join(output, "conformance/platform_contract.rb")),
            'SAMPLE_AMOUNT = BigDecimal("100.0")'
        end
      end

      def test_non_finite_spec_examples_do_not_break_json_artifact_emission
        with_modified_novapay do |document, spec_path, directory|
          request_example = document.dig(
            "paths", "/payouts", "post", "requestBody", "content", "application/json",
            "examples", "sbp_payout", "value"
          )
          response_example = document.dig(
            "paths", "/payouts", "post", "responses", "201", "content", "application/json", "example"
          )
          request_example["amount"] = Float::INFINITY
          response_example["amount"] = Float::NAN
          File.binwrite(spec_path, Psych.dump(document))

          destination = File.join(directory, "generated")
          generated = GenerateIntegration.new.call(
            spec_path: spec_path,
            provider_name: "nonfinite_examples",
            profile: @profile,
            output_dir: destination
          )

          assert_predicate generated, :success?, generated.diagnostics.join("\n")
          fixtures = JSON.parse(File.binread(File.join(destination, "fixtures.json")))
          assert_equal 100_000, fixtures.dig("create_request", "request", "amount")
          assert_equal 0, fixtures.dig("create_request", "response_201", "amount")
          assert_includes File.binread(File.join(destination, "nonfinite_examples_service_spec.rb")),
            'amount: BigDecimal("1000.0")'
          assert_includes File.binread(File.join(destination, "conformance/platform_contract.rb")),
            'SAMPLE_AMOUNT = BigDecimal("1000.0")'
        end
      end

      # Every role that reads the open vocabulary is named, once, at the schema
      # it reads. None of that clears the integration for release, and none of
      # it entitles the compiler to write into a directory it does not own.
      def test_open_status_vocabulary_blocks_release_and_never_touches_an_unmanaged_output
        with_modified_novapay do |document, spec_path, directory|
          document.dig("components", "schemas", "PayoutResponse", "properties", "status").delete("enum")
          document.dig("components", "schemas", "WebhookPayload", "properties", "status").delete("enum")
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "novapay")

          assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
          refute_predicate compiled, :releasable?
          assert_includes compiled.blocking_diagnostics.map(&:code), "STATUS-VOCAB-OPEN-001"
          diagnostics = compiled.diagnostics.select { |item| item.code == "STATUS-VOCAB-OPEN-001" }
          assert_equal %w[create status callback], diagnostics.map { |item| item.details.fetch(:role) }
          assert_equal(
            [
              "#/components/schemas/PayoutResponse/properties/status",
              "#/components/schemas/PayoutResponse/properties/status",
              "#/components/schemas/WebhookPayload/properties/status"
            ],
            diagnostics.map(&:pointer)
          )
          diagnostics.each do |diagnostic|
            assert_equal "status", diagnostic.details.fetch(:path)
            assert diagnostic.error?
          end
          refute_nil Diagnostics::Catalog.fetch("STATUS-VOCAB-OPEN-001")

          destination = File.join(directory, "existing-output")
          Dir.mkdir(destination)
          sentinel = File.join(destination, "owned-by-user")
          File.binwrite(sentinel, "keep\n")

          generated = GenerateIntegration.new.call(
            spec_path: spec_path,
            provider_name: "novapay",
            profile: @profile,
            output_dir: destination
          )

          refute_predicate generated, :success?, "an unmanaged output path is never published into"
          assert_nil generated.artifacts
          assert_includes generated.diagnostics.map(&:code), "STATUS-VOCAB-OPEN-001"
          assert_equal ["owned-by-user"], Dir.children(destination)
          assert_equal "keep\n", File.binread(sentinel)

          # Given a path it does own, the compiler writes the whole integration
          # and still refuses to clear it.
          fresh = File.join(directory, "fresh-output")
          published = GenerateIntegration.new.call(
            spec_path: spec_path,
            provider_name: "novapay",
            profile: @profile,
            output_dir: fresh
          )

          assert_predicate published, :success?, published.diagnostics.join("\n")
          refute_predicate published, :releasable?
          assert_includes published.artifacts.keys, "novapay_service.rb"
        end
      end

      def test_status_path_missing_from_one_success_response_blocks_release
        with_modified_novapay do |document, spec_path, _directory|
          document.dig("paths", "/payouts", "post", "responses")["202"] = {
            "description" => "Accepted without a status snapshot",
            "content" => {
              "application/json" => {
                "schema" => {
                  "type" => "object",
                  "properties" => { "id" => { "type" => "string" } }
                }
              }
            }
          }
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "novapay")

          refute_predicate compiled, :success?
          diagnostic = compiled.diagnostics.find { |item| item.code == "STATUS-PATH-MISSING-001" }
          refute_nil diagnostic
          assert diagnostic.error?
          assert_equal "#/paths/~1payouts/post/responses/202/content/application~1json/schema", diagnostic.pointer
          assert_equal(
            {
              operation_id: "createPayout",
              role: "create",
              path: "status",
              procedure: "create_request",
              response_status: "202"
            },
            diagnostic.details
          )
          refute_nil Diagnostics::Catalog.fetch("STATUS-PATH-MISSING-001")
        end
      end

      def test_create_without_a_provider_identifier_blocks_release_without_touching_output
        with_modified_novapay do |document, spec_path, directory|
          response = document.dig("components", "schemas", "PayoutResponse")
          response.fetch("properties").delete("id")
          Array(response["required"]).delete("id")
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "novapay")

          assert_predicate compiled, :success?
          refute_predicate compiled, :releasable?
          diagnostic = compiled.diagnostics.find { |item| item.code == "CREATE-PROVIDER-ID-MISSING-001" }
          refute_nil diagnostic
          assert_predicate diagnostic, :error?
          assert_equal "#/paths/~1payouts/post/responses", diagnostic.pointer
          assert_equal "createPayout", diagnostic.details.fetch(:operation_id)
          assert_equal "create", diagnostic.details.fetch(:role)
          assert_equal ["201"], diagnostic.details.fetch(:success_statuses)
          refute_nil Diagnostics::Catalog.fetch("CREATE-PROVIDER-ID-MISSING-001")

          destination = File.join(directory, "existing-output")
          Dir.mkdir(destination)
          sentinel = File.join(destination, "owned-by-user")
          File.binwrite(sentinel, "keep\n")

          generated = GenerateIntegration.new.call(
            spec_path: spec_path,
            provider_name: "novapay",
            profile: @profile,
            output_dir: destination
          )

          refute_predicate generated, :success?
          assert_nil generated.artifacts
          assert_includes generated.diagnostics.map(&:code), "CREATE-PROVIDER-ID-MISSING-001"
          assert_equal ["owned-by-user"], Dir.children(destination)
          assert_equal "keep\n", File.binread(sentinel)
        end
      end

      def test_idempotent_replay_without_platform_identifier_blocks_release_without_touching_output
        baseline = compile(NOVAPAY_PATH, provider: "novapay")
        assert_predicate baseline, :success?
        refute_includes baseline.diagnostics.map(&:code), "CREATE-PLATFORM-ID-MISSING-001"

        with_modified_novapay do |document, spec_path, directory|
          document.dig("paths", "/payouts", "post", "responses")["409"] = {
            "description" => "Existing payout without platform correlation",
            "content" => {
              "application/json" => {
                "schema" => {
                  "type" => "object",
                  "properties" => {
                    "id" => { "type" => "string" },
                    "status" => {
                      "type" => "string",
                      "enum" => %w[pending processing completed failed cancelled]
                    },
                    "amount" => { "type" => "integer" },
                    "currency" => { "type" => "string" }
                  }
                }
              }
            }
          }
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "novapay")

          refute_predicate compiled, :success?
          request = compiled.compilation.mir.procedure(:create_request).instructions.find do |instruction|
            instruction.opcode == :http_request && instruction.arguments[:role] == :create
          end
          assert_equal "idempotent_success", request.arguments.fetch(:response_actions).fetch("409")
          assert_nil request.arguments.fetch(:response_paths).fetch(:platform_id)

          diagnostic = compiled.diagnostics.find { |item| item.code == "CREATE-PLATFORM-ID-MISSING-001" }
          refute_nil diagnostic
          assert_predicate diagnostic, :fatal?
          assert_equal "#/paths/~1payouts/post/responses/409", diagnostic.pointer
          assert_equal "createPayout", diagnostic.details.fetch(:operation_id)
          assert_equal "idempotent_success", diagnostic.details.fetch(:response_action)
          assert_equal "409", diagnostic.details.fetch(:response_status)
          refute_nil Diagnostics::Catalog.fetch("CREATE-PLATFORM-ID-MISSING-001")

          destination = File.join(directory, "existing-output")
          Dir.mkdir(destination)
          sentinel = File.join(destination, "owned-by-user")
          File.binwrite(sentinel, "keep\n")

          generated = GenerateIntegration.new.call(
            spec_path: spec_path,
            provider_name: "novapay",
            profile: @profile,
            output_dir: destination
          )

          refute_predicate generated, :success?
          assert_nil generated.artifacts
          assert_includes generated.diagnostics.map(&:code), "CREATE-PLATFORM-ID-MISSING-001"
          assert_equal ["owned-by-user"], Dir.children(destination)
          assert_equal "keep\n", File.binread(sentinel)
        end
      end

      def test_ordinary_create_success_does_not_require_an_echoed_platform_identifier
        with_modified_novapay do |document, spec_path, _directory|
          document.dig(
            "paths", "/payouts", "post", "responses", "409", "content", "application/json"
          )["schema"] = { "$ref" => "#/components/schemas/ErrorResponse" }
          document.dig("components", "schemas", "PayoutResponse", "properties").delete("external_id")
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "plain_create")

          assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
          refute_includes compiled.diagnostics.map(&:code), "CREATE-PLATFORM-ID-MISSING-001"
          request = compiled.compilation.mir.procedure(:create_request).instructions.find do |instruction|
            instruction.opcode == :http_request && instruction.arguments[:role] == :create
          end
          assert_nil request.arguments.fetch(:response_paths).fetch(:platform_id)
          assert_equal "conflict", request.arguments.fetch(:response_actions).fetch("409")
        end
      end

      def test_non_scalar_response_identifier_schema_blocks_compilation
        with_modified_novapay do |document, spec_path, _directory|
          identifier = document.dig("components", "schemas", "PayoutResponse", "properties", "id")
          identifier.replace("type" => "boolean", "example" => true)
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "novapay")

          refute_predicate compiled, :success?
          diagnostics = compiled.diagnostics.select { |item| item.code == "MIR-RESPONSE-ID-TYPE-001" }
          assert_equal %w[create status], diagnostics.map { |item| item.details.fetch(:role) }
          assert(diagnostics.all?(&:fatal?))
          assert(diagnostics.all? { |item| item.details.fetch(:type) == "boolean" })
          refute_nil Diagnostics::Catalog.fetch("MIR-RESPONSE-ID-TYPE-001")
        end
      end

      def test_enum_and_const_status_vocabularies_remain_releasable
        assert_predicate compile(NOVAPAY_PATH, provider: "novapay"), :success?

        with_modified_novapay do |document, spec_path, _directory|
          %w[PayoutResponse WebhookPayload].each do |schema_name|
            status = document.dig("components", "schemas", schema_name, "properties", "status")
            status.delete("enum")
            status["const"] = "pending"
          end
          event = document.dig("components", "schemas", "WebhookPayload", "properties", "event")
          event.delete("enum")
          event["const"] = "payout.pending"
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "novapay")

          assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
          refute_includes compiled.diagnostics.map(&:code), "STATUS-VOCAB-OPEN-001"
          assert_equal({ "pending" => "in_progress" }, compiled.compilation.mappings.fetch(:statuses))
        end
      end

      # HTTP Basic beside the signature is a conjunction the generated handler
      # can execute: both credentials are compared before the body is read, so
      # the release is no longer refused. The lowered program has to show both,
      # because a credential that is not in MIR is one nothing checks.
      def test_inbound_basic_and_signature_security_is_verified_not_refused
        with_modified_novapay do |document, spec_path, _directory|
          callback = document.dig("paths", "/webhooks/payout", "post")
          callback["security"] = [{ "BasicAuth" => [], "CallbackSignature" => [] }]
          schemes = document.dig("components", "securitySchemes")
          schemes["BasicAuth"] = { "type" => "http", "scheme" => "basic" }
          schemes["CallbackSignature"] = {
            "type" => "apiKey", "in" => "header", "name" => "X-NovaPay-Signature"
          }
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "inbound_auth")

          assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
          assert_predicate compiled, :releasable?, compiled.blocking_diagnostics.join("\n")
          refute_includes compiled.diagnostics.map(&:code), "AUTH-INBOUND-UNSUPPORTED-001"

          callback_procedure = compiled.compilation.mir.procedure(:process_callback)
          credential = callback_procedure.instructions.find { |item| item.opcode == :verify_inbound_auth }
          refute_nil credential
          assert_equal "basic", credential.arguments[:scheme]
          assert_equal "Authorization", credential.arguments[:header_name]
          assert_equal %i[crypto raises], credential.effects
          transition = callback_procedure.instructions.find { |item| item.opcode == :atomic_transition }
          assert_equal(
            [{ scheme: "basic", header: "Authorization" }],
            transition.arguments.dig(:audit, :inbound_auth)
          )
          assert_predicate IR::Verifier.new.call(compiled.compilation.mir), :success?
        end
      end

      # What is still refused is a credential the handler would have to obtain
      # rather than compare. OAuth2 on an inbound operation needs an
      # introspection round trip that process_callback never makes, so the
      # release is blocked and the model stays inspectable.
      def test_inbound_oauth2_security_still_blocks_release
        with_modified_novapay do |document, spec_path, _directory|
          callback = document.dig("paths", "/webhooks/payout", "post")
          callback["security"] = [{ "InboundOauth" => [] }]
          document.dig("components", "securitySchemes")["InboundOauth"] = {
            "type" => "oauth2",
            "flows" => {
              "clientCredentials" => { "tokenUrl" => "https://novapay.example/token", "scopes" => {} }
            }
          }
          File.binwrite(spec_path, Psych.dump(document))

          compiled = compile(spec_path, provider: "inbound_auth")

          assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
          refute_predicate compiled, :releasable?
          refute_nil compiled.compilation, "the blocked model remains inspectable"
          diagnostic = compiled.diagnostics.find { |item| item.code == "AUTH-INBOUND-UNSUPPORTED-001" }
          refute_nil diagnostic
          assert_equal :error, diagnostic.severity
          assert_includes diagnostic.message, "cannot enforce"
          assert_includes compiled.blocking_diagnostics.map(&:code), "AUTH-INBOUND-UNSUPPORTED-001"
          assert_empty compiled.compilation.mir.procedure(:process_callback)
            .instructions.select { |item| item.opcode == :verify_inbound_auth }
        end
      end

      private

      def with_modified_novapay
        Dir.mktmpdir("paycompiler-status-vocabulary") do |directory|
          path = File.join(directory, "provider.yaml")
          document = Psych.safe_load(File.binread(NOVAPAY_PATH), aliases: false)
          yield document, path, directory
        end
      end

      def required_field_diagnostics(result)
        result.diagnostics.select { |diagnostic| diagnostic.code == "FIELD-REQUIRED-UNMAPPED-001" }
      end

      def schema_branch(schema, names)
        {
          "type" => "object",
          "required" => names,
          "properties" => schema.fetch("properties").slice(*names)
        }
      end

      def compile(path, provider:, **options)
        profile = provider == "cascade" ? TargetProfileFixture.for_currency("USD") : @profile
        @compiler.call(spec_path: path, provider_name: provider, profile: profile, **options)
      end
    end
  end
end
