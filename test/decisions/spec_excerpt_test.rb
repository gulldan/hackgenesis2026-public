# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Decisions
    class SpecExcerptTest < Minitest::Test
      include DecisionsFixture

      def test_a_question_pointer_renders_the_specification_lines_it_came_from
        path = DecisionsFixture.spec_path(:fintrail)
        question = questions_for(:fintrail).find { |candidate| candidate.code == "STATUS-UNMAPPED-001" }
        fragment = SpecExcerpt.new(path).call(question.pointer)

        refute_nil fragment, "the source map records a span for #{question.pointer}"
        assert_match(/\A#{Regexp.escape(path)}:\d+\z/, fragment.location)
        assert fragment.lines.any? { |line| line.start_with?(">") }, "the span itself must be marked"
        # The status the question is about is in the enum the excerpt shows.
        assert_includes fragment.lines.join("\n"), question.subject.split(".").last
      end

      def test_a_missing_pointer_or_an_unreadable_specification_is_not_an_error
        assert_nil SpecExcerpt.new(DecisionsFixture.spec_path(:fintrail)).call(nil)
        assert_nil SpecExcerpt.new("/nonexistent/provider.yaml").call("#/paths")
      end

      def test_a_long_span_is_truncated_instead_of_filling_the_terminal
        fragment = SpecExcerpt.new(DecisionsFixture.spec_path(:fintrail)).call("#/paths/~1deposits/post")

        refute_nil fragment
        focused = fragment.lines.count { |line| line.start_with?(">") }
        assert_operator focused, :<=, SpecExcerpt::MAX_FOCUS_LINES
        assert_includes fragment.lines.last, "more line(s) through"
      end
    end
  end
end
