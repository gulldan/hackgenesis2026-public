# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Analysis
    class StatusVocabularyTest < Minitest::Test
      def test_one_status_written_five_ways_is_one_status
        spellings = ["PAID_OUT", "paid_out", "paid-out", "paidOut", "Paid Out"]

        assert_equal ["paid_out"], spellings.map { |value| StatusVocabulary.canonical(value) }.uniq
        assert_equal ["approved"], spellings.map { |value| StatusVocabulary.classify(value) }.uniq
      end

      def test_the_dictionary_reads_the_vocabularies_the_corpus_actually_uses
        {
          "in_progress" => %w[
            PENDING processing SCHEDULED requires_payment_method requires_capture RedirectShopper
            in_transit incoming_payment_waiting waiting_for_capture pending_customer_approval
            capturePending PENDING_APPROVAL ready open received
          ],
          "approved" => %w[
            SUCCESSFUL successful COMPLETED succeeded paid PAID_OUT captured settled confirmed
            executed outgoing_payment_sent performed credited
          ],
          "rejected" => %w[
            FAILED Refused CANCELLED canceled DECLINED voided EXPIRED customer_approval_denied
            deactivated timed_out
          ]
        }.each do |target, words|
          words.each { |word| assert_equal target, StatusVocabulary.classify(word), word }
        end
      end

      # Every one of these names a different lifecycle, a hold whose ending the
      # document does not state, or a business decision. Reading them here would
      # decide whether a merchant was paid, so they stay questions and the
      # resolver settles them as a stated assumption instead.
      def test_words_that_would_decide_a_payment_on_a_guess_are_not_read
        %w[
          authorized authorised booked closed blocked refunded partially_refunded
          chargeback charged_back reversed captureReversed disputed unknown undefined
          part_captured partially_captured inactive archived SENT_FOR_REVISION
        ].each { |word| assert_nil StatusVocabulary.classify(word), word }
      end

      def test_a_non_final_token_anywhere_in_the_word_keeps_the_operation_running
        %w[pending_batch_completing chargebackPending awaiting_funds requires_action waiting_for_pin]
          .each { |word| assert_equal "in_progress", StatusVocabulary.classify(word), word }
      end

      def test_recovers_a_vocabulary_from_an_x_enum_extension
        assert_equal(
          %w[pending settled],
          StatusVocabulary.recover({ "type" => "string", "x-enumValues" => %w[pending settled] })
        )
        assert_equal(
          %w[pending settled],
          StatusVocabulary.recover({ "x-enum" => [{ "value" => "pending" }, { "value" => "settled" }] })
        )
      end

      def test_recovers_a_vocabulary_from_examples
        assert_equal ["succeeded"], StatusVocabulary.recover({ "example" => "succeeded" })
        assert_equal(
          %w[queued settled],
          StatusVocabulary.recover({ "examples" => { "a" => { "value" => "queued" }, "b" => { "value" => "settled" } } })
        )
      end

      def test_recovers_a_vocabulary_from_a_described_enumeration
        assert_equal(
          %w[pending processing completed failed],
          StatusVocabulary.recover({ "description" => "Possible values: pending, processing, completed or failed." })
        )
        assert_equal(
          %w[open paid],
          StatusVocabulary.recover({ "description" => "The payment state, one of: `open`, `paid`." })
        )
      end

      def test_prose_that_only_looks_like_an_enumeration_yields_nothing
        assert_empty StatusVocabulary.recover({ "description" => "The current state of the payment." })
        assert_empty StatusVocabulary.recover({ "description" => "Can be set by the merchant at any time." })
        assert_empty StatusVocabulary.recover({ "type" => "string" })
      end
    end
  end
end
