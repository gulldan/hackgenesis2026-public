# frozen_string_literal: true

require_relative "test_helper"

class SafetyRulesTest < Minitest::Test
  # --- 1. idempotency ---------------------------------------------------

  def test_optional_idempotency_key_with_a_stable_derivation_is_a_warning
    finding = SafetyFixtures.finding("novapay", "PAY-IDEMP-001")

    assert_equal :warn, finding.status
    assert_includes finding.message, "optional"
    assert_includes SafetyFixtures.evidence_text(finding), "required: false"
    assert_includes SafetyFixtures.evidence_text(finding), "uuid5"
    assert_includes SafetyFixtures.evidence_text(finding), "operation.id"
    assert_equal "#/paths/~1payouts/post/parameters/0", finding.pointer
  end

  def test_mandatory_idempotency_key_passes
    finding = SafetyFixtures.finding("fintrail", "PAY-IDEMP-001")

    assert_equal :pass, finding.status
    assert_includes SafetyFixtures.evidence_text(finding), "required: true"
  end

  def test_absent_idempotency_key_with_no_automatic_retry_requires_manual_review
    finding = SafetyFixtures.finding("steppepay", "PAY-IDEMP-001")

    assert_equal :warn, finding.status
    assert_includes finding.message, "POST /transfers"
    assert_includes finding.message, "never retried automatically"
    assert_includes finding.remediation, "Residual risk"
    assert_includes SafetyFixtures.evidence_text(finding), 'retry_policy="never"'
    assert_includes SafetyFixtures.evidence_text(finding), 'unknown_outcome="reconcile"'
  end

  def test_persistent_claim_and_at_most_once_dispatch_are_required_for_a_headerless_pass
    compilation = SafetyFixtures.compilation("steppepay")
    create = compilation.mir.procedure(:create_request)
    instructions = create.instructions.map do |instruction|
      next instruction unless instruction.opcode == :http_request && instruction.result == "%response"

      outcome = instruction.arguments.fetch(:unknown_outcome).merge(
        persistent_dispatch_claim: true,
        at_most_once_guarantee: true
      )
      instruction.with(arguments: instruction.arguments.merge(unknown_outcome: outcome))
    end
    procedure = create.with(instructions: instructions)
    program = compilation.mir.with(
      procedures: compilation.mir.procedures.map { |candidate| candidate.name == :create_request ? procedure : candidate }
    )
    finding = PayCompiler::Safety::Rules::IdempotencyKey.new.call(compilation.with(mir: program))

    assert_equal :pass, finding.status
    assert_includes finding.message, "persistent dispatch claim"
    assert_includes finding.message, "at-most-once"
  end

  # --- 2. final status rollback -----------------------------------------

  def test_a_callback_latch_leaves_only_polling_rollback_as_a_warning
    finding = SafetyFixtures.finding("novapay", "PAY-FINAL-001")

    assert_equal :warn, finding.status
    assert_includes finding.message, "status poll"
    evidence = SafetyFixtures.evidence_text(finding)
    assert_includes evidence, "approved=final_success"
    assert_includes evidence, "rejected=final_failure"
    assert_includes evidence, "in_progress"
    assert_includes evidence, "delegates to the profile's atomic transition"
    assert_includes evidence, "reads the profile-bound `operation.status`"
    assert_includes finding.remediation, "Stop polling"
  end

  def test_a_provider_without_callbacks_only_risks_a_poll_regression
    finding = SafetyFixtures.finding("steppepay", "PAY-FINAL-001")

    assert_equal :warn, finding.status
    assert_includes finding.message, "status poll"
    assert_includes SafetyFixtures.evidence_text(finding), "process_callback is lowered to `unsupported`"
  end

  # One evidence list cannot both cite the compiled snapshot guard and deny
  # that any guard exists; a reviewer who reads both lines learns nothing.
  def test_the_poll_evidence_never_denies_the_guard_it_has_just_cited
    evidence = SafetyFixtures.evidence_text(SafetyFixtures.finding("novapay", "PAY-FINAL-001"))

    assert_includes evidence, "reads the profile-bound `operation.status`"
    refute_includes evidence, "contains no guard on operation.status"
    refute_includes evidence, "never reads the operation's current status"
    refute_includes evidence, "no arm reads the operation's current status"
  end

  # An integration with no callback and no poll has no surface that can write
  # a status at all. That is not a rule this build satisfies; it is a rule
  # this build never reaches.
  def test_a_build_with_no_status_surface_is_not_applicable_rather_than_passing
    finding = PayCompiler::Safety::Rules::FinalStatusRollback.new.call(without_status_surfaces("steppepay"))

    assert_equal :not_applicable, finding.status
    assert_equal "N/A", finding.label
    assert_includes finding.message, "no compiled surface"
  end

  # --- 3. unsigned callbacks --------------------------------------------

  # The target platform hands process_callback the parsed body, so the bytes
  # the signature covers are verified only when a caller supplies them. That
  # is a residual a human accepts, named as such - not a pass, not a hole.
  def test_a_verified_fail_closed_callback_on_a_parsed_delivery_platform_is_a_named_residual
    finding = SafetyFixtures.finding("novapay", "PAY-SIGN-001")

    assert_equal :warn, finding.status
    assert_includes finding.message, "verified only when the delivery carries the raw request bytes"
    assert_includes finding.message, "parsed JSON"
    assert_includes finding.remediation, "raw_body"
    evidence = SafetyFixtures.evidence_text(finding)
    assert_includes evidence, "verify_signature"
    assert_includes evidence, "!crypto !raises"
    assert_includes evidence, "at instruction 0"
    assert_includes evidence, "the first body read is `extract` at instruction 1"
  end

  def test_a_provider_without_webhooks_gets_a_meaningful_verdict
    finding = SafetyFixtures.finding("steppepay", "PAY-SIGN-001")

    assert_equal :not_applicable, finding.status
    assert_includes finding.message, "no inbound callback"
    assert_includes SafetyFixtures.evidence_text(finding), "fetch_status"
  end

  # An integration that cannot receive a payment notification must not collect
  # a clean sheet on the three rules about receiving payment notifications.
  def test_the_callback_rules_are_not_applicable_and_are_not_counted_as_passes
    report = SafetyFixtures.report("steppepay")
    absent = report.findings.select { |finding| finding.message.include?("no inbound callback") }

    assert_equal %w[PAY-EVENT-001 PAY-REPLAY-001 PAY-SIGN-001], absent.map(&:code).sort
    absent.each do |finding|
      assert_equal :not_applicable, finding.status, finding.code
      assert_equal "N/A", finding.label, finding.code
      refute finding.pass?, finding.code
    end
    assert_equal absent.length, report.counts.fetch(:not_applicable)
    assert_equal report.findings.count(&:pass?), report.counts.fetch(:pass)
    assert_equal report.findings.length,
      report.counts.values.sum
  end

  def test_an_inbound_subscription_endpoint_is_not_treated_as_a_callback
    compilation = SafetyFixtures.compilation("steppepay")
    subscription = PayCompiler::Domain::HIR::Operation.new(
      id: "registerWebhook", method: "POST", path: "/webhooks", direction: :inbound,
      role: :unknown, summary: "Register webhook", parameters: [], request_schema: {},
      responses: {}, auth: [], source: PayCompiler::Domain::Source.new(path: "spec.yaml", pointer: "#/paths/~1webhooks/post")
    )

    finding = PayCompiler::Safety::Rules::CallbackSignature.new.call(
      compilation.with(operations: compilation.operations + [subscription])
    )

    assert_equal :not_applicable, finding.status
    assert_includes finding.message, "no inbound callback"
  end

  # Transport credentials plus a body signature is the strong case: the rule
  # still passes, and the evidence names both instructions.
  def test_a_transport_credential_beside_a_signature_keeps_the_same_parsed_delivery_residual
    finding = SafetyFixtures.finding("tollgate", "PAY-SIGN-001")

    assert_equal :warn, finding.status
    assert_includes finding.message, "parsed JSON"
    evidence = SafetyFixtures.evidence_text(finding)
    assert_includes evidence, "verify_inbound_auth(scheme: \"basic\", header: payload.headers[\"Authorization\"])"
    assert_includes evidence, "!crypto !raises"
  end

  # With the signature gone, the credential still authenticates the sender and
  # nothing authenticates the bytes. That is a residual risk a human accepts,
  # not a live hole - and not a clean bill of health either.
  def test_a_transport_credential_without_a_signature_is_a_warning_with_the_residual_named
    finding = PayCompiler::Safety::Rules::CallbackSignature.new.call(without_callback_signature("tollgate"))

    assert_equal :warn, finding.status
    assert_includes finding.message, "transport credentials (basic in Authorization)"
    assert_includes finding.message, "no signature binds that secret to the body"
    assert_includes finding.message, "a captured credential replays any payload"
    assert_includes finding.remediation, "Accept the residual risk explicitly"
    assert_includes SafetyFixtures.evidence_text(finding), "verify_inbound_auth"
  end

  # Nothing verifies at all: no credential, no signature. Still a failure.
  def test_a_callback_with_neither_credential_nor_signature_fails
    finding = PayCompiler::Safety::Rules::CallbackSignature.new.call(
      without_callback_signature("tollgate", drop_inbound_auth: true)
    )

    assert_equal :fail, finding.status
    assert_includes finding.message, "accepts unsigned notifications"
  end

  def test_an_unresolved_signature_algorithm_or_encoding_fails_closed
    finding = SafetyFixtures.finding("cascade", "PAY-SIGN-001")

    assert_equal :fail, finding.status
    assert_includes finding.message, "algorithm or encoding could not be resolved"
  end

  def test_hmac_auto_encoding_is_not_a_production_signature_contract
    compilation = SafetyFixtures.compilation("novapay")
    callback = compilation.mir.procedure(:process_callback)
    instructions = callback.instructions.map do |instruction|
      next instruction unless instruction.opcode == :verify_signature

      instruction.with(arguments: instruction.arguments.merge(encoding: "auto"))
    end
    program = compilation.mir.with(
      procedures: compilation.mir.procedures.map do |procedure|
        procedure.name == :process_callback ? callback.with(instructions: instructions) : procedure
      end
    )

    finding = PayCompiler::Safety::Rules::CallbackSignature.new.call(compilation.with(mir: program))

    assert_equal :fail, finding.status
    assert_includes finding.message, "algorithm or encoding could not be resolved"
  end

  # --- 4. replay --------------------------------------------------------

  def test_an_unresolved_timestamped_signature_does_not_claim_freshness_enforcement
    finding = SafetyFixtures.finding("cascade", "PAY-REPLAY-001")

    assert_equal :pass, finding.status
    assert_includes finding.message, "atomically deduplicates"
    evidence = SafetyFixtures.evidence_text(finding)
    assert_includes evidence, "5-minute acceptance window"
    assert_includes evidence, "no timestamp, window or nonce is checked"
  end

  def test_a_body_only_signature_with_atomic_delivery_deduplication_passes
    finding = SafetyFixtures.finding("novapay", "PAY-REPLAY-001")

    assert_equal :pass, finding.status
    assert_includes finding.message, "atomically deduplicates"
    assert_includes SafetyFixtures.evidence_text(finding), "payload.raw_body"
    assert_includes SafetyFixtures.evidence_text(finding), "deduplicate_delivery"
  end

  def test_jws_tolerance_argument_is_not_treated_as_an_enforced_freshness_window
    verification = Struct.new(:arguments).new(
      { algorithm: "jws-rs256", material: "timestamp.raw_body", tolerance: 300 }
    )

    refute PayCompiler::Safety::Rules::CallbackReplay.new.send(:window_enforced?, verification)
  end

  def test_replay_is_not_applicable_without_a_callback
    finding = SafetyFixtures.finding("steppepay", "PAY-REPLAY-001")

    assert_equal :not_applicable, finding.status
    assert_includes finding.message, "no notification to replay"
  end

  # --- 5. money ---------------------------------------------------------

  def test_minor_unit_conversion_is_explicit_and_decimal
    finding = SafetyFixtures.finding("novapay", "PAY-MONEY-001")

    assert_equal :pass, finding.status
    evidence = SafetyFixtures.evidence_text(finding)
    assert_includes evidence, "Money<RUB,major,decimal>"
    assert_includes evidence, "Money<RUB,minor,integer>"
    assert_includes evidence, "exact: true"
    refute_includes evidence, "rounding: half_even"
    assert_includes evidence, "folded to 1000"
    assert_includes finding.message, "have an inverse"
  end

  def test_runtime_currency_table_is_bound_by_the_profile_currency_path
    finding = SafetyFixtures.finding("cascade", "PAY-MONEY-001")

    assert_equal :pass, finding.status
    assert_includes finding.message, "have an inverse"
    assert_includes SafetyFixtures.evidence_text(finding), "runtime exponent"
    assert_includes SafetyFixtures.evidence_text(finding), "operation.currency"
    assert_includes SafetyFixtures.evidence_text(finding), "bound"
  end

  def test_whole_unit_providers_reject_inexact_values_instead_of_rounding
    finding = SafetyFixtures.finding("steppepay", "PAY-MONEY-001")

    assert_equal :pass, finding.status
    refute_includes finding.message, "rounded away"
    assert_includes SafetyFixtures.evidence_text(finding), "round_integer"
    assert_includes SafetyFixtures.evidence_text(finding), "exact: true"
  end

  def test_an_unbound_money_like_extract_does_not_prove_an_inverse
    compilation = SafetyFixtures.compilation("novapay")
    program = compilation.mir.with(procedures: compilation.mir.procedures.map do |procedure|
      instructions = procedure.instructions.map do |item|
        if item.opcode == :http_request && procedure.name == :fetch_status
          item.with(arguments: item.arguments.merge(response_paths: item.arguments.fetch(:response_paths).except(:amount)))
        elsif item.opcode == :atomic_transition
          item.with(arguments: item.arguments.except(:provider_amount))
        else
          item
        end
      end
      if procedure.name == :fetch_status
        instructions += [PayCompiler::IR::Instruction.new(result: "%unbound_value", opcode: :extract, arguments: { path: "value", input: "%response" })]
      end
      procedure.with(instructions: instructions)
    end)
    finding = PayCompiler::Safety::Rules::MoneyConversion.new.call(compilation.with(mir: program))
    assert_equal :warn, finding.status
    assert_includes finding.message, "converted towards the provider only"
  end

  # --- 6. event / status agreement --------------------------------------

  def test_asymmetric_vocabularies_pass_when_event_status_agreement_is_enforced
    finding = SafetyFixtures.finding("novapay", "PAY-EVENT-001")

    assert_equal :pass, finding.status
    assert_includes finding.message, "enforces event/status agreement"
    evidence = SafetyFixtures.evidence_text(finding)
    assert_includes evidence, "payout.processing"
    assert_includes evidence, "never reads the event into the decision"
    assert_includes evidence, "rejects a delivery unless its event suffix agrees"
  end

  def test_a_single_state_vocabulary_passes
    finding = SafetyFixtures.finding("cascade", "PAY-EVENT-001")

    assert_equal :pass, finding.status
    assert_includes finding.message, "single state vocabulary"
  end

  # --- 7. retries -------------------------------------------------------

  def test_retry_classes_and_published_backoff_hint_are_compiled
    finding = SafetyFixtures.finding("novapay", "PAY-RETRY-001")

    assert_equal :pass, finding.status
    assert_includes finding.message, "distinct actions"
    evidence = SafetyFixtures.evidence_text(finding)
    assert_includes evidence, "429 -> backoff"
    assert_includes evidence, "500 -> reconcile"
    assert_includes evidence, "422 -> reject"
    assert_includes evidence, "reads the published backoff hint"
  end

  def test_a_published_rate_limit_reset_is_recognised
    finding = SafetyFixtures.finding("cascade", "PAY-RETRY-001")

    assert_equal :pass, finding.status
    assert_includes SafetyFixtures.evidence_text(finding), "X-RateLimit-Reset"
    assert_includes SafetyFixtures.evidence_text(finding), "reads the published backoff hint"
  end

  def test_no_declared_retryable_response_is_reported
    finding = SafetyFixtures.finding("steppepay", "PAY-RETRY-001")

    assert_equal :warn, finding.status
    assert_includes finding.message, "no retry-safe failure"
  end

  def test_clean_classification_without_a_published_hint_passes
    finding = SafetyFixtures.finding("fintrail", "PAY-RETRY-001")

    assert_equal :pass, finding.status
  end

  def test_a_blind_server_error_retry_fails_the_audit
    compilation = SafetyFixtures.compilation("novapay")
    create = compilation.mir.procedure(:create_request)
    procedure = create.with(
      terminator: create.terminator.with(targets: create.terminator.targets.merge("500" => "retry"))
    )
    program = compilation.mir.with(
      procedures: compilation.mir.procedures.map { |candidate| candidate.name == :create_request ? procedure : candidate }
    )

    finding = PayCompiler::Safety::Rules::RetryClassification.new.call(compilation.with(mir: program))

    assert_equal :fail, finding.status
    assert_includes finding.message, "blind retry"
    assert_includes finding.remediation, "reconcile"
  end

  # --- 8. error vocabulary ----------------------------------------------

  def test_codes_used_by_examples_but_missing_from_the_enum_are_reported
    finding = SafetyFixtures.finding("novapay", "PAY-ERRMAP-001")

    assert_equal :warn, finding.status
    %w[not_found invalid_status unauthorized].each do |code|
      assert_includes finding.message, code
    end
    evidence = SafetyFixtures.evidence_text(finding)
    assert_includes evidence, "#/components/schemas/PayoutError/properties/code/enum"
    assert_includes evidence, "default arm `_ -> unknown`"
    assert_includes evidence, "#/paths/~1payouts~1{payout_id}/get/responses/404/content/application~1json/example"
  end

  def test_a_free_form_error_code_is_reported_as_open
    finding = SafetyFixtures.finding("steppepay", "PAY-ERRMAP-001")

    assert_equal :warn, finding.status
    assert_includes finding.message, "free-form"
  end

  def test_a_closed_vocabulary_with_a_fallback_passes
    finding = SafetyFixtures.finding("fintrail", "PAY-ERRMAP-001")

    assert_equal :pass, finding.status
  end

  def test_non_reference_walk_does_not_expand_all_of_component_aliases
    schemas = {
      "Error" => { "properties" => { "code" => { "type" => "string", "enum" => ["known"] } } },
      "Alias" => { "allOf" => [{ "$ref" => "#/components/schemas/Error" }] }
    }
    hir = Data.define(:schemas).new(schemas: schemas)
    compilation = Data.define(:hir).new(hir: hir)
    walker = Class.new(PayCompiler::Safety::Rule) do
      def paths(compilation, schema, follow_refs:)
        entries = []
        each_property(compilation, schema, follow_refs: follow_refs) { |path, _node| entries << path }
        entries
      end
    end.new

    assert_empty walker.paths(compilation, schemas.fetch("Alias"), follow_refs: false)
    assert_equal [["code"]], walker.paths(compilation, schemas.fetch("Alias"), follow_refs: true)
  end

  # The specification declares both credentials, so the compiler cannot produce
  # the signature-less shape. Dropping the instruction from the lowered program
  # is how the rule is asked what it would say about a provider that has one.
  def without_callback_signature(provider, drop_inbound_auth: false)
    compilation = SafetyFixtures.compilation(provider)
    dropped = drop_inbound_auth ? %i[verify_signature verify_inbound_auth] : [:verify_signature]
    procedures = compilation.mir.procedures.map do |procedure|
      next procedure unless procedure.name == :process_callback

      procedure.with(instructions: procedure.instructions.reject { |item| dropped.include?(item.opcode) })
    end
    compilation.with(mir: compilation.mir.with(procedures: procedures))
  end

  # steppepay polls; a provider that neither polls nor receives callbacks is
  # the shape the rule must not call a pass. Lowering both surfaces to
  # `unsupported` is how the rule is asked about it.
  def without_status_surfaces(provider, also: [])
    compilation = SafetyFixtures.compilation(provider)
    unsupported = PayCompiler::IR::Instruction.new(
      result: nil, opcode: :unsupported, arguments: { reason: "test" }
    )
    dropped = %i[fetch_status process_callback] + Array(also)
    procedures = compilation.mir.procedures.map do |procedure|
      next procedure unless dropped.include?(procedure.name)

      procedure.with(instructions: [unsupported])
    end
    compilation.with(mir: compilation.mir.with(procedures: procedures))
  end

  def test_a_build_that_dispatches_on_nothing_cannot_pass_the_error_vocabulary_rule
    finding = PayCompiler::Safety::Rules::ErrorVocabularyCoverage.new.call(
      without_status_surfaces("steppepay", also: %i[create_request])
    )

    assert_equal :not_applicable, finding.status
    assert_includes finding.message, "dispatches on a provider answer"
  end

  # --- evidence discipline ----------------------------------------------

  def test_every_pointer_is_a_json_pointer_a_mir_reference_or_a_profile_reference
    SafetyFixtures::SPECS.each_key do |provider|
      SafetyFixtures.report(provider).findings.each do |finding|
        pointers = finding.evidence.map(&:pointer).compact + [finding.pointer].compact
        pointers.each do |pointer|
          assert_match(/\A(?:#\/|mir:|profile:)/, pointer, "#{provider} #{finding.code}: #{pointer}")
        end
      end
    end
  end
end
