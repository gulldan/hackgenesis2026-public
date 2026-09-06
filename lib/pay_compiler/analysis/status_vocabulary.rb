# frozen_string_literal: true

require_relative "indifferent"

module PayCompiler
  module Analysis
    # The one place that decides what a provider's status word means, and where
    # a provider's status words can be read from when the schema declares no
    # enum. Both readings start from +canonical+, so `PAID_OUT`, `paid-out`,
    # `paidOut` and `Paid Out` are one status rather than four.
    #
    # The dictionary is deliberately asymmetric. +APPROVED+ is the only verdict
    # that releases money, so it holds nothing that can be read two ways; the
    # token rules can only ever produce +in_progress+, where being early costs a
    # poll. A word the dictionary does not recognise is not guessed here at all:
    # it stays nil, becomes STATUS-UNMAPPED-001, and the resolver settles it as
    # a stated, overridable assumption instead of a silent mapping.
    module StatusVocabulary
      # Non final: polling and callbacks keep running, no money moves either
      # way. Words that merely sound final belong here rather than in one of the
      # other two groups.
      IN_PROGRESS = %w[
        pending processing process in_progress inprogress created new initiated initiating
        queued scheduled submitted submitting received receiving reviewing in_review under_review
        awaiting waiting open on_hold held ready active started starting
        in_transit in_flight draft saved accepted acknowledged advancing sending
        waiting_for_capture action_required payer_action_required user_action_required
        redirect_shopper challenge_shopper present_to_shopper identify_shopper
        incoming_payment_waiting funds_converted unclaimed idle validating not_started
      ].freeze

      # Final success: the platform treats the operation as paid and stops
      # polling. Every word here has exactly one reading in a payment lifecycle.
      APPROVED = %w[
        completed complete succeeded success successful paid paid_out payout_paid
        captured settled confirmed done executed finished processed credited
        delivered sent outgoing_payment_sent funds_sent approved performed
      ].freeze

      # Final failure: the platform releases the hold and stops polling. No
      # money reaches anyone on this verdict, which is why a final-but-blunt
      # word is safer here than in +APPROVED+ - but still less safe than
      # +IN_PROGRESS+, so anything that could be a hold rather than an ending
      # stays out.
      REJECTED = %w[
        failed failure error errored declined refused rejected denied
        cancelled canceled cancelled_by_operator canceled_by_operator cancelled_by_user canceled_by_user
        voided void expired returned revoked aborted abandoned dropped
        deactivated stopped timed_out customer_approval_denied
      ].freeze

      # A word carrying one of these tokens is non final whatever surrounds it.
      # Stripe spells a dozen states `requires_*`, Increase two dozen
      # `pending_*`, and Adyen writes the same idea backwards as
      # `capturePending`. All of them mean one thing to the platform: keep
      # polling. These rules only ever produce +in_progress+.
      NON_FINAL_TOKENS = %w[pending awaiting requires waiting].freeze

      # Words a payment team reads two ways: `authorized` is funds held but not
      # captured; refunds, chargebacks, reversals and disputes belong to a
      # lifecycle that runs after approval; `blocked`, `booked` and `closed` are
      # a hold in one API and an ending in another. The hand-written labels in
      # docs/specs/labels call a confident answer here a defect, so these stay
      # open questions with no assumption attached.
      AMBIGUOUS_TOKENS = %w[
        authorized authorised blocked booked closed refund refunded refunding reversed reversal
        chargeback chargebacks dispute disputed partially part
      ].freeze

      # Prose that enumerates a vocabulary the schema never declared:
      # "Possible values: a, b, c", "one of: a, b, c", "Can be `a`, `b` or `c`".
      # Only the run of separated identifiers directly after the marker is read;
      # a phrase with spaces in it is a sentence, not a status.
      DESCRIPTION_ENUMERATION = /
        (?:possible\ values?|allowed\ values?|valid\ values?|one\ of|can\ be|either)
        \s*[:\-]?\s*
        ((?:`?[A-Za-z][\w-]*`?\s*(?:,|;|\/|\ or\ |\ and\ )\s*)+`?[A-Za-z][\w-]*`?)
      /ix

      class << self
        # camelCase, snake_case, SCREAMING_CASE, kebab-case and "Card Verified"
        # are five spellings of one word. Everything that compares, looks up or
        # de-duplicates a provider status goes through here first.
        def canonical(value)
          value.to_s
               .gsub(/([a-z\d])([A-Z])/, '\1_\2')
               .downcase
               .split(/[^a-z\d]+/)
               .reject(&:empty?)
               .join("_")
        end

        # The platform state for a provider word, or nil when the dictionary
        # does not recognise it.
        def classify(value)
          word = canonical(value)
          return nil if word.empty?
          return "in_progress" if IN_PROGRESS.include?(word)
          return "approved" if APPROVED.include?(word)
          return "rejected" if REJECTED.include?(word)
          return "in_progress" if (word.split("_") & NON_FINAL_TOKENS).any?

          nil
        end

        # True for a word the compiler must ask about rather than assume.
        def ambiguous?(value)
          word = canonical(value)
          (word.split("_") & AMBIGUOUS_TOKENS).any? || word.include?("charged_back") || word.include?("chargeback")
        end

        # Provider status words a schema carries without declaring an enum. This
        # is evidence, not a contract: the values let the compiler say what it
        # read, and the generated service still answers `provider.unknown_status`
        # for anything outside them.
        def recover(schema)
          return [] unless schema.is_a?(Hash)

          (extension_values(schema) + example_values(schema) + description_values(schema))
            .map(&:to_s).map(&:strip).reject(&:empty?).uniq
        end

        private

        # `x-enum`, `x-enumNames`, `x-enum-varnames`, `x-enumValues` - the
        # extension every generator invented because OpenAPI has no place for a
        # documented vocabulary beside a free-form string.
        def extension_values(schema)
          schema.filter_map do |key, value|
            next unless key.to_s.match?(/\Ax-enum/i)

            case value
            when Array then value.map { |entry| entry.is_a?(Hash) ? (entry["value"] || entry[:value]) : entry }
            when Hash then value.keys
            end
          end.flatten.compact
        end

        def example_values(schema)
          examples = [Indifferent.read(schema, "example")]
          case (raw = Indifferent.read(schema, "examples"))
          when Array then examples.concat(raw)
          when Hash then examples.concat(raw.values.map { |entry| entry.is_a?(Hash) ? Indifferent.read(entry, "value") : entry })
          end
          examples.select { |value| value.is_a?(String) || value.is_a?(Symbol) }
        end

        def description_values(schema)
          match = Indifferent.read(schema, "description").to_s.match(DESCRIPTION_ENUMERATION)
          return [] unless match

          match[1].split(%r{,|;|/|\bor\b|\band\b}).map { |word| word.strip.delete("`").strip }
                  .reject { |word| word.empty? || word.include?(" ") }
        end
      end
    end
  end
end
