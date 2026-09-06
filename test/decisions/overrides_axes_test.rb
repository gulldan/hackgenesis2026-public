# frozen_string_literal: true

require "fileutils"
require_relative "test_helper"

module PayCompiler
  module Decisions
    # The overrides file is the only place a human answers a question the
    # specification leaves open, so the axes it exposes are part of the
    # compiler's contract: amount_unit, required_if and signature_encoding all
    # have to exist as questions, be named recognisably, and change what the
    # generated integration does.
    class OverridesAxesTest < Minitest::Test
      include DecisionsFixture

      def test_the_documented_axes_all_exist_as_questions
        subjects = {
          "amount_unit" => questions_for(:vague).map(&:subject),
          "required_if" => questions_for(:novapay).map(&:subject),
          "signature_encoding" => unresolved_signature_questions.map(&:subject)
        }

        assert_includes subjects.fetch("amount_unit"), "money.unit.amount"
        assert_includes subjects.fetch("required_if"), "field.required_if.Recipient.bank_code"
        assert_includes subjects.fetch("signature_encoding"), "webhook.signature_encoding.payoutWebhook"
      end

      def test_every_question_carries_a_recognisable_axis_name
        expected = {
          "money.unit.amount" => "amount_unit",
          "field.required_if.Recipient.bank_code" => "required_if",
          "webhook.signature_encoding.payoutWebhook" => "signature_encoding",
          "webhook.signature_material.payoutWebhook" => "signature_material",
          "status.authorized" => "status_mapping",
          "direction.payoutWebhook" => "direction"
        }
        seen = (questions_for(:novapay) + questions_for(:vague) + questions_for(:fintrail) +
          unresolved_signature_questions).to_h { |question| [question.subject, question.axis] }

        expected.each do |subject, axis|
          assert_equal axis, seen.fetch(subject, nil) || Question.new(
            code: "X-001", subject: subject, prompt: "?", options: %w[a], default: "a"
          ).axis, subject
        end
      end

      # required_if: a field the specification only describes as conditional.
      # The rule is in the description, at the pointer the question carries, so
      # the compiler enforces what it read - out loud, on the record, and
      # replaced by any recorded answer. Dropping it instead would send a payout
      # without a field the specification says the provider needs, and nothing
      # downstream would notice.
      def test_a_documented_conditional_requirement_is_assumed_and_says_why
        question = questions_for(:novapay).find { |item| item.subject == "field.required_if.Recipient.bank_code" }

        refute_nil question, questions_for(:novapay).map(&:subject).inspect
        assert_equal "TYPE-DISCRIM-001", question.code
        assert_equal "#/components/schemas/Recipient/properties/bank_code", question.pointer
        assert_equal %w[documented always never unresolved], question.values
        assert_equal "unresolved", question.default, "the assumption must not masquerade as a declared default"
        assert question.assumed?, "a rule read from the description with a pointer is enforced, not dropped"
        assert_equal "documented", question.assumption.value
        assert_match(/type=sbp/, question.assumption.rationale)
        assert question.blocking?, "a rule the service could enforce and does not blocks the release"
        assert_match(/type=sbp/, question.prompt)
      end

      def test_answering_required_if_compiles_the_rule_into_the_mappings
        compilation = compile(:novapay)
        resolver = Resolver.new(compilation)
        question = resolver.questions.find { |item| item.subject == "field.required_if.Recipient.bank_code" }
        resolution = resolver.apply(resolver.lockfile_with({ question => "documented" }))

        rule = resolution.resolved_conditional_requirements.find do |entry|
          entry["subject"] == "field.required_if.Recipient.bank_code"
        end

        assert_equal "documented", rule.fetch("rule")
        assert_equal "recorded", rule.fetch("decision")
        assert_equal "recipient", rule.fetch("path")
        assert_equal "type", rule.fetch("tag")
        assert_equal ["sbp"], rule.fetch("variants")
      end

      # A documented rule reaches the generated service even with no lock at
      # all, marked as the compiler's own reading rather than an operator's.
      def test_an_unanswered_documented_requirement_is_enforced_as_an_assumption
        resolution = Resolver.new(compile(:novapay)).apply(Lockfile.empty)
        rule = resolution.resolved_conditional_requirements.find do |entry|
          entry["subject"] == "field.required_if.Recipient.bank_code"
        end

        assert_equal "documented", rule.fetch("rule")
        assert_equal "assumed", rule.fetch("decision")
        assert_equal "documented", resolution.assumptions.fetch("field.required_if.Recipient.bank_code")
        assert_empty resolution.blocking, "an assumed rule is settled, not outstanding"
      end

      # The union the provider wrote straight into the create body, with the
      # field it governs one object further down. It is the same rule as
      # NovaPay's and it is read the same way: the tag at the body root, the
      # field at `beneficiary.doc_number`, the variant taken from the field's
      # own prose.
      def test_a_conditional_requirement_nested_in_the_request_body_is_enforced
        rule = Resolver.new(compile(:steppepay)).conditional_requirements.first

        refute_nil rule
        assert_equal "beneficiary.doc_number", rule.fetch("field")
        assert_equal "currency", rule.fetch("tag")
        assert_equal ["UZS"], rule.fetch("variants")
        assert_equal "", rule.fetch("path"), "the request body itself is the union"
        assert_equal(
          "#/paths/~1transfers/post/requestBody/properties/beneficiary/properties/doc_number",
          rule.fetch("pointer")
        )
      end

      # A broad API catalog can describe conditional bodies for operations the
      # generated service never calls. Such a component is outside the selected
      # create contract and cannot block that integration.
      def test_a_conditional_requirement_outside_the_create_body_is_ignored
        result = compile_with_unreachable_union
        diagnostic = result.diagnostics.find do |item|
          item.code == "TYPE-DISCRIM-001" && item.pointer.to_s.include?("Ledger")
        end

        assert_nil diagnostic, result.diagnostics.map(&:code).inspect
        questions = Resolver.new(result.compilation).questions.select do |item|
          item.subject == "field.required_if.Ledger.counterparty"
        end
        assert_empty questions
      end

      # signature_encoding: the one place the compiler answers for itself, and
      # only because HMAC-SHA256 without a stated encoding has one conventional
      # reading. It is recorded, reported, and replaced by any lock answer.
      def test_hmac_without_a_stated_encoding_assumes_hex_and_says_so
        question = unresolved_signature_questions.find { |item| item.subject.include?("signature_encoding") }

        assert question.assumed?, "HMAC-SHA256 with no stated encoding must not stay unresolved in silence"
        assert_equal "hex_lower", question.assumption.value
        assert_match(/HMAC-SHA256/, question.assumption.rationale)
        assert_equal "unresolved", question.default, "the assumption must not masquerade as a declared default"
      end

      # End to end: compiling a specification that names HMAC-SHA256 and no
      # encoding lands hex in the mappings and says so through the diagnostic
      # channel, in the same run.
      def test_the_assumed_encoding_reaches_the_compilation_and_is_reported
        compilation = silent_encoding_compilation

        assert_equal "hex_lower", compilation.mappings.dig(:webhook, :signature_encoding)
        assert_equal "raw_body", compilation.mappings.dig(:webhook, :signature_material)

        reported = compilation.diagnostics.select { |diagnostic| diagnostic.code == "DECISION-ASSUMED-001" }
        encoding = reported.find { |diagnostic| diagnostic.message.include?("signature_encoding") }
        refute_nil encoding, compilation.diagnostics.map(&:code).inspect
        assert_equal :info, encoding.severity
        assert_match(/hex_lower/, encoding.message)
        assert_match(/decisions\.lock\.yml/, encoding.details.fetch(:override))
        assert_equal "signature_encoding", encoding.details.fetch(:axis)

        recorded = compilation.metadata.dig(:decision_resolution, "assumptions")
        assert_includes recorded.map { |entry| entry.fetch("subject") }, "webhook.signature_encoding.payoutWebhook"
      end

      def test_a_recorded_answer_replaces_the_assumed_encoding
        compilation = unresolved_signature_compilation
        resolver = Resolver.new(compilation)
        question = resolver.questions.find { |item| item.subject.include?("signature_encoding") }
        overridden = resolver.apply(resolver.lockfile_with({ question => "base64" }))

        assert_empty overridden.assumptions.select { |subject, _value| subject.include?("signature_encoding") }
        assert_equal "base64", overridden.apply_to_mappings(compilation.mappings).dig(:webhook, :signature_encoding)
        assert_equal "hex_lower", resolver.apply(Lockfile.empty).apply_to_mappings(compilation.mappings)
          .dig(:webhook, :signature_encoding)
      end

      # An assumption is a decision, so a run that takes it must not also report
      # the question as unanswered: the two together would be a contradiction.
      def test_an_assumed_question_is_no_longer_unanswered
        resolution = Resolver.new(unresolved_signature_compilation).apply(Lockfile.empty)

        assert_empty resolution.unanswered.select { |question| question.subject.include?("signature_encoding") }
        refute_empty resolution.assumed
      end

      def test_a_question_may_not_assume_a_value_it_does_not_offer
        assert_raises(ArgumentError) do
          Question.new(
            code: "X-001", subject: "money.unit.amount", prompt: "?",
            options: [%w[minor scales], %w[unresolved open]], default: "unresolved",
            assumption: { value: "major", rationale: "not an option" }
          )
        end
        assert_raises(ArgumentError) do
          Question.new(
            code: "X-001", subject: "money.unit.amount", prompt: "?",
            options: [%w[minor scales], %w[unresolved open]], default: "unresolved",
            assumption: { value: "unresolved", rationale: "resolves nothing" }
          )
        end
      end

      # The lock file is a mechanism: it documents the axes it accepts and it
      # names no provider.
      def test_the_lock_file_documents_the_axes_without_naming_a_provider
        header = Lockfile.empty.to_yaml

        %w[amount_unit required_if signature_encoding signature_algorithm signature_material
           status_mapping direction].each do |axis|
          assert_includes header, axis
        end
        refute_match(/novapay|steppepay|certgate|fintrail/i, header)
      end

      private

      # A documented conditional requirement on a schema the selected create
      # request body never carries.
      UNREACHABLE_UNION = {
        "type" => "object",
        "properties" => {
          "entry_type" => { "type" => "string", "enum" => %w[debit credit] },
          "counterparty" => { "type" => "string", "description" => "Required when entry_type is credit" }
        }
      }.freeze

      def compile_with_unreachable_union
        document = Psych.safe_load_file(DecisionsFixture.spec_path(:steppepay))
        document.dig("components", "schemas")["Ledger"] = UNREACHABLE_UNION
        @unreachable_directory = Dir.mktmpdir("paycompiler-unreachable-union-")
        path = File.join(@unreachable_directory, "unreachable_union.yaml")
        File.write(path, Psych.dump(document))

        Application::CompileSpecification.new.call(
          spec_path: path,
          provider_name: "steppepay",
          profile: TargetProfileFixture.for_currency("KZT"),
          optimize: false
        )
      end

      # The shipped specification states "lowercase hexadecimal" outright, which
      # is exactly the case that must NOT be assumed. This fixture removes the
      # encoding and the signed-material wording and leaves the algorithm, which
      # is the case the canon covers.
      SILENT_ENCODING = {
        /[Ll]owercase hexadecimal\s+/ => "",
        / от точных байтов тела HTTP-запроса/ => ""
      }.freeze

      # The compiler settles the axis during compilation, so the question that
      # produced the assumption is only visible before the decision is applied.
      # This rewinds the two webhook mappings to the state the analyzer left.
      def unresolved_signature_compilation
        @unresolved_signature_compilation ||= begin
          compilation = silent_encoding_compilation
          webhook = compilation.mappings.fetch(:webhook).merge(
            signature_encoding: "unresolved", signature_material: "unresolved"
          )
          compilation.with(mappings: compilation.mappings.merge(webhook: webhook))
        end
      end

      def silent_encoding_compilation
        @silent_encoding_compilation ||= begin
          original = File.read(DecisionsFixture.spec_path(:novapay))
          scrubbed = SILENT_ENCODING.reduce(original) do |text, (pattern, replacement)|
            rewritten = text.gsub(pattern, replacement)
            refute_equal text, rewritten, "fixture no longer matches #{pattern.inspect}"
            rewritten
          end
          refute_match(/hexadecimal/i, scrubbed)
          assert_match(/HMAC-SHA256/, scrubbed)

          @scrubbed_directory = Dir.mktmpdir("paycompiler-silent-encoding-")
          path = File.join(@scrubbed_directory, "silent_encoding.yaml")
          File.write(path, scrubbed)
          result = Application::CompileSpecification.new.call(
            spec_path: path,
            provider_name: "novapay",
            profile: TargetProfileFixture.for_currency("RUB"),
            optimize: false
          )
          refute_nil result.compilation, result.diagnostics.join("\n")
          result.compilation
        end
      end

      def teardown
        [@scrubbed_directory, @unreachable_directory].compact.each { |path| FileUtils.remove_entry(path) }
      end

      def unresolved_signature_questions
        Resolver.new(unresolved_signature_compilation).questions.select do |question|
          question.subject.start_with?("webhook.signature_")
        end
      end
    end
  end
end
