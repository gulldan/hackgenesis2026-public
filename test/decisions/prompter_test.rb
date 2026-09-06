# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Decisions
    class PrompterTest < Minitest::Test
      include DecisionsFixture

      DIGEST = "1111111111111111111111111111111111111111111111111111111111111111"

      def test_interactive_run_accepts_numbers_values_and_blank_lines
        session, transcript = run_prompter("2\nrejected\n\n", questions)

        assert_equal %w[major rejected env], values(session), "2 selects the second option"
        assert_equal 3, session.asked.length
        assert_empty session.defaulted
        assert_includes transcript, "[1/3] MONEY-UNIT-UNRESOLVED"
        assert_includes transcript, "pointer: #/paths/~1payouts/post"
        assert_includes transcript, "multiplied by 100"
        assert_includes transcript, "answer [unresolved]:"
      end

      def test_invalid_input_is_rejected_and_re_asked
        session, transcript = run_prompter("bogus\n7\nmajor\napproved\nenv\n", questions)

        assert_equal %w[major approved env], values(session)
        assert_includes transcript, "\"bogus\" is not one of minor, major, unresolved"
      end

      def test_giving_up_after_three_invalid_answers_keeps_the_default
        session, transcript = run_prompter("a\nb\nc\napproved\nenv\n", questions)

        assert_equal %w[unresolved approved env], values(session)
        assert_includes transcript, "no valid answer after 3 attempts"
      end

      def test_end_of_input_falls_back_to_defaults_for_the_remaining_questions
        session, transcript = run_prompter("minor\n", questions)

        assert_equal %w[minor in_progress env], values(session)
        assert_equal 1, session.asked.length
        assert_equal 2, session.defaulted.length
        assert_includes transcript, "(default)"
      end

      def test_non_interactive_mode_takes_every_default_without_prompting
        session, transcript = run_prompter("", questions, interactive: false)

        assert_equal %w[unresolved in_progress env], values(session)
        assert_equal 3, session.defaulted.length
        assert_empty session.asked
        refute_includes transcript, "answer ["
        assert_includes transcript, "taking defaults (non-interactive)"
        assert_includes transcript, "1 decision(s) stay open"
      end

      def test_a_recorded_answer_is_reused_instead_of_asked_again
        lock = Lockfile.empty(spec_digest: DIGEST).merge({ questions.first => "minor" })
        session, transcript = run_prompter("approved\nenv\n", questions, lockfile: lock, spec_digest: DIGEST)

        assert_equal %w[minor approved env], values(session)
        assert_equal [questions.first], session.reused
        refute_includes transcript, "[1/3]"
        assert_includes transcript, "[2/3]"
      end

      def test_a_stale_answer_is_asked_again_and_reported
        lock = Lockfile.empty(spec_digest: "old-digest").merge({ questions.first => "minor" })
        session, transcript = run_prompter("major\napproved\nenv\n", questions, lockfile: lock, spec_digest: DIGEST)

        assert_equal %w[major approved env], values(session)
        assert_equal 1, session.stale.length
        assert_includes transcript, "previously answered \"minor\" for an older specification (stale)"
        assert_includes transcript, "were given for an older specification"
      end

      def test_force_re_asks_a_fresh_answer
        lock = Lockfile.empty(spec_digest: DIGEST).merge({ questions.first => "minor" })
        session, = run_prompter("major\napproved\nenv\n", questions, lockfile: lock, spec_digest: DIGEST, force: true)

        assert_equal %w[major approved env], values(session)
        assert_empty session.reused
      end

      def test_session_answers_merge_straight_into_a_lockfile
        session, = run_prompter("minor\napproved\njwks\n", questions)
        lock = Lockfile.empty(provider: "fintrail", spec: "fintrail.yaml", spec_digest: DIGEST)
          .merge(session.answers, spec_digest: DIGEST)

        assert_equal 3, lock.size
        assert_equal "minor", lock.value_for(questions.first.id)
        assert_equal({ questions[0].id => "minor", questions[1].id => "approved", questions[2].id => "jwks" }, session.to_h)
        assert_equal "MONEY-UNIT-UNRESOLVED", lock.answer_for(questions.first.id).code
        assert_equal DIGEST, lock.answer_for(questions.first.id).spec_digest
      end

      def test_walks_the_real_question_set_of_a_specification
        compilation = compile(:fintrail)
        resolver = Resolver.new(compilation)
        session, transcript = run_prompter(
          "approved\nrejected\nrejected\nreject\n",
          resolver.questions,
          spec_digest: compilation.spec_digest
        )

        lock = resolver.lockfile_with(session.answers)
        resolution = resolver.apply(lock)

        assert resolution.complete?
        assert_equal 4, resolution.applied.length
        assert_includes transcript, "[3/4] STATUS-UNMAPPED-001"
        assert_equal "approved", resolution.decisions["status.authorized"]
      end

      def test_defaults_never_close_an_open_money_decision
        compilation = compile(:vague)
        resolver = Resolver.new(compilation)
        session, = run_prompter("", resolver.questions, interactive: false)

        resolution = resolver.apply(resolver.lockfile_with(session.answers))

        assert_equal 2, resolution.open.length, "the money unit and the unmapped field both stay open"
        assert_nil resolution.apply_to_mappings(compilation.mappings)[:money][:factor]
      end

      # Cascade rather than fintrail: it still has a question that blocks - an
      # unverifiable callback signature - beside one the compiler can settle by
      # itself, which is what the "N of them block release" line counts.
      def test_a_question_shows_the_fragment_the_consequences_and_what_is_left
        compilation = compile(:cascade)
        resolver = Resolver.new(compilation)
        blocking = resolver.questions.count(&:blocking?)
        _session, transcript = run_prompter(
          "in_progress\nhmac-sha256\n",
          resolver.questions,
          spec_digest: compilation.spec_digest,
          excerpt: SpecExcerpt.new(DecisionsFixture.spec_path(:cascade))
        )

        assert_operator blocking, :>, 0
        assert_includes transcript, "#{blocking} of them block release"
        assert_includes transcript, "[blocks release]"
        assert_includes transcript, "specification #{DecisionsFixture.spec_path(:cascade)}:"
        assert_includes transcript, "what each answer does:"
        assert_includes transcript, "no money is released"
        assert_includes transcript, "question(s) left after this one"
        assert_includes transcript, "last question."
      end

      def test_an_assumption_is_shown_with_its_value_and_its_reason
        list = [
          DecisionsFixture.question(
            code: "SEC-WEBHOOK-001",
            subject: "webhook.signature_encoding.hook",
            options: [["hex_lower", "lowercase hex"], ["base64", "standard base64"], ["unresolved", "kept open"]],
            default: "unresolved",
            assumption: ["hex_lower", "the specification names HMAC-SHA256 but no digest encoding"]
          )
        ]
        _session, transcript = run_prompter("\n", list)

        assert_includes transcript, "already assumed: hex_lower, because the specification names HMAC-SHA256"
        assert_includes transcript, "answer [hex_lower]:"
      end

      def test_a_default_that_leaves_a_money_decision_open_says_it_still_blocks_release
        list = [
          DecisionsFixture.question(
            code: "MONEY-UNIT-UNRESOLVED",
            subject: "money.unit.amount",
            options: [["minor", "scaled"], ["major", "unchanged"], ["unresolved", "kept open"]],
            default: "unresolved",
            blocking: true
          )
        ]
        session, transcript = run_prompter("", list, interactive: false)

        assert_equal ["unresolved"], values(session)
        assert_equal list, session.blocking
        assert_includes transcript, "[still blocks release]"
        assert_includes transcript, "1 of them block release: money.unit.amount"
      end

      private

      def questions
        @questions ||= [
          DecisionsFixture.question(
            code: "MONEY-UNIT-UNRESOLVED",
            subject: "money.unit.amount",
            options: [["minor", "multiplied by 100"], ["major", "sent unchanged"], ["unresolved", "kept open"]],
            default: "unresolved"
          ),
          DecisionsFixture.question(
            code: "STATUS-UNMAPPED-001",
            subject: "status.authorized",
            options: [["in_progress", "non final"], ["approved", "final success"], ["rejected", "final failure"]],
            default: "in_progress",
            pointer: "#/components/schemas/Deposit/properties/state"
          ),
          DecisionsFixture.question(
            code: "SEC-WEBHOOK-001",
            subject: "webhook.secret_source.hook",
            options: [["env", "environment variable"], ["jwks", "published public key"]],
            default: "env",
            pointer: "#/webhooks/hook/post"
          )
        ]
      end

      def run_prompter(input, list, interactive: true, lockfile: nil, spec_digest: nil, force: false, excerpt: nil)
        output = StringIO.new
        session = Prompter.new(
          input: StringIO.new(input),
          output: output,
          interactive: interactive,
          force: force,
          excerpt: excerpt
        ).call(list, lockfile: lockfile, spec_digest: spec_digest)
        [session, output.string]
      end

      def values(session)
        session.answers.values
      end
    end
  end
end
