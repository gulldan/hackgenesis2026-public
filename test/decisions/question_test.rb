# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Decisions
    class QuestionTest < Minitest::Test
      include DecisionsFixture

      def test_identifier_is_a_deterministic_digest_of_code_pointer_and_subject
        first = build
        second = build

        assert_equal first.id, second.id
        assert_equal 16, first.id.length
        assert_match(/\A[0-9a-f]{16}\z/, first.id)
        assert_equal(
          Digest::SHA256.hexdigest(["MONEY-UNIT-UNRESOLVED", "#/paths/~1payouts/post", "money.unit.amount"].join("\n"))[0, 16],
          first.id
        )
      end

      def test_identifier_ignores_prompt_and_option_wording
        rephrased = Question.new(
          code: "MONEY-UNIT-UNRESOLVED",
          subject: "money.unit.amount",
          prompt: "completely different wording",
          options: [%w[minor a], %w[major b], %w[unresolved c]],
          default: "major",
          pointer: "#/paths/~1payouts/post"
        )

        assert_equal build.id, rephrased.id
      end

      def test_identifier_changes_with_subject_pointer_or_code
        base = build

        refute_equal base.id, build(subject: "money.unit.total").id
        refute_equal base.id, build(pointer: "#/paths/~1other/post").id
        refute_equal base.id, build(code: "STATUS-UNMAPPED-001").id
      end

      def test_code_is_normalized_like_a_diagnostic_code
        assert_equal "MONEY-UNIT-UNRESOLVED", build(code: "money_unit_unresolved").code
      end

      def test_default_must_be_one_of_the_options
        error = assert_raises(ArgumentError) { build(default: "whatever") }

        assert_match(/is not one of/, error.message)
      end

      def test_rejects_duplicate_options_and_empty_subjects
        assert_raises(ArgumentError) do
          Question.new(code: "X-1", subject: "s", prompt: "p", options: [%w[a x], %w[a y]], default: "a")
        end
        assert_raises(ArgumentError) do
          Question.new(code: "X-1", subject: "  ", prompt: "p", options: [%w[a x]], default: "a")
        end
      end

      def test_rejects_an_identifier_that_does_not_match_the_derived_one
        error = assert_raises(ArgumentError) do
          Question.new(
            code: "X-1", subject: "s", prompt: "p", options: [%w[a x]], default: "a", id: "deadbeefdeadbeef"
          )
        end

        assert_match(/does not match the derived id/, error.message)
      end

      def test_resolve_accepts_values_numbers_and_blank_input
        question = build

        assert_equal "major", question.resolve("major")
        assert_equal "minor", question.resolve("1")
        assert_equal "unresolved", question.resolve("3")
        assert_equal question.default, question.resolve("")
        assert_equal question.default, question.resolve("   ")
        assert_nil question.resolve("nonsense")
        assert_nil question.resolve("9")
      end

      def test_options_carry_consequences
        question = build

        assert_equal %w[minor major unresolved], question.values
        refute_empty question.option("minor").description
        assert question.open?
      end

      private

      def build(code: "MONEY-UNIT-UNRESOLVED", subject: "money.unit.amount", pointer: "#/paths/~1payouts/post", default: "unresolved")
        Question.new(
          code: code,
          subject: subject,
          prompt: "Which currency unit does the provider expect?",
          options: [
            ["minor", "multiplied by 100"],
            ["major", "sent unchanged"],
            ["unresolved", "strict compilation keeps refusing"]
          ],
          default: default,
          pointer: pointer
        )
      end
    end
  end
end
