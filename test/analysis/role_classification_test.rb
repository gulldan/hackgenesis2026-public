# frozen_string_literal: true

require_relative "test_helper"

module PayCompiler
  module Analysis
    # The contract of the classifier: one operation per contract role, chosen by
    # accumulated evidence rather than by whichever one the document lists
    # first, and no role at all when nothing carries enough evidence.
    class RoleClassificationTest < Minitest::Test
      include RoleAssertions

      # ------------------------------------------------------------ synthetic

      def test_role_evidence_survives_five_nested_resource_envelopes
        document = YAML.safe_load(File.read(File.join(AnalysisFixtures::ROOT, "docs/provider_api.yaml")))
        document.fetch("paths").each_value do |item|
          item.each_value do |operation|
            next unless operation.is_a?(Hash)

            bodies = [operation["requestBody"], *operation.fetch("responses", {}).values].compact
            bodies.each do |body|
              body.fetch("content", {}).each_value do |media|
                next unless media["schema"]

                5.times { media["schema"] = { "type" => "object", "properties" => { "data" => media["schema"] } } }
              end
            end
          end
        end
        AnalysisFixtures.analyze_source(YAML.dump(document)) do |model|
          assert_role model, :create, "createPayout"
          assert_role model, :status, "getPayoutStatus"
        end
      end

      # The scan budget stops a pathological schema; it must not throw away the
      # evidence the walk already reached. A vendor request body of several
      # hundred fields spends the budget long before `amount`, and a document
      # that lists its money field last then looks like a document that has
      # none: the one operation that creates a payment is not even eligible.
      def test_a_wide_request_body_does_not_hide_the_money_field
        document = payout_document(
          request: padding(500, "note").merge(
            "amount" => { "type" => "integer" },
            "recipient" => { "type" => "string" }
          ),
          response: { "id" => { "type" => "string" }, "status" => { "type" => "string", "enum" => %w[pending done] } }
        )

        AnalysisFixtures.analyze_source(YAML.dump(document)) do |model|
          assert_role model, :create, "createPayout"
        end
      end

      # The same defect on the response side, where the budget was also being
      # spent per property rather than per descent: a wide 2xx body loses the
      # status field its poll reads and the amount that makes a POST a creation.
      def test_a_wide_response_body_does_not_hide_the_status_and_money_fields
        document = payout_document(
          request: { "external_id" => { "type" => "string" }, "recipient" => { "type" => "string" } },
          response: padding(500, "detail").merge(
            "id" => { "type" => "string" },
            "status" => { "type" => "string", "enum" => %w[pending done] },
            "amount" => { "type" => "integer" }
          )
        )

        AnalysisFixtures.analyze_source(YAML.dump(document)) do |model|
          assert_role model, :create, "createPayout"
          status = diagnostics_for(model, "ROLE-ASSIGNED-001").find { |entry| entry.details[:role] == :status }
          refute_nil status
          assert_includes status.details[:signals].keys, :response_status_enum
        end
      end

      def test_binds_the_four_novapay_roles
        model = AnalysisFixtures.model("novapay")

        assert_role model, :create, "createPayout"
        assert_role model, :status, "getPayoutStatus"
        assert_role model, :cancel, "cancelPayout"
        assert_equal :callback, role_of(model, "payoutWebhook")
        assert_equal :balance, role_of(model, "getBalance")
      end

      # A confident binding is still a binding by score. The message names the
      # closest rival and its weight even when the gap is far outside the
      # ambiguity margin, so a reader can tell "won by thirty" from "won by
      # one" without opening diagnostics.json.
      def test_a_confident_binding_still_names_the_closest_rival
        model = AnalysisFixtures.model("novapay")
        create = diagnostics_for(model, "ROLE-ASSIGNED-001").find { |entry| entry.details[:role] == :create }

        refute_nil create
        assert_includes create.message, "at weight 32"
        assert_includes create.message, "closest rival cancelPayout at -2"
        assert_operator create.details[:score] - create.details[:runners_up].first[:score], :>, 2,
          "this binding is outside the ambiguity margin, which is the case worth disclosing"
      end

      def test_binds_roles_declared_through_a_top_level_webhooks_container
        model = AnalysisFixtures.model("fintrail")

        assert_role model, :create, "createDeposit"
        assert_role model, :status, "getDeposit"
        assert_equal :callback, role_of(model, "depositWebhook")
        assert_equal :auth, role_of(model, "issueToken"), "an OAuth token endpoint is not a payout"
      end

      def test_binds_roles_declared_through_a_callbacks_container
        model = AnalysisFixtures.model("cascade")

        assert_role model, :create, "submitPayout"
        assert_role model, :status, "getPayout"
        assert_equal :callback, role_of(model, "payoutCallback")
      end

      def test_a_collection_read_never_wins_the_status_role
        model = AnalysisFixtures.model("cascade")

        assert_equal :unknown, role_of(model, "listPayouts"),
          "GET /v3/payouts returns a page of payouts, not the state of one"
      end

      def test_binds_roles_without_any_operation_ids_or_tags
        model = AnalysisFixtures.model("steppepay")

        assert_role model, :create, "post_transfers"
        assert_role model, :status, "getTransfer"
        assert_equal :follow_up, role_of(model, "post_transfers_transfer_id_confirm")
        refute_role model, :cancel
      end

      # ----------------------------------------------------------- real specs

      def test_refuses_to_invent_a_create_when_the_document_has_none
        model = AnalysisFixtures.model("paypal")

        refute_role model, :create
        assert_equal :unknown, role_of(model, "find.eligible.methods"),
          "a lookup that returns eligible methods creates nothing"
        assert_equal %i[create status], diagnostics_for(model, "ROLE-UNRESOLVED-001")
          .map { |entry| entry.details[:role] }
      end

      def test_records_an_unresolved_role_in_provenance
        model = AnalysisFixtures.model("paypal")
        record = model.provenance.find { |entry| entry.rule == "ROLE-CREATE-001" }

        refute_nil record
        assert_equal :unresolved, record.decision
        assert_equal :create, record.evidence[:role]
      end

      def test_still_binds_cancel_when_create_and_status_are_unresolved
        model = AnalysisFixtures.model("paypal")

        refute_role model, :status
        assert_role model, :cancel, "authorizations.void"
      end

      # PayPal exposes authorizations, captures and refunds as separate
      # lifecycles, and this document creates none of them. A cancellation on an
      # authorization is evidence about that resource only; it cannot justify
      # publishing authorizations.get as the one global fetch_status operation.
      def test_refuses_to_choose_one_of_several_createless_resource_readers
        model = AnalysisFixtures.model("paypal")
        unresolved = diagnostics_for(model, "ROLE-UNRESOLVED-001")
          .find { |entry| entry.details[:role] == :status }

        refute_nil unresolved
        assert_equal :multiple_resources_without_create, unresolved.details[:reason]
        assert_equal [
          "/v2/payments/authorizations",
          "/v2/payments/captures",
          "/v2/payments/refunds",
        ], unresolved.details[:candidates].map { |candidate| candidate[:resource] }
        assert_empty diagnostics_for(model, "ROLE-ASSIGNED-001").select { |entry| entry.details[:role] == :status }
      end

      def test_prefers_the_payment_resource_over_an_unrelated_created_resource
        model = AnalysisFixtures.model("yookassa")

        assert_role model, :create, "post_payments"
        assert_equal :unknown, role_of(model, "post_deals"),
          "POST /deals carries neither an amount nor a recipient"
        assert_role model, :status, "get_payments_payment_id"
        assert_role model, :cancel, "post_payments_payment_id_cancel"
      end

      def test_a_capture_step_is_not_a_cancellation
        model = AnalysisFixtures.model("yookassa")

        assert_equal :follow_up, role_of(model, "post_payments_payment_id_capture")
      end

      def test_a_webhook_registration_endpoint_is_not_a_callback
        model = AnalysisFixtures.model("yookassa")

        assert_equal :unknown, role_of(model, "post_webhooks"),
          "POST /webhooks registers where notifications go; it does not deliver one"
        refute model.mappings[:webhook][:supported]
      end

      def test_prefers_the_resource_creation_over_a_bulk_action_on_that_resource
        model = AnalysisFixtures.model("adyen_transfer")

        assert_role model, :create, "post-transfers"
        assert_equal :follow_up, role_of(model, "post-transfers-approve")
        assert_role model, :status, "get-transfers-id"
        assert_role model, :cancel, "post-transfers-cancel"
      end

      def test_prefers_the_payout_over_a_detail_storing_variant
        model = AnalysisFixtures.model("adyen_payout")

        assert_role model, :create, "post-payout"
        assert_role model, :cancel, "post-declineThirdParty"
        refute_role model, :status
        assert_includes diagnostics_for(model, "ROLE-UNRESOLVED-001").map(&:message), <<~MESSAGE.strip
          No operation is eligible for role=status
        MESSAGE
      end

      # ----------------------------------------------------- resolution rules

      def test_awards_each_contract_role_to_exactly_one_operation
        AnalysisFixtures::SPECS.each_key do |key|
          model = AnalysisFixtures.model(key)
          %i[create status cancel].each { |role| operation_for_role(model, role) }
        end
      end

      def test_reports_the_winning_evidence_for_every_bound_role
        model = AnalysisFixtures.model("novapay")
        assigned = diagnostics_for(model, "ROLE-ASSIGNED-001")

        assert_equal %w[create cancel status], assigned.map { |entry| entry.details[:role].to_s }
        create = assigned.first
        assert_equal "#/paths/~1payouts/post", create.pointer
        assert_operator create.details[:score], :>, 0
        assert_equal 3, create.details[:signals][:request_recipient]
      end

      def test_carries_the_decision_into_operation_provenance
        model = AnalysisFixtures.model("novapay")
        operation = model.operations.find { |candidate| candidate.role == :create }
        record = operation.provenance.find { |entry| entry.rule == "ROLE-CREATE-001" }

        refute_nil record
        assert_equal :inferred, record.decision
        assert_equal "#/paths/~1payouts/post", record.source.pointer
        assert_equal 4, record.evidence[:request_money]
      end

      def test_direction_provenance_stays_first
        model = AnalysisFixtures.model("novapay")

        model.operations.each do |operation|
          assert_match(/\A(?:DIR-|OPENAPI-WEBHOOK)/, operation.provenance.first.rule,
            "#{operation.id} must keep its direction record in front")
        end
      end

      def test_reports_a_tie_broken_by_document_order
        model = AnalysisFixtures.model("yookassa")
        contested = diagnostics_for(model, "ROLE-AMBIGUOUS-001").find { |entry| entry.details[:role] == :create }

        refute_nil contested, "POST /payments and POST /payouts are equally good candidates"
        assert_equal "post_payments", contested.details[:selected]
        assert_equal "post_payouts", contested.details[:contender]
        assert_equal 0, contested.details[:margin]
        assert_equal :error, contested.severity
      end

      def test_ties_record_the_earlier_candidate_but_remain_release_blocking
        spec = <<~YAML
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
                        required: [amount, recipient]
                        properties:
                          amount: { type: string }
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
                        required: [amount, recipient]
                        properties:
                          amount: { type: string }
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

        AnalysisFixtures.analyze_source(spec) do |model|
          assert_role model, :create, "createAlpha"
          contested = diagnostics_for(model, "ROLE-AMBIGUOUS-001").first
          refute_nil contested
          assert_equal 0, contested.details[:margin]
          assert_equal :error, contested.severity
        end
      end

      # The only item read in a large document wins the status role by having
      # no competition, not by reading the created resource. Binding it anyway
      # compiles the wrong state machine and reports nothing, so the classifier
      # refuses instead.
      def test_refuses_a_status_endpoint_that_reads_another_resource
        spec = <<~YAML
          openapi: 3.0.3
          info: { title: Unrelated, version: "1.0" }
          servers: [{ url: https://api.example }]
          tags: [{ name: platform }]
          paths:
            /payouts/create:
              post:
                operationId: createPayout
                tags: [platform]
                summary: Create a payout
                requestBody:
                  content:
                    application/json:
                      schema:
                        type: object
                        required: [amount, recipient]
                        properties:
                          amount: { type: string }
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
            /consents/{consentId}:
              get:
                operationId: getConsent
                tags: [platform]
                summary: Retrieve a consent
                parameters:
                  - { name: consentId, in: path, required: true, schema: { type: string } }
                responses:
                  '200':
                    description: ok
                    content:
                      application/json:
                        schema:
                          type: object
                          properties:
                            consent_id: { type: string }
                            status: { type: string, enum: [ACTIVE, REVOKED] }
        YAML

        AnalysisFixtures.analyze_source(spec) do |model|
          assert_role model, :create, "createPayout"
          refute_role model, :status
          assert_equal :unknown, role_of(model, "getConsent")
          diagnostic = diagnostics_for(model, "ROLE-STATUS-UNRELATED-001").first
          refute_nil diagnostic, "a shared tag is not evidence that the two speak about one resource"
          assert_equal :error, diagnostic.severity
          assert_equal "getConsent", diagnostic.details[:rejected]
          assert_empty diagnostics_for(model, "ROLE-UNRESOLVED-001")
          refute_includes model.mappings[:statuses].keys, "ACTIVE"
        end
      end

      def test_a_post_without_any_money_evidence_is_never_a_create
        spec = <<~YAML
          openapi: 3.0.3
          info: { title: Metadata, version: "1.0" }
          servers: [{ url: https://api.example }]
          paths:
            /customers:
              post:
                operationId: createCustomer
                summary: Create a customer
                requestBody:
                  content:
                    application/json:
                      schema:
                        type: object
                        properties:
                          locale: { type: string }
                responses:
                  '201':
                    description: created
                    content:
                      application/json:
                        schema:
                          type: object
                          properties:
                            id: { type: string }
                            status: { type: string, enum: [open] }
        YAML

        AnalysisFixtures.analyze_source(spec) do |model|
          refute_role model, :create
          assert_equal :unknown, role_of(model, "createCustomer")
        end
      end

      def test_a_status_only_api_can_bind_one_reader_but_not_two_resource_families
        one_reader = <<~YAML
          openapi: 3.0.3
          info: { title: One reader, version: "1.0" }
          paths:
            /transfers/{transfer_id}:
              get:
                operationId: getTransfer
                parameters:
                  - { name: transfer_id, in: path, required: true, schema: { type: string } }
                responses:
                  '200':
                    description: ok
                    content:
                      application/json:
                        schema:
                          type: object
                          properties:
                            id: { type: string }
                            status: { type: string, enum: [pending, completed] }
        YAML

        AnalysisFixtures.analyze_source(one_reader) do |model|
          assert_role model, :status, "getTransfer"
        end

        two_readers = one_reader.sub(/^paths:\n/, <<~YAML)
          paths:
            /refunds/{refund_id}:
              get:
                operationId: getRefund
                parameters:
                  - { name: refund_id, in: path, required: true, schema: { type: string } }
                responses:
                  '200':
                    description: ok
                    content:
                      application/json:
                        schema:
                          type: object
                          properties:
                            id: { type: string }
                            status: { type: string, enum: [pending, completed] }
        YAML

        AnalysisFixtures.analyze_source(two_readers) do |model|
          refute_role model, :status
          diagnostic = diagnostics_for(model, "ROLE-UNRESOLVED-001")
            .find { |entry| entry.details[:role] == :status }
          assert_equal :multiple_resources_without_create, diagnostic.details[:reason]
        end
      end

      # ------------------------------------------------------------ vocabulary

      # A draft is a record filed for a later approval and a bulk submission
      # carries many payments where the contract creates one. Both carry every
      # other create signal - POST to a collection, amount, recipient, 201, an
      # identifier and a status back - so without a vocabulary for them the
      # document's wordier product outranks the plain payment beside it.
      # bunq and revolut_business do exactly this with drafts; yapily does it
      # with a bulk payment.
      DEFERRED_SIBLINGS = <<~YAML
        openapi: 3.0.3
        info: { title: Rails, version: "1.0" }
        servers: [{ url: https://api.example }]
        paths:
          /%<first>s:
            post:
              operationId: %<first_id>s
              summary: %<first_summary>s
              requestBody:
                content:
                  application/json:
                    schema:
                      type: object
                      required: [amount, recipient]
                      properties:
                        amount: { type: string }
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
          /%<second>s:
            post:
              operationId: %<second_id>s
              summary: %<second_summary>s
              requestBody:
                content:
                  application/json:
                    schema:
                      type: object
                      required: [amount, recipient]
                      properties:
                        amount: { type: string }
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

      DRAFT_FIRST = {
        first: "draft-payments", first_id: "createDraftPayment", first_summary: "Create a draft payment",
        second: "payments", second_id: "createPayment", second_summary: "Create a payment"
      }.freeze
      BULK_FIRST = {
        first: "bulk-payments", first_id: "createBulkPayment", first_summary: "Create a bulk payment",
        second: "payments", second_id: "createPayment", second_summary: "Create a payment"
      }.freeze

      def test_a_draft_payment_never_outranks_the_payment_beside_it
        assert_deferred_loses(DRAFT_FIRST, "createDraftPayment", "draft")
      end

      def test_a_bulk_submission_never_outranks_the_single_payment_beside_it
        assert_deferred_loses(BULK_FIRST, "createBulkPayment", "bulk")
      end

      # The penalty has to come from the operation's own words, not from where
      # the document happens to list it.
      def test_the_deferred_penalty_does_not_depend_on_path_order
        [DRAFT_FIRST, BULK_FIRST].each do |ordering|
          swapped = {
            first: ordering[:second], first_id: ordering[:second_id], first_summary: ordering[:second_summary],
            second: ordering[:first], second_id: ordering[:first_id], second_summary: ordering[:first_summary]
          }
          AnalysisFixtures.analyze_source(format(DEFERRED_SIBLINGS, **swapped)) do |model|
            assert_role model, :create, "createPayment"
            assert_empty diagnostics_for(model, "ROLE-AMBIGUOUS-001").select { |entry| entry.details[:role] == :create },
              "the single payment must win by more than the ambiguity margin from either position"
          end
        end
      end

      # A document whose only creation is a batch still has a creation: the
      # penalty separates siblings, it does not disqualify.
      def test_a_lone_deferred_creation_still_wins_the_role
        lone = <<~YAML
          openapi: 3.0.3
          info: { title: Batch only, version: "1.0" }
          servers: [{ url: https://api.example }]
          paths:
            /bulk-payments:
              post:
                operationId: createBulkPayment
                summary: Create a bulk payment
                requestBody:
                  content:
                    application/json:
                      schema:
                        type: object
                        required: [amount, recipient]
                        properties:
                          amount: { type: string }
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
            /bulk-payments/{id}:
              get:
                operationId: getBulkPayment
                summary: Bulk payment status
                parameters:
                  - { name: id, in: path, required: true, schema: { type: string } }
                responses:
                  '200':
                    description: ok
                    content:
                      application/json:
                        schema:
                          type: object
                          properties:
                            id: { type: string }
                            status: { type: string, enum: [pending, completed] }
        YAML

        AnalysisFixtures.analyze_source(lone) do |model|
          assert_role model, :create, "createBulkPayment"
        end
      end

      # `lexicon: 3` is a number a reviewer has to take on faith; the word that
      # produced it is a number they can check against the specification.
      def test_the_report_names_the_words_each_lexicon_signal_matched
        model = AnalysisFixtures.model("novapay")
        create = diagnostics_for(model, "ROLE-ASSIGNED-001").find { |entry| entry.details[:role] == :create }

        assert_includes create.details[:matched][:lexicon], "create"
        assert_includes create.details[:matched][:lexicon], "payout"
        refute create.details[:matched].key?(:anti_lexicon)
        assert create.details[:runners_up].all? { |runner| runner.key?(:matched) }
      end

      def test_an_exact_tie_remains_release_blocking_after_paths_are_reordered
        path = File.join(AnalysisFixtures::ROOT, AnalysisFixtures::SPECS.fetch("yookassa"))
        document = Ingestion::Loader.call(path).document
        reordered = document.merge("paths" => document.fetch("paths").to_a.reverse.to_h)
        model = Analyzer.new(document: reordered, source_path: path, provider_name: "yookassa").call
        contested = diagnostics_for(model, "ROLE-AMBIGUOUS-001").find { |entry| entry.details[:role] == :create }

        refute_nil contested
        assert_equal "post_payouts", contested.details[:selected]
        assert_equal "post_payments", contested.details[:contender]
        assert_equal 0, contested.details[:margin]
        assert_equal :error, contested.severity
      end

      private

      # A create and its status read over one shared body shape. The evidence
      # fields go last, which is where a document that grew field by field puts
      # them.
      def payout_document(request:, response:)
        body = ->(properties) { { "content" => { "application/json" => { "schema" => { "type" => "object", "properties" => properties } } } } }
        {
          "openapi" => "3.0.3",
          "info" => { "title" => "Wide", "version" => "1" },
          "paths" => {
            "/payouts" => {
              "post" => {
                "operationId" => "createPayout",
                "summary" => "Create a payout",
                "requestBody" => body.call(request).merge("required" => true),
                "responses" => { "201" => body.call(response).merge("description" => "created") }
              }
            },
            "/payouts/{payout_id}" => {
              "get" => {
                "operationId" => "getPayoutStatus",
                "summary" => "Get payout status",
                "parameters" => [
                  { "name" => "payout_id", "in" => "path", "required" => true, "schema" => { "type" => "string" } }
                ],
                # A fresh copy: the parser refuses YAML aliases, which is what
                # dumping the same object twice would emit.
                "responses" => { "200" => body.call(Marshal.load(Marshal.dump(response))).merge("description" => "ok") }
              }
            }
          }
        }
      end

      def padding(count, prefix)
        (0...count).to_h { |index| ["#{prefix}_#{index}", { "type" => "string" }] }
      end

      def assert_deferred_loses(ordering, deferred_id, stem)
        AnalysisFixtures.analyze_source(format(DEFERRED_SIBLINGS, **ordering)) do |model|
          assert_role model, :create, "createPayment"
          assert_equal :unknown, role_of(model, deferred_id)
          runner = diagnostics_for(model, "ROLE-ASSIGNED-001")
            .find { |entry| entry.details[:role] == :create }
            .details[:runners_up]
            .find { |candidate| candidate[:operation] == deferred_id }

          refute_nil runner
          assert_equal [stem], runner[:matched][:deferred]
        end
      end
    end
  end
end
