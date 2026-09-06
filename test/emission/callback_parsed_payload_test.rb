# frozen_string_literal: true

require "psych"
require_relative "test_helper"

module PayCompiler
  module Emission
    # The case owner states the platform contract: `process_callback` receives
    # already parsed JSON inside `payload`, and a final status is applied through
    # the platform's approve/reject helpers. The target profile records both
    # facts, so the generated service processes a parsed delivery, verifies the
    # signature whenever the raw bytes are supplied, and lets an operator record
    # the refusing answer instead.
    class CallbackParsedPayloadTest < Minitest::Test
      ROOT = File.expand_path("../..", __dir__)
      SPEC = File.join(ROOT, "docs/specs/novapay.v1.1.yaml")
      PROFILE_PATH = File.join(ROOT, "profiles/space_payments.v1.yml")
      SECRET_ENV = "NOVAPAY_CALLBACK_SECRET"
      SIGNATURE_HEADER = "X-NovaPay-Signature"
      SUBJECT = "webhook.unverified_callback.payoutWebhook"
      BODY = {
        "event" => "payout.completed",
        "payout_id" => "np_7f3a9b2c",
        "external_id" => "op_abc123",
        "status" => "completed"
      }.freeze
      FAILED_BODY = {
        "event" => "payout.failed",
        "payout_id" => "np_7f3a9b2c",
        "external_id" => "op_abc123",
        "status" => "failed",
        "error" => { "code" => "recipient_not_found", "message" => "Recipient account not found" }
      }.freeze

      def test_a_parsed_json_callback_is_applied_through_the_platform_approve_helper
        with_generated_service do |service|
          result = service.process_callback(BODY.dup)

          refute_predicate result, :failed?, result.inspect
          assert_equal "approved", result.data[:status]
          assert_equal [{ event: "approved", provider_operation_id: "np_7f3a9b2c" }], service.journal
        end
      end

      def test_a_rejection_hands_the_provider_error_code_to_the_reject_helper
        with_generated_service do |service|
          result = service.process_callback(FAILED_BODY.dup)

          refute_predicate result, :failed?, result.inspect
          assert_equal(
            [{ event: "rejected", provider_operation_id: "np_7f3a9b2c", reason: "recipient_not_found" }],
            service.journal
          )
        end
      end

      def test_an_enveloped_callback_still_verifies
        with_generated_service do |service|
          result = service.process_callback(envelope(BODY))

          refute_predicate result, :failed?, result.inspect
          assert_equal "approved", result.data[:status]
        end
      end

      def test_a_tampered_body_is_still_rejected
        with_generated_service do |service|
          delivery = envelope(BODY)
          delivery[:raw_body] = JSON.generate(BODY.merge("payout_id" => "np_other"))
          result = service.process_callback(delivery)

          assert_predicate result, :failed?
          assert_equal "unauthorized", result.status.to_s
          assert_equal "provider.callback_signature_invalid", result.message
          assert_empty service.journal
        end
      end

      def test_a_missing_signature_is_still_rejected
        with_generated_service do |service|
          delivery = envelope(BODY)
          delivery[:headers] = {}
          result = service.process_callback(delivery)

          assert_predicate result, :failed?
          assert_equal "unauthorized", result.status.to_s
          assert_equal "provider.callback_signature_missing", result.message
        end
      end

      # A signature header handed over without the bytes it signed is checked
      # against the canonical re-serialization: a forgery never passes.
      def test_a_forged_signature_beside_a_parsed_body_is_rejected
        with_generated_service do |service|
          result = service.process_callback("body" => BODY.dup, "headers" => { SIGNATURE_HEADER => "0" * 64 })

          assert_predicate result, :failed?
          assert_equal "provider.callback_signature_invalid", result.message
          assert_empty service.journal
        end
      end

      def test_a_signature_over_the_canonical_body_beside_a_parsed_body_verifies
        with_generated_service do |service|
          signature = OpenSSL::HMAC.hexdigest("SHA256", ENV.fetch(SECRET_ENV), JSON.generate(BODY))
          result = service.process_callback("body" => BODY.dup, "headers" => { SIGNATURE_HEADER => signature })

          refute_predicate result, :failed?, result.inspect
          assert_equal "approved", result.data[:status]
        end
      end

      # The refusing answer is the existing overrides mechanism, not a flag: an
      # operator records it, and the recorded answer is what changes the code.
      def test_a_recorded_decision_lets_an_operator_refuse_a_parsed_callback
        with_generated_service(unverified_callback: "reject") do |service|
          result = service.process_callback(BODY.dup)

          assert_predicate result, :failed?
          assert_equal "unauthorized", result.status.to_s
          assert_equal "provider.callback_raw_body_missing", result.message
          codes = @compiled.diagnostics.map(&:code)
          refute_includes codes, "DECISION-UNSUPPORTED-001"
          assert_includes codes, "DECISION-APPLIED-001"
          assert_includes codes, "SEC-WEBHOOK-001",
            "answering the envelope question erased the signature finding"
        end
      end

      def test_the_default_is_reported_as_an_assumption_and_named_in_the_integration_guide
        compiled = compile
        assumed = compiled.diagnostics.select { |item| item.code == "DECISION-ASSUMED-001" }

        assert_includes assumed.map { |item| item.details[:subject] }, SUBJECT
        assumption = assumed.find { |item| item.details[:subject] == SUBJECT }
        assert_equal "accept", assumption.details[:value]
        assert_includes assumption.message, "already-parsed JSON body"

        guide = DocumentationRenderer.new(Context.new(compiled.compilation, strict_mir: true)).render
        assert_includes guide, "callback_envelope.delivery: parsed_json"
        assert_includes guide, "raw_body"
        assert_includes guide, "`approve_operation(provider_operation_id)`"
        assert_includes guide, "`reject_operation(provider_operation_id, reason)`"
      end

      private

      def envelope(body)
        raw_body = JSON.generate(body)
        {
          raw_body: raw_body,
          body: body,
          headers: { SIGNATURE_HEADER => OpenSSL::HMAC.hexdigest("SHA256", ENV.fetch(SECRET_ENV), raw_body) }
        }
      end

      def compile(unverified_callback: nil)
        profile = Domain::TargetProfile.load(PROFILE_PATH)
        lock_path = nil
        if unverified_callback
          lock_path = File.join(@directory, "decisions.lock.yml")
          File.binwrite(lock_path, lock_document(unverified_callback))
        end
        result = Application::CompileSpecification.new.call(
          spec_path: SPEC, provider_name: "novapay", profile: profile, lock_path: lock_path
        )
        raise "novapay failed to compile: #{result.diagnostics.join("\n")}" unless result.compilation

        @compiled = result
      end

      def lock_document(value)
        pointer = "#/paths/~1webhooks~1payout/post"
        id = Decisions::Question.identify("SEC-CALLBACK-ENVELOPE-001", pointer, SUBJECT)
        digest = Digest::SHA256.file(SPEC).hexdigest
        <<~YAML
          version: 1
          provider: "novapay"
          spec: "novapay.v1.1.yaml"
          spec_sha256: "#{digest}"
          answers:
            "#{id}":
              code: "SEC-CALLBACK-ENVELOPE-001"
              subject: "#{SUBJECT}"
              pointer: "#{pointer}"
              value: "#{value}"
              spec_sha256: "#{digest}"
        YAML
      end

      def with_generated_service(unverified_callback: nil)
        Dir.mktmpdir("paycompiler-parsed-callback") do |directory|
          @directory = directory
          context = Context.new(compile(unverified_callback: unverified_callback).compilation, strict_mir: true)
          service_path = File.join(directory, context.service_filename)
          File.write(service_path, RubyServiceRenderer.new(context).render.content)
          File.write(File.join(directory, "platform_contract.rb"), Conformance::HarnessRenderer.new(context).render)
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
          load File.join(directory, "platform_contract.rb")
          load service_path
          ENV[SECRET_ENV] = "callback-test-secret"
          yield Provider.const_get("#{context.provider_class}Service").new
        ensure
          ENV.delete(SECRET_ENV)
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
        end
      end
    end
  end
end
