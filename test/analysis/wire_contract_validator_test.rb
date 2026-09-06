# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Analysis
    class WireContractValidatorTest < Minitest::Test
      def test_media_selection_prefers_json_deterministically
        content = {
          "application/xml" => { "schema" => { "type" => "string" } },
          "application/vnd.provider+json" => { "schema" => { "type" => "object" } },
          "application/*+json" => { "schema" => { "type" => "integer" } }
        }
        view = DocumentView.new({})

        schema, pointer = view.body_schema({ "content" => content }, pointer: "#/response")

        assert_equal({ "type" => "integer" }, schema)
        assert_equal "#/response/content/application~1*+json/schema", pointer
        assert MediaTypes.json?("Application/Vnd.Provider+JSON; charset=utf-8")
        refute MediaTypes.json?("not-a-media-type+json")
      end

      def test_non_json_request_and_success_response_are_release_blocking
        definition = {
          "requestBody" => {
            "content" => { "application/x-www-form-urlencoded" => { "schema" => { "type" => "object" } } }
          },
          "responses" => {
            "201" => {
              "content" => { "application/xml" => { "schema" => { "type" => "object" } } }
            }
          }
        }
        operation, document = fixture_operation(definition, role: :create)

        diagnostics = validate(document, operation)

        # The form-encoded request is serialized by the generated service, so
        # only the XML success response is left without an implementation.
        assert_equal ["WIRE-MEDIA-TYPE-001"], diagnostics.map(&:code)
        assert_equal ["response"], diagnostics.map { |diagnostic| diagnostic.details.fetch(:location) }
        assert_equal ["application/xml"], diagnostics.first.details.fetch(:media_types)
      end

      def test_form_encoded_response_is_still_release_blocking
        definition = {
          "requestBody" => {
            "content" => { "application/json" => { "schema" => { "type" => "object" } } }
          },
          "responses" => {
            "201" => {
              "content" => { "application/x-www-form-urlencoded" => { "schema" => { "type" => "object" } } }
            }
          }
        }
        operation, document = fixture_operation(definition, role: :create)

        diagnostics = validate(document, operation)

        assert_equal ["WIRE-MEDIA-TYPE-001"], diagnostics.map(&:code)
        assert_equal "response", diagnostics.first.details.fetch(:location)
      end

      def test_xml_only_request_body_is_still_release_blocking
        definition = {
          "requestBody" => {
            "content" => { "application/xml" => { "schema" => { "type" => "object" } } }
          },
          "responses" => {
            "201" => { "content" => { "application/json" => { "schema" => { "type" => "object" } } } }
          }
        }
        operation, document = fixture_operation(definition, role: :create)

        diagnostics = validate(document, operation)

        assert_equal ["WIRE-MEDIA-TYPE-001"], diagnostics.map(&:code)
        assert_equal "request", diagnostics.first.details.fetch(:location)
      end

      def test_vendor_json_request_and_response_are_supported
        definition = {
          "requestBody" => {
            "content" => {
              "application/xml" => { "schema" => { "type" => "string" } },
              "application/vnd.payments.v1+json" => { "schema" => { "type" => "object" } }
            }
          },
          "responses" => {
            "201" => {
              "content" => {
                "application/xml" => { "schema" => { "type" => "string" } },
                "application/problem+json" => { "schema" => { "type" => "object" } }
              }
            }
          }
        }
        operation, document = fixture_operation(definition, role: :create)

        assert_empty validate(document, operation)
      end

      def test_callback_body_must_be_json_but_compiled_signature_header_is_bound
        definition = {
          "parameters" => [
            {
              "name" => "X-Callback-Signature", "in" => "header", "required" => true,
              "description" => "HMAC-SHA256 signature"
            }
          ],
          "requestBody" => {
            "content" => { "application/xml" => { "schema" => { "type" => "object" } } }
          },
          "responses" => { "200" => { "description" => "accepted" } }
        }
        operation, document = fixture_operation(definition, role: :callback, direction: :inbound)
        webhook = {
          operation_id: operation.id,
          signature_header: "X-Callback-Signature"
        }

        diagnostics = validate(document, operation, webhook: webhook)

        assert_equal ["WIRE-MEDIA-TYPE-001"], diagnostics.map(&:code)
        assert_equal "request", diagnostics.first.details.fetch(:location)
      end

      def test_unselected_callback_does_not_constrain_the_generated_runtime
        definition = {
          "requestBody" => {
            "content" => { "application/xml" => { "schema" => { "type" => "object" } } }
          },
          "responses" => { "200" => { "description" => "accepted" } }
        }
        operation, document = fixture_operation(definition, role: :callback, direction: :inbound)

        assert_empty validate(document, operation, webhook: { operation_id: "anotherCallback" })
      end

      def test_required_parameters_are_allowed_only_when_the_runtime_binds_them
        definition = {
          "parameters" => [
            { "name" => "Idempotency-Key", "in" => "header", "required" => true },
            { "name" => "X-Api-Key", "in" => "header", "required" => true },
            { "name" => "Accept", "in" => "header", "required" => true },
            { "name" => "merchant", "in" => "query", "required" => true }
          ],
          "responses" => { "201" => { "description" => "created" } }
        }
        operation, document = fixture_operation(definition, role: :create)
        auth_plan = {
          "operations" => {
            operation.id => {
              "schemes" => [
                { "kind" => "api_key", "parameter_name" => "X-Api-Key" }
              ]
            }
          }
        }

        diagnostics = validate(document, operation, authorization_plan: auth_plan)

        assert_equal ["WIRE-PARAM-UNBOUND-001"], diagnostics.map(&:code)
        assert_equal "merchant", diagnostics.first.details.fetch(:name)
        assert_equal "query", diagnostics.first.details.fetch(:location)
        assert_equal "#/paths/~1payments/post/parameters/3", diagnostics.first.pointer
      end

      def test_path_parameters_are_limited_to_target_and_inferred_bindings
        definition = {
          "parameters" => [
            { "name" => "provider_operation_id", "in" => "path", "required" => true },
            { "name" => "tenant_id", "in" => "path", "required" => true }
          ],
          "responses" => { "201" => { "description" => "created" } }
        }
        operation, document = fixture_operation(
          definition,
          role: :create,
          path: "/payments/{provider_operation_id}/{tenant_id}"
        )

        diagnostics = validate(document, operation)

        assert_equal ["WIRE-PARAM-UNBOUND-001"], diagnostics.map(&:code)
        assert_equal "tenant_id", diagnostics.first.details.fetch(:name)
        assert_equal "#/paths/~1payments~1{provider_operation_id}~1{tenant_id}/post/parameters/1",
          diagnostics.first.pointer
      end

      def test_status_provider_id_and_follow_up_response_binding_are_supported
        status_definition = {
          "parameters" => [{ "name" => "opaque", "in" => "path", "required" => true }],
          "responses" => { "200" => { "description" => "ok" } }
        }
        status, status_document = fixture_operation(
          status_definition, role: :status, method: "get", path: "/payments/{opaque}"
        )
        assert_empty validate(status_document, status)

        follow_definition = {
          "parameters" => [{ "name" => "payment_ref", "in" => "path", "required" => true }],
          "responses" => { "200" => { "description" => "ok" } }
        }
        follow_up, follow_document = fixture_operation(
          follow_definition, role: :follow_up, path: "/payments/{payment_ref}/confirm"
        )
        flow = {
          steps: [
            { operation_id: follow_up.id, path_bindings: { "payment_ref" => { response: "create", path: "id" } } }
          ]
        }

        assert_empty validate(follow_document, follow_up, flow: flow)
      end

      def test_unlinked_follow_up_does_not_constrain_the_generated_runtime
        definition = {
          "parameters" => [{ "name" => "unbound_id", "in" => "path", "required" => true }],
          "requestBody" => {
            "content" => { "application/xml" => { "schema" => { "type" => "object" } } }
          },
          "responses" => { "200" => { "description" => "ok" } }
        }
        follow_up, document = fixture_operation(
          definition, role: :follow_up, path: "/payments/{unbound_id}/confirm"
        )

        assert_empty validate(document, follow_up, flow: { steps: [] })
      end

      def test_status_ranges_are_rejected_with_exact_response_evidence
        definition = {
          "responses" => {
            "2XX" => { "description" => "any successful status" },
            "404" => { "description" => "not found" }
          }
        }
        operation, document = fixture_operation(definition, role: :status, method: "get")

        diagnostic = validate(document, operation).fetch(0)

        assert_equal "WIRE-STATUS-RANGE-001", diagnostic.code
        assert_equal "2XX", diagnostic.details.fetch(:response_status)
        assert_equal "#/paths/~1payments/get/responses/2XX", diagnostic.pointer
      end

      def test_idempotent_success_response_must_also_be_json
        definition = {
          "responses" => {
            "201" => { "description" => "created" },
            "409" => {
              "content" => { "application/xml" => { "schema" => { "type" => "object" } } }
            }
          }
        }
        operation, document = fixture_operation(definition, role: :create)
        operation_errors = { operation.id => { "409" => "idempotent_success" } }

        diagnostic = validate(document, operation, operation_errors: operation_errors).fetch(0)

        assert_equal "WIRE-MEDIA-TYPE-001", diagnostic.code
        assert_equal "409", diagnostic.details.fetch(:response_status)
      end

      def test_swagger_two_consumes_and_produces_are_checked_conservatively
        definition = {
          "parameters" => [{ "name" => "body", "in" => "body", "required" => true, "schema" => { "type" => "object" } }],
          "responses" => { "201" => { "schema" => { "type" => "object" } } }
        }
        operation, document = fixture_operation(definition, role: :create, version: :swagger)
        document["consumes"] = ["application/json"]
        document["produces"] = ["application/vnd.provider+json"]
        assert_empty validate(document, operation)

        document.delete("produces")
        diagnostic = validate(document, operation).fetch(0)
        assert_equal "WIRE-MEDIA-TYPE-001", diagnostic.code
        assert_equal "response", diagnostic.details.fetch(:location)
        assert_equal [], diagnostic.details.fetch(:media_types)
        assert_equal "#/produces", diagnostic.pointer
      end

      def test_swagger_two_json_body_schema_reaches_the_hir
        source = <<~YAML
          swagger: "2.0"
          info: { title: LegacyPay, version: "1" }
          schemes: [https]
          host: api.legacy-pay.example
          consumes: [application/json]
          produces: [application/json]
          paths:
            /payments:
              post:
                operationId: createPayment
                parameters:
                  - in: body
                    name: payment
                    required: true
                    schema:
                      type: object
                      required: [amount]
                      properties:
                        amount: { type: integer, description: Amount in minor units }
                responses:
                  "201":
                    schema:
                      type: object
                      properties:
                        id: { type: string }
                        status: { type: string, enum: [pending] }
        YAML

        AnalysisFixtures.analyze_source(source) do |model|
          operation = model.operations.find { |candidate| candidate.id == "createPayment" }

          assert_equal :create, operation.role
          assert_equal "object", operation.request_schema.fetch("type")
          assert operation.request_schema.fetch("properties").key?("amount")
          assert_equal ["pending"], model.mappings.fetch(:statuses).keys
          assert_empty model.diagnostics.select { |diagnostic| diagnostic.code.start_with?("WIRE-") }
        end
      end

      def test_root_server_is_the_common_effective_server
        document, operations = server_fixture(root: ["https://api.example/v1"])

        assert_empty validate_operations(document, operations)
      end

      def test_overlapping_operation_server_alternatives_are_supported
        document, operations = server_fixture(
          root: ["https://unused.example"],
          create: ["https://create.example", "https://shared.example"],
          status: ["https://shared.example", "https://status.example"]
        )

        assert_empty validate_operations(document, operations)
      end

      def test_trailing_server_slashes_match_runtime_base_url_normalization
        document, operations = server_fixture(
          create: ["https://api.example/v1/"],
          status: ["https://api.example/v1"]
        )

        assert_empty validate_operations(document, operations)
      end

      def test_disjoint_effective_servers_are_release_blocking
        document, operations = server_fixture(
          root: ["https://unused.example"],
          create: ["https://create.example"],
          status: ["https://status.example"]
        )

        diagnostic = validate_operations(document, operations).fetch(0)

        assert_equal "WIRE-SERVER-SCOPE-001", diagnostic.code
        assert_equal "#/paths/~1payments/post/servers", diagnostic.pointer
        assert_equal [], diagnostic.details.fetch(:common_urls)
        assert_equal(
          [
            {
              operation_id: "createServerOperation", role: "create",
              source_pointer: "#/paths/~1payments/post",
              server_pointer: "#/paths/~1payments/post/servers",
              scope: "operation", urls: ["https://create.example"]
            },
            {
              operation_id: "statusServerOperation", role: "status",
              source_pointer: "#/paths/~1payments~1{provider_operation_id}/get",
              server_pointer: "#/paths/~1payments~1{provider_operation_id}/get/servers",
              scope: "operation", urls: ["https://status.example"]
            }
          ],
          diagnostic.details.fetch(:operations)
        )
      end

      def test_operation_server_override_takes_precedence_over_path_and_root
        document, operations = server_fixture(
          root: ["https://root.example"],
          create_path: ["https://path.example"],
          create: ["https://operation.example"]
        )

        diagnostic = validate_operations(document, operations).fetch(0)
        create_scope, status_scope = diagnostic.details.fetch(:operations)

        assert_equal "operation", create_scope.fetch(:scope)
        assert_equal ["https://operation.example"], create_scope.fetch(:urls)
        assert_equal "#/paths/~1payments/post/servers", create_scope.fetch(:server_pointer)
        assert_equal "root", status_scope.fetch(:scope)
        assert_equal ["https://root.example"], status_scope.fetch(:urls)
      end

      # Operation order must not matter; SERVER order now does, because the first
      # declared server is the address the generated service dials. Two documents
      # that list the same servers in a different order are different inputs, and
      # the diagnostic reports each document's own order.
      def test_operation_permutations_are_deterministic
        first_document, first_operations = server_fixture(
          create: ["https://b.example", "https://a.example"],
          status: ["https://d.example", "https://c.example"]
        )
        second_document, second_operations = server_fixture(
          create: ["https://b.example", "https://a.example"],
          status: ["https://d.example", "https://c.example"]
        )

        first = validate_operations(first_document, first_operations).fetch(0)
        second = validate_operations(second_document, second_operations.reverse).fetch(0)

        assert_equal first.to_h, second.to_h

        same_document, same_operations = server_fixture(
          create: ["https://b.example", "https://a.example"],
          status: ["https://a.example", "https://b.example"]
        )
        assert_empty validate_operations(same_document, same_operations.reverse)
      end

      def test_callback_server_does_not_constrain_outbound_base_url
        document, operations = server_fixture(root: ["https://api.example"])
        callback_definition = {
          "servers" => [{ "url" => "https://platform.example" }],
          "responses" => { "204" => { "description" => "accepted" } }
        }
        document.fetch("paths")["/callback"] = { "post" => callback_definition }
        operations << server_operation(
          id: "callbackServerOperation", role: :callback, method: "post", path: "/callback",
          definition: callback_definition, direction: :inbound
        )

        assert_empty validate_operations(document, operations)
      end

      def test_server_variables_close_over_defaults_and_enums_into_canonical_origins
        document, operations = server_fixture(root: ["https://placeholder.example"])
        document["servers"] = [{
          "url" => "https://{region}.example:{port}/v1/",
          "variables" => {
            "region" => { "default" => "api", "enum" => %w[sandbox api] },
            "port" => { "default" => "443", "enum" => %w[8443 443] }
          }
        }]

        diagnostics, plan = resolve_operations(document, operations)

        assert_empty diagnostics
        assert_equal(
          [
            "https://api.example", "https://api.example:8443",
            "https://sandbox.example", "https://sandbox.example:8443"
          ],
          plan.fetch("provider_origins")
        )
        assert_includes plan.fetch("provider_server_urls"), "https://api.example/v1"
        assert_includes plan.fetch("provider_server_urls"), "https://sandbox.example:8443/v1"
      end

      # The service dials the first entry when no environment override is set,
      # so the order has to be the document's. Sorting it alphabetically chose a
      # different host for any provider whose sandbox sorts before production.
      def test_server_urls_keep_the_order_the_document_declares
        urls = ["https://zzz-production.example/v1", "https://aaa-sandbox.example/v1"]
        document, operations = server_fixture(create: urls, status: urls)

        diagnostics, plan = resolve_operations(document, operations)

        assert_empty diagnostics
        # The canonical list stays sorted so the MIR is comparable; the address the
        # service dials is the one the document declares first.
        assert_equal(
          ["https://aaa-sandbox.example/v1", "https://zzz-production.example/v1"],
          plan.fetch("provider_server_urls")
        )
        assert_equal "https://zzz-production.example/v1", plan.fetch("default_server_url")
      end

      def test_default_https_port_is_canonical_across_operation_overrides
        document, operations = server_fixture(
          create: ["https://API.example:443/v1/"],
          status: ["https://api.example/v1"]
        )

        diagnostics, plan = resolve_operations(document, operations)

        assert_empty diagnostics
        assert_equal ["https://api.example"], plan.fetch("provider_origins")
        assert_equal ["https://api.example/v1"], plan.fetch("provider_server_urls")
      end

      def test_relative_default_server_is_release_blocking_and_not_invented
        document, operations = server_fixture

        diagnostic = validate_operations(document, operations).fetch(0)

        assert_equal "WIRE-SERVER-SCOPE-001", diagnostic.code
        assert_equal [], diagnostic.details.fetch(:provider_origins)
        assert_equal "relative/default server has no provable production origin",
          diagnostic.details.fetch(:invalid_entries).fetch(0).fetch(:reason)
      end

      def test_invalid_explicit_server_urls_are_release_blocking_diagnostics
        ["/relative", "http://api.example", "https://api.example/path?token=forbidden"].each do |url|
          document, operations = server_fixture(root: [url])

          diagnostics, plan = resolve_operations(document, operations)
          diagnostic = diagnostics.find { |entry| entry.code == "WIRE-SERVER-SCOPE-001" }

          refute_nil diagnostic, url
          assert_empty plan.fetch("provider_origins"), url
          assert_equal url, diagnostic.details.fetch(:invalid_entries).fetch(0).fetch(:value), url
        end
      end

      def test_conflicting_absolute_oauth_origins_are_release_blocking
        document, operations = server_fixture(root: ["https://api.example"])
        authorization_plan = {
          "operations" => {
            operations.first.id => {
              "schemes" => [
                {
                  "name" => "first", "kind" => "oauth2_client_credentials",
                  "token_url" => "https://auth-one.example/token"
                },
                {
                  "name" => "second", "kind" => "oauth2_client_credentials",
                  "token_url" => "https://auth-two.example/token"
                }
              ]
            }
          }
        }

        diagnostics, plan = resolve_operations(document, operations, authorization_plan: authorization_plan)

        diagnostic = diagnostics.find { |entry| entry.code == "WIRE-SERVER-SCOPE-001" }
        refute_nil diagnostic
        assert_includes diagnostic.details.fetch(:invalid_entries).fetch(0).fetch(:reason), "conflicting"
        assert_equal({}, plan.fetch("oauth_origins"))
      end

      private

      def fixture_operation(definition, role:, direction: :outbound, method: "post", path: "/payments", version: :openapi)
        escaped = path.gsub("~", "~0").gsub("/", "~1")
        pointer = "#/paths/#{escaped}/#{method}"
        document = {
          version == :swagger ? "swagger" : "openapi" => version == :swagger ? "2.0" : "3.1.0",
          "servers" => [{ "url" => "https://fixture.example" }],
          "paths" => { path => { method => definition } }
        }
        operation = Domain::HIR::Operation.new(
          id: "#{role}Operation",
          method: method,
          path: path,
          direction: direction,
          role: role,
          summary: "fixture",
          parameters: Array(definition["parameters"]),
          request_schema: definition.dig("requestBody", "content")&.values&.first&.dig("schema"),
          responses: definition.fetch("responses", {}),
          auth: [],
          source: Domain::Source.new(path: "fixture.yaml", pointer: pointer)
        )
        [operation, document]
      end

      def validate(document, operation, flow: {}, authorization_plan: {}, webhook: {}, operation_errors: {})
        validate_operations(
          document, [operation], flow: flow, authorization_plan: authorization_plan,
          webhook: webhook, operation_errors: operation_errors
        )
      end

      def validate_operations(document, operations, flow: {}, authorization_plan: {}, webhook: {}, operation_errors: {})
        resolve_operations(
          document, operations, flow: flow, authorization_plan: authorization_plan,
          webhook: webhook, operation_errors: operation_errors
        ).first
      end

      def resolve_operations(document, operations, flow: {}, authorization_plan: {}, webhook: {}, operation_errors: {})
        bag = Diagnostics::Bag.new
        validator = WireContractValidator.new(
          document: document,
          operations: operations,
          diagnostics: bag,
          flow: flow,
          authorization_plan: authorization_plan,
          webhook: webhook,
          operation_errors: operation_errors
        )
        validator.call
        [bag.to_a, validator.transport_plan]
      end

      def server_fixture(root: nil, create: nil, status: nil, create_path: nil)
        create_definition = { "responses" => { "201" => { "description" => "created" } } }
        status_definition = { "responses" => { "200" => { "description" => "ok" } } }
        create_definition["servers"] = server_objects(create) if create
        status_definition["servers"] = server_objects(status) if status
        create_item = { "post" => create_definition }
        create_item["servers"] = server_objects(create_path) if create_path
        document = {
          "openapi" => "3.1.0",
          "paths" => {
            "/payments" => create_item,
            "/payments/{provider_operation_id}" => { "get" => status_definition }
          }
        }
        document["servers"] = server_objects(root) if root
        operations = [
          server_operation(
            id: "createServerOperation", role: :create, method: "post", path: "/payments",
            definition: create_definition
          ),
          server_operation(
            id: "statusServerOperation", role: :status, method: "get",
            path: "/payments/{provider_operation_id}", definition: status_definition
          )
        ]
        [document, operations]
      end

      def server_operation(id:, role:, method:, path:, definition:, direction: :outbound)
        escaped = path.gsub("~", "~0").gsub("/", "~1")
        Domain::HIR::Operation.new(
          id: id,
          method: method,
          path: path,
          direction: direction,
          role: role,
          summary: "server fixture",
          parameters: [],
          request_schema: nil,
          responses: definition.fetch("responses"),
          auth: [],
          source: Domain::Source.new(path: "fixture.yaml", pointer: "#/paths/#{escaped}/#{method}")
        )
      end

      def server_objects(urls)
        urls.map { |url| { "url" => url } }
      end
    end
  end
end
