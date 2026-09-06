# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Decisions
    # The `role` axis: when the specification's evidence cannot say which
    # endpoint plays a contract role, the compiler asks instead of letting
    # document order decide, and the recorded answer rebinds the role before
    # lowering ever sees the program.
    class RoleAxisTest < Minitest::Test
      include DecisionsFixture

      # Two indistinguishable creations, one of them addressing a different
      # amount field, so a rebound role has to carry the request schema with it
      # rather than keep the one the analyzer happened to elect.
      TWO_CREATES = <<~YAML
        openapi: 3.0.3
        info: { title: Twins, version: "1.0" }
        servers: [{ url: https://api.example }]
        paths:
          /alpha:
            post:
              operationId: createAlpha
              summary: Create an alpha payout
              requestBody:
                content:
                  application/json:
                    schema:
                      type: object
                      required: [amount_minor, recipient]
                      properties:
                        amount_minor: { type: integer, description: Amount in minor units }
                        recipient: { type: string }
              responses:
                '201':
                  description: created
                  content:
                    application/json:
                      schema:
                        type: object
                        properties:
                          id: { type: string }
                          status: { type: string, enum: [pending] }
          /beta:
            post:
              operationId: createBeta
              summary: Create a beta payout
              requestBody:
                content:
                  application/json:
                    schema:
                      type: object
                      required: [amount_minor, recipient]
                      properties:
                        amount_minor: { type: integer, description: Amount in minor units }
                        recipient: { type: string }
              responses:
                '201':
                  description: created
                  content:
                    application/json:
                      schema:
                        type: object
                        properties:
                          id: { type: string }
                          status: { type: string, enum: [pending] }
      YAML

      def test_asks_which_operation_plays_a_contested_role
        with_compilation do |result|
          question = role_question(result)

          assert_equal "ROLE-AMBIGUOUS-001", question.code
          assert_equal "role.create", question.subject
          assert_equal "contract_role", question.axis
          assert_equal "#/paths/~1alpha/post", question.pointer
          assert_equal %w[createAlpha createBeta unresolved], question.values
          assert_equal "unresolved", question.default
          assert_nil question.assumption, "picking the money-moving endpoint is never assumed"
          assert question.blocking?, "an exact tie must hold the release"
        end
      end

      def test_every_option_states_what_the_generated_service_would_do
        with_compilation do |result|
          question = role_question(result)

          assert_equal "POST /alpha — create_request builds the platform's payment against this endpoint and sends it there.",
            question.option("createAlpha").description
          assert_equal "POST /beta — create_request builds the platform's payment against this endpoint and sends it there.",
            question.option("createBeta").description
          assert_match(/create_request is not generated/, question.option("unresolved").description)
          assert_match(/2 operations contest role=create/, question.prompt)
          assert_match(/Path order is not payment semantics/, question.prompt)
        end
      end

      def test_a_recorded_answer_rebinds_the_role_and_clears_the_finding
        with_compilation do |result, directory|
          answered = recompile(result, directory, "createBeta")

          assert_equal "createBeta", operation_with_role(answered, :create).id
          assert_equal :unknown, operation_named(answered, "createAlpha").role,
            "the loser must be demoted, or the program lowers two create_requests"
          assert_empty answered.diagnostics.select { |entry| entry.code == "ROLE-AMBIGUOUS-001" }
          assert_includes answered.diagnostics.map(&:message), "role.create = createBeta (from the decisions lock)"
        end
      end

      # The rebound endpoint is the one the program calls: a role decision that
      # only relabelled the operation would leave create_request pointed at the
      # path nobody chose.
      def test_the_rebound_operation_is_the_one_the_program_requests
        with_compilation do |result, directory|
          answered = recompile(result, directory, "createBeta")
          paths = answered.compilation.mir.procedure(:create_request).instructions
            .select { |instruction| instruction.opcode == :http_request }
            .map { |instruction| instruction.arguments[:path] }

          assert_equal ["/beta"], paths
        end
      end

      # The lock file's readable `subject:` line is a convenience. An entry
      # written by hand with only the identifier must still rebind the role: a
      # decision that clears the finding without changing the program is the
      # silent clearance the whole mechanism exists to prevent.
      def test_an_answer_recorded_without_its_subject_still_rebinds_the_role
        with_compilation do |result, directory|
          lock_path = File.join(directory, "decisions.lock.yml")
          File.write(lock_path, <<~YAML)
            version: 1
            provider: "twins"
            spec: "twins.yaml"
            spec_sha256: "#{result.compilation.spec_digest}"
            answers:
              "#{role_question(result).id}":
                value: "createBeta"
                spec_sha256: "#{result.compilation.spec_digest}"
          YAML
          answered = compile_path(File.join(directory, "twins.yaml"), lock_path: lock_path)

          assert_equal "createBeta", operation_with_role(answered, :create).id
        end
      end

      def test_answering_unresolved_keeps_blocking
        with_compilation do |result, directory|
          answered = recompile(result, directory, "unresolved")

          refute answered.releasable?
          assert_equal "createAlpha", operation_with_role(answered, :create).id,
            "a deferral records nothing; the analyzer's reading stands and the finding stays"
          assert_includes answered.diagnostics.map(&:code), "ROLE-AMBIGUOUS-001"
          required = answered.diagnostics.find do |entry|
            entry.code == "DECISION-REQUIRED-001" && entry.details[:subject] == "role.create"
          end

          refute_nil required, "a deferral is reported exactly like a missing answer"
          assert_equal :error, required.severity
        end
      end

      private

      def with_compilation(source = TWO_CREATES)
        Dir.mktmpdir do |directory|
          path = File.join(directory, "twins.yaml")
          File.binwrite(path, source)
          yield compile_path(path), directory
        end
      end

      def compile_path(path, lock_path: nil)
        Application::CompileSpecification.new.call(
          spec_path: path,
          provider_name: "twins",
          profile: Domain::TargetProfile.load(DecisionsFixture::PROFILE),
          optimize: false,
          lock_path: lock_path
        )
      end

      def recompile(result, directory, value)
        question = role_question(result)
        lock_path = File.join(directory, "decisions.lock.yml")
        Lockfile
          .empty(provider: "twins", spec: "twins.yaml", spec_digest: result.compilation.spec_digest)
          .merge({ question => value }, spec_digest: result.compilation.spec_digest)
          .write(lock_path)
        compile_path(File.join(directory, "twins.yaml"), lock_path: lock_path)
      end

      def role_question(result)
        questions = Resolver.new(result.compilation).questions.select { |item| item.subject.start_with?("role.") }

        assert_equal 1, questions.length, questions.map(&:subject).inspect
        questions.first
      end

      def operation_with_role(result, role)
        matching = result.compilation.hir.operations.select { |operation| operation.role == role }

        assert_equal 1, matching.length, "role=#{role} must be held by exactly one operation, got #{matching.map(&:id).inspect}"
        matching.first
      end

      def operation_named(result, id)
        result.compilation.hir.operations.find { |operation| operation.id == id }
      end
    end
  end
end
