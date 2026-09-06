# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Decisions
    class LockfileTest < Minitest::Test
      include DecisionsFixture

      DIGEST = "415f50ee36fb331dfab49ceed0e8ed3b0ebe16053d7e00dbabd32282f4396551"
      OTHER_DIGEST = "0000000000000000000000000000000000000000000000000000000000000000"

      def test_loading_a_missing_file_yields_an_empty_lockfile
        Dir.mktmpdir do |directory|
          lock = Lockfile.load(File.join(directory, "decisions.lock.yml"))

          assert_empty lock
          assert_nil lock.answer_for("whatever")
        end
      end

      def test_required_load_rejects_a_missing_file
        Dir.mktmpdir do |directory|
          path = File.join(directory, "decisions.lock.yml")

          error = assert_raises(Lockfile::Error) { Lockfile.load(path, required: true) }

          assert_includes error.message, "does not exist"
        end
      end

      def test_round_trip_is_byte_for_byte_stable
        lock = populated
        first = lock.to_yaml

        with_file(first) do |path|
          reloaded = Lockfile.load(path)

          assert_equal first, reloaded.to_yaml
          assert_equal lock.size, reloaded.size
          assert_equal "approved", reloaded.value_for(status_question.id)
        end
      end

      def test_source_digest_identifies_the_exact_bytes_that_were_parsed
        source = populated.to_yaml

        with_file(source) do |path|
          lock = Lockfile.load(path)

          assert_equal Digest::SHA256.hexdigest(source), lock.source_digest
        end
      end

      def test_written_file_records_the_specification_digest_and_no_timestamp
        yaml = populated.to_yaml

        assert_includes yaml, "version: 1"
        assert_includes yaml, "spec_sha256: \"#{DIGEST}\""
        assert_includes yaml, "code: \"STATUS-UNMAPPED-001\""
        assert_includes yaml, "pointer: \"#/components/schemas/DepositAttributes/properties/state\""
        refute_match(/\b20\d{2}-\d{2}-\d{2}/, yaml)
        refute_match(/generated_at|timestamp/i, yaml)
      end

      def test_answers_are_sorted_so_the_file_does_not_churn
        forward = Lockfile.empty(provider: "fintrail", spec: "fintrail.yaml", spec_digest: DIGEST)
          .merge({ status_question => "approved", money_question => "minor" })
        backward = Lockfile.empty(provider: "fintrail", spec: "fintrail.yaml", spec_digest: DIGEST)
          .merge({ money_question => "minor", status_question => "approved" })

        assert_equal forward.to_yaml, backward.to_yaml
      end

      def test_an_answer_given_for_another_specification_is_stale_not_applied
        lock = populated
        rotated = lock.merge({}, spec_digest: OTHER_DIGEST)

        answer = rotated.answer_for(status_question.id)

        refute_nil answer
        assert answer.stale?(OTHER_DIGEST)
        assert_nil rotated.value_for(status_question.id)
        assert_equal "approved", answer.value, "the stale value is kept for review, not discarded"
        assert rotated.stale?
        assert_equal 2, rotated.stale_answers.length
        assert_empty rotated.fresh_answers
      end

      def test_an_answer_without_a_recorded_digest_is_treated_as_stale
        yaml = <<~YAML
          version: 1
          provider: "fintrail"
          spec: "fintrail.yaml"
          spec_sha256: "#{DIGEST}"
          answers:
            "#{status_question.id}":
              code: "STATUS-UNMAPPED-001"
              subject: "status.authorized"
              value: "approved"
        YAML

        with_file(yaml) do |path|
          lock = Lockfile.load(path)

          assert lock.answer_for(status_question.id).stale?(DIGEST)
          assert_nil lock.value_for(status_question.id)
        end
      end

      def test_merge_replaces_a_value_and_keeps_the_others
        lock = populated.merge({ status_question => "rejected" })

        assert_equal "rejected", lock.value_for(status_question.id)
        assert_equal "minor", lock.value_for(money_question.id)
        assert_equal 2, lock.size
      end

      def test_merge_accepts_identifiers_hashes_and_answer_objects
        lock = Lockfile.empty(provider: "p", spec: "s.yaml", spec_digest: DIGEST)
          .merge({ status_question.id => "approved" })
          .merge({ money_question => { "value" => "major", "note" => "confirmed with the provider" } })
          .merge([Answer.new(question_id: "abcdef0123456789", value: "inbound", spec_digest: DIGEST)])

        assert_equal 3, lock.size
        assert_equal "approved", lock.value_for(status_question.id)
        assert_equal "confirmed with the provider", lock.answer_for(money_question.id).note
        assert_equal "inbound", lock.value_for("abcdef0123456789")
      end

      def test_a_hand_written_note_survives_a_rewrite
        with_file(populated.merge({ money_question => { "value" => "minor", "note" => "asked the provider" } }).to_yaml) do |path|
          reloaded = Lockfile.load(path)

          assert_includes reloaded.to_yaml, "note: \"asked the provider\""
        end
      end

      def test_quotes_scalars_so_pointers_and_numeric_statuses_survive
        numeric = DecisionsFixture.question(code: "STATUS-UNMAPPED-001", subject: "status.2", options: [%w[approved a]], default: "approved")
        lock = Lockfile.empty(provider: "p", spec: "s.yaml", spec_digest: DIGEST).merge({ numeric => "approved" })

        with_file(lock.to_yaml) do |path|
          reloaded = Lockfile.load(path)

          assert_equal "status.2", reloaded.answer_for(numeric.id).subject
          assert_equal "#/paths/~1payouts/post", reloaded.answer_for(numeric.id).pointer
        end
      end

      def test_rejects_a_corrupt_or_unsupported_lockfile
        with_file("version: 99\nanswers: {}\n") do |path|
          assert_raises(Lockfile::Error) { Lockfile.load(path) }
        end
        with_file("- not\n- a mapping\n") do |path|
          assert_raises(Lockfile::Error) { Lockfile.load(path) }
        end
        with_file("version: 1\nanswers:\n  x: 3\n") do |path|
          assert_raises(Lockfile::Error) { Lockfile.load(path) }
        end
      end

      def test_write_creates_the_file_and_returns_its_path
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "nested", "decisions.lock.yml")

          assert_equal destination, populated.write(destination)
          assert_equal populated.to_yaml, File.binread(destination)
        end
      end

      def test_write_preserves_existing_permissions
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "decisions.lock.yml")
          File.binwrite(destination, "old\n")
          File.chmod(0o640, destination)

          populated.write(destination)

          assert_equal 0o640, File.stat(destination).mode & 0o777
        end
      end

      def test_failed_atomic_publish_keeps_the_previous_bytes
        Dir.mktmpdir do |directory|
          destination = File.join(directory, "decisions.lock.yml")
          File.binwrite(destination, "old-lock\n")
          writer = AtomicFile::Writer.new(rename: ->(*) { raise Errno::EIO, "injected rename failure" })

          assert_raises(Errno::EIO) { writer.write(destination, populated.to_yaml) }

          assert_equal "old-lock\n", File.binread(destination)
          assert_equal ["decisions.lock.yml"], Dir.children(directory)
        end
      end

      private

      def populated
        Lockfile.empty(provider: "fintrail", spec: "fintrail.yaml", spec_digest: DIGEST)
          .merge({ status_question => "approved", money_question => "minor" })
      end

      def status_question
        @status_question ||= DecisionsFixture.question(
          code: "STATUS-UNMAPPED-001",
          subject: "status.authorized",
          options: [%w[in_progress a], %w[approved b], %w[rejected c]],
          default: "in_progress",
          pointer: "#/components/schemas/DepositAttributes/properties/state"
        )
      end

      def money_question
        @money_question ||= DecisionsFixture.question(code: "MONEY-UNIT-UNRESOLVED", subject: "money.unit.amount")
      end

      def with_file(contents)
        Dir.mktmpdir do |directory|
          path = File.join(directory, "decisions.lock.yml")
          File.binwrite(path, contents)
          yield path
        end
      end
    end
  end
end
