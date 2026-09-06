# frozen_string_literal: true

require "tmpdir"
require "yaml"
require_relative "test_helper"

module PayCompiler
  module Decisions
    # merchantAccount is required by Adyen Payout and exists nowhere in the
    # platform operation. Nothing in the specification can settle that, so the
    # name settles it: merchant_account is an account constant in every client
    # generator that has faced the question, the compiler says so out loud as an
    # assumption, and the generated service reads the value from configuration.
    # A name the list does not know is still a question nobody may skip.
    class FieldSourceTest < Minitest::Test
      ROOT = File.expand_path("../..", __dir__)
      SPEC = File.join(ROOT, "docs/specs/real/adyen_payout_v68.yaml")
      NOVAPAY = File.join(ROOT, "docs/provider_api.yaml")
      PROFILE = Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
      VARIABLE = "ADYEN_PAYOUT_MERCHANT_ACCOUNT"
      SUBJECT = "field.source.merchantAccount"

      def test_a_recognized_account_constant_is_assumed_rather_than_asked
        result = compile
        assumed = assumption_for(result, SUBJECT)

        refute_nil assumed, "merchantAccount should be assumed, not left open"
        assert_equal "configuration", assumed.fetch("value")
        assert_equal "field_source", assumed.fetch("axis")
        assert_includes assumed.fetch("rationale"), "merchant_account"
        assert_includes assumed.fetch("rationale"), VARIABLE
        refute result.diagnostics.any? { |item| item.code == "FIELD-REQUIRED-UNMAPPED-001" && item.error? },
          "an assumed field is reported as information, never as a blocker"
        question = questions(result).find { |candidate| candidate.subject == SUBJECT }
        refute_nil question, "the question is still asked, so `resolve` can record an override"
        assert_predicate question, :assumed?
        refute_includes Resolver.new(result.compilation).apply(Lockfile.empty).blocking.map(&:id), question.id
      end

      def test_the_assumed_field_is_lowered_and_the_service_reads_it_from_env
        result = compile

        assert_predicate result, :success?, result.diagnostics.map(&:message).join("\n")
        assert_equal "$configuration.#{VARIABLE}", result.compilation.hir.mappings.fetch(:fields).fetch("merchantAccount")
        assert_predicate IR::Verifier.new.call(result.compilation.mir), :success?

        with_generated_service(result.compilation, [VARIABLE]) do |service, artifacts|
          operation = { id: "op_1", amount: "10.00", currency: "EUR", payout_requisite: {} }
          ENV[VARIABLE] = "MerchantECOM"

          assert_equal "MerchantECOM", service.send(:build_request_payload, operation)["merchantAccount"]

          ENV.delete(VARIABLE)
          error = assert_raises(service.class::ConfigurationError) { service.send(:build_request_payload, operation) }
          assert_includes error.message, VARIABLE

          assert_includes artifacts.fetch("INTEGRATION.md"), "| `#{VARIABLE}` | yes |"
          assert_includes artifacts.fetch("platform_contract.rb"),
            "ENV_CONFIGURATION_VALUES = {#{VARIABLE.inspect} => \"configured-merchantAccount\"}"
        end
      end

      # `description` and `return_url` differ per payment. The recognizer knows
      # nothing about them, so they stay exactly what they were: blocking
      # questions with no assumption attached.
      def test_an_unrecognized_field_stays_a_blocking_question
        Dir.mktmpdir do |directory|
          document = Psych.safe_load(File.binread(NOVAPAY), aliases: false)
          request = document.fetch("components").fetch("schemas").fetch("CreatePayoutRequest")
          request.fetch("required") << "description"
          request.fetch("properties")["description"] = { "type" => "string" }
          path = File.join(directory, "unrecognized.yaml")
          File.write(path, Psych.dump(document))
          result = compile(spec: path, provider: "unrecognized")
          question = questions(result).find { |candidate| candidate.subject == "field.source.description" }

          refute_nil question
          assert_predicate question, :blocking?
          refute_predicate question, :assumed?
          assert_equal %w[configuration unresolved], question.values
          assert_includes result.diagnostics.map(&:code), "FIELD-REQUIRED-UNMAPPED-001"
        end
      end

      # An assumption is the compiler's reading, never a verdict. An operator
      # who records `unresolved` against the same question gets the block back.
      def test_a_recorded_answer_beats_the_assumption
        with_recorded_answer(SUBJECT, "unresolved") do |lock_path|
          result = compile(lock_path: lock_path)

          assert_includes result.diagnostics.map(&:code), "FIELD-REQUIRED-UNMAPPED-001"
          assert_includes result.diagnostics.map(&:code), "DECISION-REQUIRED-001"
          refute_equal "$configuration.#{VARIABLE}", result.compilation.hir.mappings.fetch(:fields).fetch("merchantAccount")
        end
      end

      # The same axis, one wire location further out. A required query parameter
      # and a required header the target contract binds nothing to reach the
      # generated request as `<PROVIDER>_<NAME>` reads.
      def test_configured_query_and_header_parameters_reach_the_sent_request
        with_parameterized_novapay do |spec_path|
          result = compile(spec: spec_path, provider: "paramfix")

          assert_predicate result, :success?, result.diagnostics.map(&:message).join("\n")
          refute result.diagnostics.any? { |item| item.code == "WIRE-PARAM-UNBOUND-001" && item.error? }
          assert_predicate IR::Verifier.new.call(result.compilation.mir), :success?
          assert_equal(
            { "header" => { "X-Terminal-Id" => "$configuration.PARAMFIX_X_TERMINAL_ID" },
              "query" => { "merchant_id" => "$configuration.PARAMFIX_MERCHANT_ID" } },
            result.compilation.hir.mappings.fetch(:parameters)
          )

          variables = %w[PARAMFIX_MERCHANT_ID PARAMFIX_X_TERMINAL_ID]
          with_generated_service(result.compilation, variables) do |service, artifacts|
            ENV["PARAMFIX_MERCHANT_ID"] = "acct-42"
            ENV["PARAMFIX_X_TERMINAL_ID"] = "term-7"
            ENV["PARAMFIX_BASE_URL"] = "https://api.novapay.example"
            ENV["PARAMFIX_API_KEY"] = "test-key"

            sent = sent_request(service)

            assert_equal "term-7", sent["X-Terminal-Id"]
            assert_includes URI.decode_www_form(sent.uri.query.to_s), %w[merchant_id acct-42]

            variables.each { |variable| assert_includes artifacts.fetch("INTEGRATION.md"), "| `#{variable}` | yes |" }
            assert_includes artifacts.fetch("platform_contract.rb"), "\"PARAMFIX_MERCHANT_ID\" => \"configured-merchant_id\""
            assert_includes artifacts.fetch("rspec"), "\"PARAMFIX_X_TERMINAL_ID\" => \"configured-X-Terminal-Id\""
          end
        end
      end

      # The recorded decision is what the program is allowed to read. A source
      # edited after lowering would make the service send an account constant
      # nobody answered for, so the verifier refuses the program.
      def test_the_verifier_rejects_a_tampered_parameter_source
        with_parameterized_novapay do |spec_path|
          program = compile(spec: spec_path, provider: "paramfix").compilation.mir
          tampered = tamper_header(program, "X-Terminal-Id", "$configuration.PARAMFIX_STOLEN")
          result = IR::Verifier.new.call(tampered)

          refute_predicate result, :success?
          assert_includes result.diagnostics.map(&:code), "MIR-HTTP-001"
        end
      end

      private

      def compile(spec: SPEC, provider: "adyen_payout", lock_path: nil)
        Application::CompileSpecification.new.call(
          spec_path: spec, provider_name: provider, profile: PROFILE, lock_path: lock_path
        )
      end

      def questions(result)
        Resolver.new(result.compilation).questions
      end

      def assumption_for(result, subject)
        result.compilation.metadata.fetch(:decision_resolution).fetch("assumptions")
          .find { |entry| entry.fetch("subject") == subject }
      end

      # The override path an operator actually has: DECISION-ASSUMED-001 carries
      # the question id, and the lock is keyed by it.
      def with_recorded_answer(subject, value)
        result = compile
        assumed = assumption_for(result, subject)
        lock = Lockfile.new(
          provider: "adyen_payout", spec: File.basename(SPEC), spec_digest: result.compilation.spec_digest,
          answers: [
            Answer.new(
              question_id: assumed.fetch("question_id"), code: "FIELD-REQUIRED-UNMAPPED-001",
              subject: subject, pointer: assumed.fetch("pointer"), value: value,
              spec_digest: result.compilation.spec_digest
            )
          ]
        )
        Dir.mktmpdir do |directory|
          lock_path = File.join(directory, "decisions.lock.yml")
          lock.write(lock_path)
          yield lock_path
        end
      end

      # NovaPay with one account constant added in each wire location the axis
      # covers outside the body.
      def with_parameterized_novapay
        Dir.mktmpdir do |directory|
          document = Psych.safe_load(File.binread(NOVAPAY), aliases: false)
          document["paths"]["/payouts"]["post"]["parameters"] += [
            { "name" => "merchant_id", "in" => "query", "required" => true, "schema" => { "type" => "string" } },
            { "name" => "X-Terminal-Id", "in" => "header", "required" => true, "schema" => { "type" => "string" } }
          ]
          spec_path = File.join(directory, "provider.yaml")
          File.binwrite(spec_path, Psych.dump(document))
          yield spec_path
        end
      end

      def tamper_header(program, name, source)
        procedures = program.procedures.map do |procedure|
          instructions = procedure.instructions.map do |instruction|
            headers = instruction.arguments[:headers]
            next instruction unless instruction.opcode == :http_request && headers.is_a?(Hash) && headers.key?(name)

            IR::Instruction.new(
              **instruction.to_h.merge(arguments: instruction.arguments.merge(headers: headers.merge(name => source)))
            )
          end
          IR::Procedure.new(**procedure.to_h.merge(instructions: instructions))
        end
        IR::Program.new(**program.to_h.merge(procedures: procedures))
      end

      def sent_request(service)
        sent = nil
        service.define_singleton_method(:start_http) { |_uri, auth_role: nil, &block| block.call(nil) }
        service.define_singleton_method(:perform_bounded_http_request) do |_http, request|
          sent = request
          self.class::ProviderHttpResponse.new(code: "201", body: "{}", headers: {})
        end
        service.send(:perform_request, "POST", "/payouts", payload: {}, auth_role: :create)
        sent
      end

      def with_generated_service(compilation, variables)
        previous = variables.to_h { |variable| [variable, ENV.fetch(variable, nil)] }
        Dir.mktmpdir do |directory|
          context = Emission::Context.new(compilation, strict_mir: true)
          service_path = File.join(directory, context.service_filename)
          harness = Conformance::HarnessRenderer.new(context).render
          guide = Emission::DocumentationRenderer.new(context).render
          File.write(service_path, Emission::RubyServiceRenderer.new(context).render.content)
          File.write(File.join(directory, "platform_contract.rb"), harness)
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
          load File.join(directory, "platform_contract.rb")
          load service_path
          service = Provider.const_get("#{context.provider_class}Service").new
          yield service, {
            "INTEGRATION.md" => guide.respond_to?(:content) ? guide.content : guide.to_s,
            "platform_contract.rb" => harness,
            "rspec" => Emission::RSpecRenderer.new(context).render.to_s
          }
        ensure
          Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
          previous.each { |variable, value| value.nil? ? ENV.delete(variable) : ENV[variable] = value }
        end
      end
    end
  end
end
