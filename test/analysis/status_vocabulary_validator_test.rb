# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Analysis
    class StatusVocabularyValidatorTest < Minitest::Test
      Hir = Struct.new(:operations, :mappings, :schemas, keyword_init: true)

      def test_mir_response_path_selects_the_vocabulary_that_must_be_closed
        schema = {
          "properties" => {
            "state" => { "type" => "string" },
            "data" => {
              "properties" => {
                "status" => { "type" => "string", "enum" => %w[pending completed] }
              }
            }
          }
        }
        operation = response_operation(schema)

        closed = validate([operation], response_program(operation, status_path: "data.status"))
        assert_empty diagnostics_for(closed)

        open = validate([operation], response_program(operation, status_path: "state"))
        diagnostic = diagnostics_for(open).fetch(0)
        assert_equal "#/paths/~1payments/post/responses/201/content/application~1json/schema/properties/state",
          diagnostic.pointer
        assert_equal(
          { operation_id: "createPayment", role: "create", path: "state" },
          diagnostic.details.slice(:operation_id, :role, :path)
        )
      end

      # A vocabulary nobody declared but the document shows anyway. It does not
      # close the field - the generated unknown-status branch stays - but it is
      # something to read, so the finding is information rather than a blocker
      # and it names what was recovered.
      def test_a_vocabulary_recovered_from_the_document_is_reported_but_does_not_block
        [
          { "type" => "string", "description" => "Possible values: pending, settled, returned." },
          { "type" => "string", "x-enumValues" => %w[pending settled returned] },
          { "type" => "string", "example" => "pending" }
        ].each do |status_schema|
          operation = response_operation({ "properties" => { "status" => status_schema } })
          bag = validate([operation], response_program(operation, status_path: "status"))
          diagnostic = diagnostics_for(bag).fetch(0)

          assert_equal :info, diagnostic.severity, status_schema.inspect
          refute_empty diagnostic.details.fetch(:recovered_vocabulary)
          assert_match(/read from the document's own examples and prose/, diagnostic.message)
        end
      end

      def test_a_status_the_document_says_nothing_about_still_blocks
        operation = response_operation(
          { "properties" => { "status" => { "type" => "string", "description" => "The current state." } } }
        )

        diagnostic = diagnostics_for(validate([operation], response_program(operation, status_path: "status"))).fetch(0)

        assert_equal :error, diagnostic.severity
        assert_empty diagnostic.details.fetch(:recovered_vocabulary)
      end

      def test_enum_and_const_are_closed_vocabularies
        [
          { "type" => "string", "enum" => %w[pending completed] },
          { "type" => "string", "const" => "pending" }
        ].each do |status_schema|
          operation = response_operation({ "properties" => { "status" => status_schema } })
          bag = validate([operation], response_program(operation, status_path: "status"))

          assert_empty diagnostics_for(bag), status_schema.inspect
        end
      end

      def test_any_of_response_wrapper_is_closed_only_when_every_branch_declares_status
        operation = response_operation(
          {
            "anyOf" => [
              { "properties" => { "status" => { "const" => "pending" } } },
              { "properties" => { "status" => { "enum" => %w[completed failed] } } }
            ]
          }
        )

        bag = validate([operation], response_program(operation, status_path: "status"))

        assert_empty diagnostics_for(bag)
      end

      # A provider that declares the enum once, on the resource schema the poll
      # returns, and leaves the create acknowledgement bare has still declared
      # the vocabulary. Requiring the repetition would block a release on
      # something no decision can answer.
      def test_a_vocabulary_declared_on_the_polled_resource_closes_the_create_acknowledgement
        create = response_operation({ "properties" => { "state" => { "type" => "string" } } }, response_status: "202")
        poll = response_operation(
          { "properties" => { "state" => { "type" => "string", "enum" => %w[queued settled returned] } } },
          id: "getPayout", path: "/payments/{payment_id}", role: :status, response_status: "200"
        )
        mapped = { statuses: { "queued" => "in_progress", "settled" => "approved", "returned" => "rejected" } }

        bag = validate([create, poll], response_program(create, poll, status_path: "state"), mappings: mapped)

        assert_empty diagnostics_for(bag)

        unresolved = { statuses: mapped[:statuses].merge("returned" => "unresolved") }
        blocked = validate([create, poll], response_program(create, poll, status_path: "state"), mappings: unresolved)

        assert_equal ["createPayment"], diagnostics_for(blocked).map { |item| item.details[:operation_id] },
          "an unmapped value leaves the executable vocabulary incomplete"
      end

      def test_create_response_without_a_status_field_remains_supported
        operation = response_operation({ "properties" => { "id" => { "type" => "string" } } })
        bag = validate([operation], response_program(operation, status_path: nil))

        assert_empty diagnostics_for(bag)
        assert_empty missing_diagnostics_for(bag)
      end

      def test_status_present_in_only_some_create_success_responses_is_rejected
        operation = response_operation(
          { "properties" => { "status" => { "type" => "string", "enum" => %w[pending completed] } } },
          response_status: "200"
        )
        operation = operation.with(
          responses: operation.responses.merge(
            "202" => {
              "content" => {
                "application/json" => {
                  "schema" => { "properties" => { "id" => { "type" => "string" } } }
                }
              }
            },
            "204" => {}
          )
        )

        bag = validate([operation], response_program(operation, status_path: nil))
        diagnostics = missing_diagnostics_for(bag)

        assert_equal %w[202 204], diagnostics.map { |diagnostic| diagnostic.details.fetch(:response_status) }
        assert_equal [
          "#/paths/~1payments/post/responses/202/content/application~1json/schema",
          "#/paths/~1payments/post/responses/204"
        ], diagnostics.map(&:pointer)
        diagnostics.each do |diagnostic|
          assert_equal "createPayment", diagnostic.details.fetch(:operation_id)
          assert_equal "create", diagnostic.details.fetch(:role)
          assert_equal "status", diagnostic.details.fetch(:path)
        end
      end

      def test_status_operation_without_a_status_field_is_rejected
        operation = response_operation(
          { "properties" => { "id" => { "type" => "string" } } },
          id: "getPayment", path: "/payments/{payment_id}", role: :status, response_status: "200"
        )

        bag = validate([operation], response_program(operation, status_path: nil))
        diagnostic = missing_diagnostics_for(bag).fetch(0)

        assert_equal "#/paths/~1payments~1{payment_id}/get/responses/200/content/application~1json/schema",
          diagnostic.pointer
        assert_equal "status", diagnostic.details.fetch(:path)
      end

      def test_open_status_inherits_a_closed_vocabulary_only_within_the_create_resource_family
        create = response_operation(
          { "properties" => { "state" => { "type" => "integer", "enum" => [0, 1, 2] } } }
        )
        status = response_operation(
          { "properties" => { "state" => { "type" => "integer" } } },
          id: "getRefund", path: "/refunds/{refund_id}", role: :status, response_status: "200"
        )

        bag = validate(
          [create, status], response_program(create, status, status_path: "state"),
          mappings: lifecycle_mappings
        )

        diagnostic = diagnostics_for(bag).fetch(0)
        assert_equal "getRefund", diagnostic.details.fetch(:operation_id)
        assert_equal "#/paths/~1refunds~1{refund_id}/get/responses/200/content/application~1json/schema/properties/state",
          diagnostic.pointer
      end

      def test_open_status_does_not_inherit_from_a_conflicting_list_type
        create = response_operation(
          { "properties" => { "state" => { "type" => "integer", "enum" => [0, 1, 2] } } }
        )
        status = response_operation(
          { "properties" => { "state" => { "type" => "array", "items" => { "type" => "integer" } } } },
          id: "getPayment", path: "/payments/{payment_id}", role: :status, response_status: "200"
        )

        bag = validate(
          [create, status], response_program(create, status, status_path: "state"),
          mappings: lifecycle_mappings
        )

        diagnostic = diagnostics_for(bag).fetch(0)
        assert_equal "getPayment", diagnostic.details.fetch(:operation_id)
        assert_equal "state", diagnostic.details.fetch(:path)
      end

      def test_open_status_does_not_inherit_an_enum_from_an_independent_schema_in_the_same_resource
        create = response_operation(
          { "properties" => { "state" => { "type" => "integer", "enum" => [0, 1, 2] } } }
        )
        status = response_operation(
          { "properties" => { "state" => { "type" => "integer" } } },
          id: "getPayment", path: "/payments/{payment_id}", role: :status, response_status: "200"
        )

        bag = validate(
          [create, status], response_program(create, status, status_path: "state"),
          mappings: lifecycle_mappings
        )

        diagnostic = diagnostics_for(bag).fetch(0)
        assert_equal "getPayment", diagnostic.details.fetch(:operation_id)
        assert_equal "status", diagnostic.details.fetch(:role)
      end

      def test_open_status_inherits_a_declared_numeric_contract_only_for_an_explicit_follow_up_flow
        create = response_operation(
          {
            "properties" => {
              "state" => {
                "type" => "integer",
                "description" => "Payment state. 0 = pending, 1 = completed, 2 = failed."
              }
            }
          }
        )
        follow_up = response_operation(
          { "properties" => { "state" => { "type" => "integer" } } },
          id: "confirmPayment", path: "/payments/{payment_id}/confirm", role: :follow_up, response_status: "200"
        )
        status = response_operation(
          { "properties" => { "state" => { "type" => "integer" } } },
          id: "getPayment", path: "/payments/{payment_id}", role: :status, response_status: "200"
        )
        mappings = lifecycle_mappings.merge(
          flow: {
            steps: [{ source_operation_id: "createPayment", operation_id: "confirmPayment" }]
          }
        )

        bag = validate(
          [create, follow_up, status],
          response_program(create, follow_up, status, status_path: "state"),
          mappings: mappings
        )

        assert_empty diagnostics_for(bag)
      end

      def test_follow_up_flow_without_a_linked_status_operation_does_not_prove_inheritance
        create = response_operation(
          {
            "properties" => {
              "state" => {
                "type" => "integer",
                "description" => "Payment state. 0 = pending, 1 = completed, 2 = failed."
              }
            }
          }
        )
        follow_up = response_operation(
          { "properties" => { "state" => { "type" => "integer" } } },
          id: "confirmPayment", path: "/payments/{payment_id}/confirm", role: :follow_up, response_status: "200"
        )
        mappings = lifecycle_mappings.merge(
          flow: {
            steps: [{ source_operation_id: "createPayment", operation_id: "confirmPayment" }]
          }
        )

        bag = validate(
          [create, follow_up], response_program(create, follow_up, status_path: "state"),
          mappings: mappings
        )

        diagnostic = diagnostics_for(bag).fetch(0)
        assert_equal "confirmPayment", diagnostic.details.fetch(:operation_id)
        assert_equal "follow_up", diagnostic.details.fetch(:role)
      end

      def test_event_derived_callback_requires_a_closed_event_vocabulary
        [
          { "enum" => ["payment.completed", "payment.failed"] },
          { "const" => "payment.completed" }
        ].each do |event_schema|
          operation, document = callback_operation(event_schema)
          bag = validate([operation], callback_program, document: document)

          assert_empty diagnostics_for(bag), event_schema.inspect
        end

        operation, document = callback_operation("type" => "string")
        bag = validate([operation], callback_program, document: document)
        diagnostic = diagnostics_for(bag).fetch(0)

        assert_equal "#/paths/~1callbacks/post/requestBody/content/application~1json/schema/properties/event",
          diagnostic.pointer
        assert_equal "event", diagnostic.details.fetch(:path)
        assert_equal "event", diagnostic.details.fetch(:derived_from)
      end

      def test_event_derived_callback_accepts_a_closed_any_of_request_wrapper
        schema = {
          "anyOf" => [
            { "properties" => { "event" => { "const" => "payment.completed" } } },
            { "properties" => { "event" => { "const" => "payment.failed" } } }
          ]
        }
        operation, document = callback_operation_with_schema(schema)

        bag = validate([operation], callback_program, document: document)

        assert_empty diagnostics_for(bag)
      end

      private

      def validate(operations, mir, document: { "openapi" => "3.0.3", "paths" => {} }, mappings: {})
        bag = Diagnostics::Bag.new
        StatusVocabularyValidator.new(
          document: document,
          hir: Hir.new(operations: operations, mappings: mappings, schemas: {}),
          mir: mir,
          diagnostics: bag
        ).call
        bag
      end

      def diagnostics_for(bag)
        bag.to_a.select { |diagnostic| diagnostic.code == StatusVocabularyValidator::DIAGNOSTIC_CODE }
      end

      def missing_diagnostics_for(bag)
        bag.to_a.select { |diagnostic| diagnostic.code == StatusVocabularyValidator::MISSING_DIAGNOSTIC_CODE }
      end

      def response_operation(
        schema,
        id: "createPayment",
        path: "/payments",
        role: :create,
        response_status: "201"
      )
        method = role == :status ? "GET" : "POST"
        escaped_path = path.gsub("~", "~0").gsub("/", "~1")
        Domain::HIR::Operation.new(
          id: id,
          method: method,
          path: path,
          direction: :outbound,
          role: role,
          summary: id,
          parameters: [],
          request_schema: {},
          responses: {
            response_status => {
              "content" => { "application/json" => { "schema" => schema } }
            }
          },
          auth: [],
          source: Domain::Source.new(path: "spec.yaml", pointer: "#/paths/#{escaped_path}/#{method.downcase}")
        )
      end

      def response_program(*operations, status_path:)
        requests = operations.each_with_index.map do |operation, index|
          IR::Instruction.new(
            result: "%response_#{index}",
            opcode: :http_request,
            arguments: {
              operation_id: operation.id,
              role: operation.role,
              success_statuses: operation.responses.keys,
              response_paths: { status: status_path, provider_id: nil, platform_id: nil, amount: nil, currency: nil }
            }
          )
        end
        program(IR::Procedure.new(
          name: :create_request,
          parameters: {},
          return_type: Domain::Types::RESULT,
          instructions: requests,
          terminator: IR::Terminator.new(opcode: :return)
        ))
      end

      def lifecycle_mappings
        { statuses: { "0" => "in_progress", "1" => "approved", "2" => "rejected" } }
      end

      def callback_operation(event_schema)
        schema = {
          "type" => "object",
          "properties" => {
            "event" => event_schema,
            "payment_id" => { "type" => "string" }
          }
        }
        callback_operation_with_schema(schema)
      end

      def callback_operation_with_schema(schema)
        definition = {
          "requestBody" => {
            "content" => { "application/json" => { "schema" => schema } }
          }
        }
        operation = Domain::HIR::Operation.new(
          id: "paymentCallback",
          method: "POST",
          path: "/callbacks",
          direction: :inbound,
          role: :callback,
          summary: "Payment callback",
          parameters: [],
          request_schema: schema,
          responses: { "204" => {} },
          auth: [],
          source: Domain::Source.new(path: "spec.yaml", pointer: "#/paths/~1callbacks/post")
        )
        [operation, { "openapi" => "3.0.3", "paths" => { "/callbacks" => { "post" => definition } } }]
      end

      def callback_program
        event_type = Domain::Types::Scalar.new(name: :event, representation: :string)
        status_type = Domain::Types::Status.new(vocabulary: "fixture", values: %w[completed failed])
        instructions = [
          IR::Instruction.new(
            result: "%provider_event", opcode: :extract,
            arguments: { input: "payload", path: "event" }, type: event_type
          ),
          IR::Instruction.new(
            result: "%provider_status", opcode: :derive_status,
            arguments: {
              input: "%provider_event",
              table: { "payment.completed" => "completed", "payment.failed" => "failed" }
            },
            type: status_type
          )
        ]
        program(IR::Procedure.new(
          name: :process_callback,
          parameters: {},
          return_type: Domain::Types::RESULT,
          instructions: instructions,
          terminator: IR::Terminator.new(opcode: :return)
        ))
      end

      def program(procedure)
        IR::Program.new(provider_name: "fixture", procedures: [procedure])
      end
    end
  end
end
