# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Decisions
    class ResolverTest < Minitest::Test
      include DecisionsFixture

      def test_asks_about_an_underivable_money_unit
        question = only(questions_for(:vague), "MONEY-UNIT-UNRESOLVED")

        assert_equal "money.unit.amount", question.subject
        assert_equal "#/paths/~1payouts/post/requestBody/properties/amount", question.pointer
        assert_equal %w[major minor unresolved], question.values.sort
        assert_equal "unresolved", question.default, "the compiler must not guess a money unit"
        assert_match(/runtime currency and provider registry/, question.option("minor").description)
        assert_match(/represented exactly/, question.option("minor").description)
        assert_match(/unchanged/, question.option("major").description)
        assert_match(/unit of amount/, question.prompt)
        assert_nil question.assumption, "the field's own silence must never be assumed away"
      end

      # The unit is in the document, only not on the field. The compiler acts on
      # what it read and says so: the question keeps its options, carries the
      # reading as an assumption, stops holding the release, and the mapping it
      # produces is the one a recorded answer would have produced.
      def test_a_unit_stated_away_from_the_field_is_assumed_and_applied
        analysis = analyze_source(vague_spec("Every amount in this API is in minor units."))
        resolver = Resolver.new(analysis)
        question = only(resolver.questions, "MONEY-UNIT-UNRESOLVED")
        resolution = resolver.apply(Lockfile.empty(spec_digest: analysis[:spec_digest]))

        assert_equal "minor", question.assumption.value
        assert_equal "amount_unit", question.axis
        assert_match(/the API description/, question.assumption.rationale)
        assert_match(/in minor units/, question.assumption.rationale)
        assert_match(/not on the field itself/, question.prompt)
        assert_equal({ "money.unit.amount" => "minor" }, resolution.assumptions)
        refute_includes resolution.blocking, question, "a stated unit is not a question that holds a release"
        assumed = resolution.diagnostics.select { |diagnostic| diagnostic.code == "DECISION-ASSUMED-001" }
        assert_equal 1, assumed.length
        assert_match(/record money.unit.amount in decisions.lock.yml/, assumed.first.details[:override])

        mappings = resolution.apply_to_mappings(analysis[:mappings])
        assert_equal :minor, mappings.dig(:money, :provider_scale)
        assert_equal 100, mappings.dig(:money, :factor)
      end

      # An assumption is the compiler's reading, not a verdict. One line in the
      # overrides file replaces it, and nothing of the assumption survives.
      def test_a_recorded_answer_replaces_an_assumed_money_unit
        analysis = analyze_source(vague_spec("Every amount in this API is in minor units."))
        resolver = Resolver.new(analysis)
        question = only(resolver.questions, "MONEY-UNIT-UNRESOLVED")
        resolution = resolver.apply(resolver.lockfile_with({ question => "major" }))

        assert_empty resolution.assumptions
        assert_equal({ "money.unit.amount" => "major" }, resolution.decisions)
        mappings = resolution.apply_to_mappings(analysis[:mappings])

        assert_equal :major, mappings.dig(:money, :provider_scale)
        assert_equal 1, mappings.dig(:money, :factor)
      end

      # Both units, said once, in the same breath. There is no reading to act
      # on, so the compiler asks and keeps holding the release.
      def test_evidence_that_names_both_units_stays_blocking
        analysis = analyze_source(
          vague_spec("Amounts are in minor units, except the ones quoted in whole currency units.")
        )
        resolver = Resolver.new(analysis)
        question = only(resolver.questions, "MONEY-UNIT-UNRESOLVED")

        assert_nil question.assumption
        assert question.blocking?
        assert_match(/states both units/, question.prompt)
        assert_match(/minor units/, question.prompt)
        assert_match(/whole currency units/, question.prompt)
        assert_includes resolver.apply(Lockfile.empty(spec_digest: analysis[:spec_digest])).blocking, question
      end

      def test_asks_where_an_unmapped_provider_status_belongs
        questions = questions_for(:fintrail)
        authorized = questions.find { |question| question.subject == "status.authorized" }

        refute_nil authorized, questions.map(&:subject).inspect
        assert_equal "STATUS-UNMAPPED-001", authorized.code
        assert_equal "#/components/schemas/DepositAttributes/properties/state", authorized.pointer
        assert_equal %w[in_progress approved rejected unresolved], authorized.values
        assert_equal "in_progress", authorized.default, "an unknown status must never default to a final outcome"
        assert_match(/already a final outcome, or is the operation still in progress/, authorized.prompt)
        assert_match(/captured→approved/, authorized.prompt)

        assert_equal(
          %w[status.authorized status.chargeback status.refunded],
          questions.select { |question| question.code == "STATUS-UNMAPPED-001" }.map(&:subject).sort
        )
      end

      def test_does_not_ask_for_deployment_details_already_bound_by_the_verifier
        questions = questions_for(:fintrail).select { |question| question.code.start_with?("SEC-") }
        webhook = compile(:fintrail).mappings.fetch(:webhook)

        # The only signature question left is the one no specification can
        # answer: what the host platform hands `process_callback`.
        assert_equal ["webhook.unverified_callback.depositWebhook"], questions.map(&:subject)
        assert_equal "jws-rs256", webhook.fetch(:signature_algorithm)
        assert_equal "jws_compact", webhook.fetch(:signature_encoding)
        assert_equal "/jwks", webhook.fetch(:jwks_path)
      end

      def test_explicit_hmac_encoding_and_material_need_no_decision
        webhook = compile(:novapay).mappings.fetch(:webhook)
        questions = questions_for(:novapay)

        assert_equal "hmac-sha256", webhook.fetch(:signature_algorithm)
        assert_equal "hex_lower", webhook.fetch(:signature_encoding)
        assert_equal "raw_body", webhook.fetch(:signature_material)
        assert_empty questions.select { |question| question.subject.start_with?("webhook.signature_") }
      end

      def test_hmac_encoding_and_material_can_only_be_supplied_by_explicit_lock_answers
        compilation = compile(:novapay)
        callback = compilation.operations.find { |operation| operation.role == :callback }
        webhook = compilation.mappings.fetch(:webhook).merge(
          signature_encoding: "unresolved", signature_material: "unresolved"
        )
        diagnostic = Diagnostics::Diagnostic.new(
          code: "SEC-WEBHOOK-001", severity: :error,
          message: "signature encoding and material are unresolved", pointer: callback.source.pointer
        )
        unresolved = compilation.with(
          mappings: compilation.mappings.merge(webhook: webhook),
          diagnostics: compilation.diagnostics + [diagnostic]
        )
        resolver = Resolver.new(unresolved)
        questions = resolver.questions.select { |question| question.subject.start_with?("webhook.signature_") }

        assert_equal %w[webhook.signature_encoding.payoutWebhook webhook.signature_material.payoutWebhook],
          questions.map(&:subject).sort
        encoding_question = questions.find { |question| question.subject.include?("encoding") }
        material_question = questions.find { |question| question.subject.include?("material") }
        assert_equal "hex_lower", encoding_question.default
        assert_equal "unresolved", material_question.default
        refute_includes encoding_question.values, "auto"

        answers = questions.to_h do |question|
          [question, question.subject.include?("encoding") ? "hex_lower" : "raw_body"]
        end
        mappings = resolver.apply(resolver.lockfile_with(answers)).apply_to_mappings(unresolved.mappings)

        assert_equal "hex_lower", mappings.dig(:webhook, :signature_encoding)
        assert_equal "raw_body", mappings.dig(:webhook, :signature_material)
      end

      def test_asks_for_an_unresolved_callback_algorithm_without_guessing
        algorithm = questions_for(:cascade).find { |question| question.subject.start_with?("webhook.signature_algorithm") }

        refute_nil algorithm
        assert_equal %w[hmac-sha256 jws-rs256 unresolved], algorithm.values
        assert_equal "unresolved", algorithm.default
        assert_match(/Signature/, algorithm.prompt)
        assert_equal "hex_lower", compile(:cascade).mappings.dig(:webhook, :signature_encoding)
      end

      def test_does_not_ask_about_an_explicitly_sequenced_follow_up
        questions = questions_for(:steppepay)

        assert_empty questions.select { |question| question.code == "FLOW-MULTISTEP-001" }
      end

      def test_does_not_offer_flow_answers_that_the_lowerer_cannot_apply
        compilation = compile(:steppepay)
        diagnostic = Diagnostics::Diagnostic.new(
          code: "FLOW-MULTISTEP-001", severity: :error,
          message: "required follow-up cannot be bound",
          pointer: "#/paths/~1transfers~1{transfer_id}~1confirm/post",
          details: { operation_id: "post_transfers_transfer_id_confirm" }
        )
        questions = Resolver.new(compilation.with(diagnostics: compilation.diagnostics + [diagnostic])).questions

        assert_empty questions.select { |question| question.code == "FLOW-MULTISTEP-001" }
      end

      def test_asks_about_a_direction_the_compiler_had_to_infer
        question = only(questions_for(:novapay), "DIR-INBOUND-001")

        assert_equal "direction.payoutWebhook", question.subject
        assert_equal "#/paths/~1webhooks~1payout/post", question.pointer
        assert_equal %w[inbound outbound], question.values
        assert_equal "inbound", question.default, "the inferred classification is the default"
        assert_match(/signature header/, question.prompt)
        assert_match(/score 13/, question.prompt)
      end

      def test_does_not_ask_about_a_direction_the_specification_declares
        subjects = questions_for(:fintrail).map(&:subject) + questions_for(:cascade).map(&:subject)

        assert_empty subjects.grep(/\Adirection\./),
          "webhooks: and callbacks: containers declare the direction explicitly"
      end

      def test_does_not_ask_about_decisions_the_specification_answers
        subjects = questions_for(:novapay).map(&:subject)

        assert_empty subjects.grep(/\Amoney\./), "novapay states the unit in the description"
        assert_empty subjects.grep(/\Astatus\./), "every novapay status maps to the platform vocabulary"
      end

      def test_question_set_is_deterministic_across_runs
        first = questions_for(:fintrail)
        second = questions_for(:fintrail)

        assert_equal first.map(&:id), second.map(&:id)
        assert_equal first.map(&:subject), second.map(&:subject)
        assert_equal first.map(&:to_h), second.map(&:to_h)
        assert_equal first.map(&:id).uniq.length, first.length, "identifiers must be unique"
      end

      def test_questions_are_ordered_with_money_before_statuses
        codes = questions_for(:vague).map(&:code) + questions_for(:steppepay).map(&:code) + questions_for(:fintrail).map(&:code)

        assert_equal "MONEY-UNIT-UNRESOLVED", codes.first
        assert_equal(
          %w[STATUS-UNMAPPED-001 STATUS-UNMAPPED-001 STATUS-UNMAPPED-001 SEC-CALLBACK-ENVELOPE-001],
          questions_for(:fintrail).map(&:code)
        )
      end

      def test_applies_recorded_answers_and_reports_what_is_missing
        compilation = compile(:fintrail)
        resolver = Resolver.new(compilation)
        authorized = resolver.questions.find { |question| question.subject == "status.authorized" }

        lock = Lockfile.empty(provider: "fintrail", spec: "fintrail.yaml", spec_digest: compilation.spec_digest)
          .merge({ authorized => "approved" })
        resolution = resolver.apply(lock)

        assert_equal 1, resolution.applied.length
        assert_equal "approved", resolution.value_for(authorized.id)
        assert_equal({ "status.authorized" => "approved" }, resolution.decisions)
        assert_equal 2, resolution.unanswered.length
        assert_empty resolution.stale
        assert_empty resolution.orphans
        refute resolution.complete?
      end

      def test_a_stale_answer_is_reported_instead_of_applied
        compilation = compile(:fintrail)
        resolver = Resolver.new(compilation)
        authorized = resolver.questions.find { |question| question.subject == "status.authorized" }

        lock = Lockfile.empty(provider: "fintrail", spec: "fintrail.yaml", spec_digest: "an-older-digest")
          .merge({ authorized => "approved" })
        resolution = resolver.apply(lock)

        assert_empty resolution.applied
        assert_equal 1, resolution.stale.length
        assert_equal "approved", resolution.stale.first.value
        assert_includes resolution.unanswered.map(&:id), authorized.id
        assert_empty resolution.decisions
      end

      def test_reports_answers_that_no_longer_match_a_question
        compilation = compile(:fintrail)
        lock = Lockfile.empty(provider: "fintrail", spec: "fintrail.yaml", spec_digest: compilation.spec_digest)
          .merge([Answer.new(question_id: "0123456789abcdef", value: "approved", spec_digest: compilation.spec_digest)])

        resolution = Resolver.new(compilation).apply(lock)

        assert_equal 1, resolution.orphans.length
        assert_equal "0123456789abcdef", resolution.orphans.first.question_id
      end

      def test_an_answer_outside_the_option_set_is_not_applied
        compilation = compile(:fintrail)
        resolver = Resolver.new(compilation)
        authorized = resolver.questions.find { |question| question.subject == "status.authorized" }

        resolution = resolver.apply(
          Lockfile.empty(spec_digest: compilation.spec_digest).merge({ authorized => "settled_maybe" })
        )

        assert_empty resolution.applied
        assert_includes resolution.unanswered.map(&:id), authorized.id
      end

      def test_applying_answers_rewrites_the_compilation_mappings
        compilation = compile(:fintrail)
        resolver = Resolver.new(compilation)
        answers = resolver.questions.to_h do |question|
                    [question, case question.subject
                             when "status.authorized" then "approved"
                             when "status.refunded", "status.chargeback" then "rejected"
                             end]
                  end.compact

        resolution = resolver.apply(resolver.lockfile_with(answers))
        mappings = resolution.apply_to_mappings(compilation.mappings)

        assert resolution.complete?
        assert_equal "approved", mappings[:statuses]["authorized"]
        assert_equal "rejected", mappings[:statuses]["refunded"]
        assert_equal "in_progress", mappings[:statuses]["created"], "untouched entries survive"
        assert_equal "jws-rs256", mappings[:webhook][:signature_algorithm]
        assert_equal "jws_compact", mappings[:webhook][:signature_encoding]
        assert_equal "approved", mappings[:decisions]["status.authorized"]
        assert_equal "unresolved", compilation.mappings[:statuses]["authorized"], "the input is not modified"
      end

      def test_applies_a_callback_algorithm_before_lowering
        compilation = compile(:cascade)
        resolver = Resolver.new(compilation)
        question = resolver.questions.find { |candidate| candidate.subject.start_with?("webhook.signature_algorithm") }

        resolution = resolver.apply(resolver.lockfile_with({ question => "hmac-sha256" }))
        mappings = resolution.apply_to_mappings(compilation.mappings)

        assert_equal "hmac-sha256", mappings.dig(:webhook, :signature_algorithm)
        assert_equal "hex_lower", mappings.dig(:webhook, :signature_encoding)
      end

      def test_applying_a_money_unit_without_currency_keeps_the_factor_dynamic
        compilation = compile(:vague)
        resolver = Resolver.new(compilation)
        question = only(resolver.questions, "MONEY-UNIT-UNRESOLVED")

        minor = resolver.apply(resolver.lockfile_with({ question => "minor" })).apply_to_mappings(compilation.mappings)
        major = resolver.apply(resolver.lockfile_with({ question => "major" })).apply_to_mappings(compilation.mappings)

        assert_nil minor[:money][:factor]
        assert_equal :dynamic, minor[:money][:provider_scale]
        assert_equal :integer, minor[:money][:provider_representation]
        assert_equal 1, major[:money][:factor]
        assert_equal :major, major[:money][:provider_scale]
      end

      def test_an_answer_that_keeps_a_decision_open_changes_nothing
        compilation = compile(:vague)
        resolver = Resolver.new(compilation)
        question = only(resolver.questions, "MONEY-UNIT-UNRESOLVED")

        resolution = resolver.apply(resolver.lockfile_with({ question => "unresolved" }))
        mappings = resolution.apply_to_mappings(compilation.mappings)

        assert_equal 1, resolution.open.length
        refute_predicate resolution, :complete?
        assert_nil mappings[:money][:factor]
        assert_empty mappings[:decisions]
      end

      def test_answers_survive_recompilation_of_the_same_specification
        first = compile(:fintrail)
        lock = Resolver.new(first).lockfile_with(
          { Resolver.new(first).questions.find { |question| question.subject == "status.authorized" } => "approved" }
        )

        second = compile(:fintrail)
        resolution = Resolver.new(second).apply(lock)

        assert_equal 1, resolution.applied.length
        assert_empty resolution.stale
      end

      def test_every_shipped_specification_produces_a_stable_question_set
        expected = {
          novapay: %w[TYPE-DISCRIM-001 TYPE-DISCRIM-001 SEC-CALLBACK-ENVELOPE-001 DIR-INBOUND-001],
          fintrail: %w[STATUS-UNMAPPED-001 STATUS-UNMAPPED-001 STATUS-UNMAPPED-001 SEC-CALLBACK-ENVELOPE-001],
          steppepay: %w[TYPE-DISCRIM-001],
          # queued, sending, settled and returned are in the shared dictionary;
          # `blocked` is a compliance hold the specification does not close, so it
          # stays a question.
          cascade: %w[STATUS-UNMAPPED-001 SEC-WEBHOOK-001 SEC-CALLBACK-ENVELOPE-001],
          vague: %w[MONEY-UNIT-UNRESOLVED FIELD-REQUIRED-UNMAPPED-001]
        }

        expected.each do |name, codes|
          questions = questions_for(name)

          assert_equal codes, questions.map(&:code), name.to_s
          questions.each do |question|
            refute_empty question.prompt, "#{name}/#{question.subject} needs a prompt"
            assert question.options.all? { |option| !option.description.empty? }, "#{name}/#{question.subject}"
            assert question.valid?(question.default)
          end
        end
      end

      # A question is worth answering; only some questions must be answered
      # before a release. A question blocks when leaving it open would let the
      # generated service move money without a check nobody made: an unmapped
      # status, an unknown unit, an enforceable conditional rule. A direction
      # the compiler inferred has two real answers and a safe default, so it
      # does not.
      def test_a_question_blocks_release_when_leaving_it_open_would_be_silent
        unmapped = questions_for(:fintrail).select { |question| question.code == "STATUS-UNMAPPED-001" }
        assert unmapped.all?(&:blocking?), "an unmapped provider status is an error"
        refute questions_for(:fintrail).select { |question| question.axis == "unverified_callback" }.any?(&:blocking?)

        novapay = questions_for(:novapay)
        assert novapay.select { |question| question.axis == "required_if" }.all?(&:blocking?)
        refute novapay.select { |question| question.axis == "direction" }.any?(&:blocking?)
      end

      def test_a_resolution_names_the_questions_that_still_block_release
        compilation = compile(:fintrail)
        resolver = Resolver.new(compilation)

        empty = resolver.apply(Lockfile.empty(spec_digest: compilation.spec_digest))
        answered = resolver.apply(
          resolver.lockfile_with(resolver.questions.to_h { |question| [question, "approved"] })
        )

        assert_equal resolver.questions.select(&:blocking?).map(&:subject).sort, empty.blocking.map(&:subject).sort
        assert_empty answered.blocking
      end

      def test_reports_the_state_of_the_lock_as_diagnostics
        compilation = compile(:fintrail)
        resolver = Resolver.new(compilation)
        authorized = resolver.questions.find { |question| question.subject == "status.authorized" }
        lock = resolver.lockfile_with({ authorized => "approved" })
          .merge([Answer.new(question_id: "0123456789abcdef", value: "x", spec_digest: compilation.spec_digest)])
          .merge([Answer.new(question_id: resolver.questions.last.id, value: "env", spec_digest: "older")])

        diagnostics = resolver.apply(lock).diagnostics
        by_code = diagnostics.group_by(&:code)

        assert_equal %w[DECISION-REQUIRED-001 DECISION-STALE-001 DECISION-ORPHAN-001 DECISION-APPLIED-001 DECISION-ASSUMED-001],
          by_code.keys
        assert_equal 2, by_code["DECISION-REQUIRED-001"].length
        assert by_code["DECISION-REQUIRED-001"].all?(&:error?)
        assert_equal :warning, by_code["DECISION-STALE-001"].first.severity
        assert_equal "status.authorized = approved (from the decisions lock)", by_code["DECISION-APPLIED-001"].first.message
        assert_equal authorized.id, by_code["DECISION-APPLIED-001"].first.details[:question_id]
        assert_equal diagnostics.map(&:to_h), resolver.apply(lock).diagnostics.map(&:to_h)
      end

      def test_a_clean_lock_reports_only_applied_decisions
        compilation = compile(:vague)
        resolver = Resolver.new(compilation)
        lock = resolver.lockfile_with({ resolver.questions.first => "minor", resolver.questions.last => "configuration" })

        diagnostics = resolver.apply(lock).diagnostics

        assert_equal ["DECISION-APPLIED-001"], diagnostics.map(&:code).uniq
        assert_equal 2, diagnostics.length
        refute diagnostics.any?(&:error?)
      end

      def test_asks_about_an_endpoint_whose_inbound_evidence_stops_short_of_the_threshold
        spec = <<~YAML
          openapi: 3.0.3
          info: { title: Ambiguous, version: "1.0" }
          servers: [{ url: https://api.example }]
          paths:
            /webhook-registry:
              post:
                operationId: registerEndpoint
                requestBody:
                  required: true
                  content:
                    application/json:
                      schema:
                        type: object
                        properties:
                          url: { type: string }
                responses:
                  '200': { description: ok }
        YAML

        Dir.mktmpdir do |directory|
          path = File.join(directory, "ambiguous.yaml")
          File.binwrite(path, spec)
          result = Application::CompileSpecification.new.call(
            spec_path: path,
            provider_name: "ambiguous",
            profile: Domain::TargetProfile.load(DecisionsFixture::PROFILE),
            optimize: false
          )
          question = only(Resolver.new(result.compilation).questions, "DIR-AMBIGUOUS-001")

          assert_equal "direction.registerEndpoint", question.subject
          assert_equal "outbound", question.default
          assert_match(/score 3/, question.prompt)
        end
      end

      # The question is asked and answered at once: an unrecognised status is
      # read as non-final, which releases nothing, and the reading is reported.
      def test_an_unmapped_status_carries_the_reading_that_releases_no_money
        question = Resolver.new(unmapped_status_compilation).questions.fetch(0)

        assert_predicate question, :assumed?
        assert_equal "in_progress", question.assumption.value
        assert_equal "status_mapping", question.axis
        assert_match(/polling continues and no money is released/, question.assumption.rationale)
        assert_match(/override on the status_mapping axis/, question.assumption.rationale)
        resolution = Resolver.new(unmapped_status_compilation).apply(Lockfile.empty)
        refute_includes resolution.blocking.map(&:id), question.id, "an assumed status never holds the release"
        assert_includes resolution.assumed.map(&:id), question.id
      end

      # Words the hand-written labels call ambiguous get no reading at all:
      # `refunded` and `chargeback` belong to a lifecycle after approval and
      # `authorized` is funds held, so fintrail's three open statuses keep
      # blocking until an operator answers.
      def test_an_ambiguous_status_is_asked_without_an_assumption
        questions = questions_for(:fintrail).select { |question| question.code == "STATUS-UNMAPPED-001" }

        assert_equal %w[status.authorized status.chargeback status.refunded], questions.map(&:subject).sort
        assert questions.none?(&:assumed?)
        assert questions.all?(&:blocking?)
      end

      def test_a_recorded_answer_replaces_the_assumed_status
        compilation = unmapped_status_compilation
        resolver = Resolver.new(compilation)
        question = resolver.questions.fetch(0)

        assumed = resolver.apply(Lockfile.empty)
        recorded = resolver.apply(resolver.lockfile_with({ question => "rejected" }))

        assert_equal "in_progress", assumed.apply_to_mappings(compilation[:mappings])[:statuses]["SELECTING_TIP"]
        assert_equal "rejected", recorded.apply_to_mappings(compilation[:mappings])[:statuses]["SELECTING_TIP"]
        assert_equal "rejected", recorded.decisions.fetch(question.subject)
        refute_includes recorded.assumptions.keys, question.subject
      end

      # `unresolved` is the one answer that survives the assumption: an operator
      # who says "I do not know" gets the refusal branch back, not the default.
      def test_an_answer_of_unresolved_overrides_the_assumption_back_to_a_refusal
        resolver = Resolver.new(unmapped_status_compilation)
        question = resolver.questions.fetch(0)

        resolution = resolver.apply(resolver.lockfile_with({ question => "unresolved" }))
        mappings = resolution.apply_to_mappings(unmapped_status_compilation[:mappings])

        assert_equal "unresolved", mappings[:statuses]["SELECTING_TIP"]
        assert_empty resolution.assumptions
        refute_empty resolution.open
      end

      # One question, every spelling. SumUp declares SUCCESSFUL and successful as
      # two enum members of one state; the map keeps both rows and the answer
      # lands on both.
      def test_one_answer_settles_every_spelling_of_the_same_status
        resolver = Resolver.new(unmapped_status_compilation)
        question = resolver.questions.fetch(0)

        resolution = resolver.apply(resolver.lockfile_with({ question => "rejected" }))

        assert_equal 1, resolver.questions.length, "one canonical status, one question"
        assert_equal(
          { "SELECTING_TIP" => "rejected", "selecting_tip" => "rejected" },
          resolution.apply_to_mappings(unmapped_status_compilation[:mappings])[:statuses]
        )
      end

      # SumUp declares one state in two cases. The analysis maps both rows and
      # asks about the canonical one, which is the shape this fixture pins.
      def unmapped_status_compilation
        {
          provider_name: "sumup", source_path: "sumup.json", spec_digest: "digest",
          operations: [], hir: { schemas: {} },
          mappings: { statuses: { "SELECTING_TIP" => "unresolved", "selecting_tip" => "unresolved" } },
          diagnostics: [
            Diagnostics::Diagnostic.new(
              code: "STATUS-UNMAPPED-001", severity: :error,
              message: 'Provider status "SELECTING_TIP" has no safe Space Payments mapping',
              details: { provider_status: "SELECTING_TIP" }
            )
          ]
        }
      end

      private

      def only(questions, code)
        matching = questions.select { |question| question.code == code }

        assert_equal 1, matching.length, "expected exactly one #{code}, got #{questions.map(&:subject).inspect}"
        matching.first
      end
    end
  end
end
