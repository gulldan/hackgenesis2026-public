# frozen_string_literal: true

require_relative "test_helper"

# `request_method` is the logical action, not the HTTP verb. These tests pin
# what that means: the compiled table binds each action to the provider
# operation that performs it, check_conditions applies the preconditions of the
# selected action only, and an action nobody compiled is refused by name rather
# than answered with a create.
class RequestMethodDispatchTest < Minitest::Test
  def test_the_action_table_binds_each_role_to_the_operation_that_performs_it
    table = action_table

    assert_equal %w[cancel card create sbp status], table.actions.keys.sort
    create = table.actions.fetch("create")
    assert_equal "createPayout", create.fetch("operation_id")
    assert_equal "POST", create.fetch("http_method")
    assert_equal "/payouts", create.fetch("path")
    assert_nil create.fetch("payment_method")

    cancel = table.actions.fetch("cancel")
    assert_equal "cancelPayout", cancel.fetch("operation_id")
    assert_equal "POST", cancel.fetch("http_method")
    assert_equal "/payouts/{payout_id}/cancel", cancel.fetch("path")
    assert_equal({ "payout_id" => "%provider_id" }, cancel.fetch("path_bindings"))
    assert_equal ["provider_operation_id"], cancel.fetch("preconditions")
  end

  # The payment methods the gateway declares are logical actions of their own:
  # the platform asks for one, and the request carries it.
  def test_declared_payment_methods_become_actions
    table = action_table

    assert_equal %w[card sbp], table.payment_methods
    assert_equal "sbp", table.actions.fetch("sbp").fetch("payment_method")
    assert_equal "createPayout", table.actions.fetch("sbp").fetch("operation_id")
    assert_includes table.actions.fetch("sbp").fetch("preconditions"), "payment_method"
    refute_includes table.actions.fetch("create").fetch("preconditions"), "payment_method"
  end

  def test_an_operation_id_and_the_status_synonym_are_accepted_as_aliases
    assert_equal "cancel", action_table.aliases.fetch("cancelPayout")
    assert_equal "status", action_table.aliases.fetch("check")
  end

  # The platform's gateway calls a card payout `p2p`; the target profile says
  # so, and only a provider that declares card gets the alias.
  def test_the_platform_gateway_method_names_from_the_profile_are_aliases
    assert_equal "card", action_table.aliases.fetch("p2p")

    with_generated_service do |service|
      operation = valid_operation.merge(payout_requisite: { card_number: "4111111111111111", phone: "79001234567" })

      assert service.check_conditions(operation, "p2p").ok?
      assert_equal "card", service.send(:build_request_payload, operation, "card").dig("recipient", "type")
    end
  end

  def test_create_request_sends_a_cancel_to_the_cancel_endpoint
    with_generated_service do |service|
      calls = record_requests(service, "200", cancelled_body)
      operation = valid_operation.merge(provider_operation_id: "np-1")

      result = service.create_request(operation, "cancel")

      assert result.ok?, result.to_s
      assert_equal 1, calls.length
      assert_equal ["POST", "/payouts/np-1/cancel"], calls.first.values_at(:method, :path)
      assert_nil calls.first.fetch(:payload), "a cancellation addresses an operation, it does not send one"
      assert_equal "rejected", result[:status]
    end
  end

  def test_the_default_request_method_still_creates
    with_generated_service do |service|
      calls = record_requests(service, "201", created_body)

      result = service.create_request(valid_operation)

      assert result.ok?, result.to_s
      assert_equal ["POST", "/payouts"], calls.first.values_at(:method, :path)
      assert_equal "in_progress", result[:status]
    end
  end

  def test_an_unknown_request_method_is_refused_by_name_and_sends_nothing
    with_generated_service do |service|
      calls = record_requests(service, "201", created_body)

      result = service.create_request(valid_operation, "wire_transfer")

      refute result.ok?
      assert_equal "provider.unsupported_request_method", result.message
      assert_equal "unprocessable_entity", result.status
      assert_includes result[:supported], "cancel"
      assert_includes result[:supported], "create"
      assert_empty calls, "an unrecognised action must not fall through to a create"

      conditions = service.check_conditions(valid_operation, "wire_transfer")
      refute conditions.ok?
      assert_equal "provider.unsupported_request_method", conditions.message
    end
  end

  # An external caller can put anything in request_method, so the refusal
  # fingerprints the value instead of echoing it back.
  def test_an_unrecognised_request_method_is_not_echoed_back
    with_generated_service do |service|
      record_requests(service, "201", created_body)

      result = service.create_request(valid_operation, "../../etc/passwd")

      refute result.ok?
      refute_includes result.to_s, "etc/passwd"
    end
  end

  def test_check_conditions_applies_only_the_preconditions_of_the_selected_action
    with_generated_service do |service|
      addressed = { id: "op_cancel", provider_operation_id: "np-1" }

      assert service.check_conditions(addressed, "cancel").ok?,
        "cancelling must not re-validate an amount that is not being sent"
      refute service.check_conditions({ id: "op_cancel" }, "cancel").ok?
      assert_equal "provider_operation_id_missing", service.check_conditions({ id: "op_cancel" }, "cancel").message

      without_amount = valid_operation.reject { |key, _value| key == :amount }
      refute service.check_conditions(without_amount, "create").ok?
      assert_equal "amount_required", service.check_conditions(without_amount, "create").message
      assert service.check_conditions(valid_operation, "create").ok?
    end
  end

  def test_a_payment_method_action_refuses_an_operation_that_carries_another_method
    with_generated_service do |service|
      calls = record_requests(service, "201", created_body)

      assert service.check_conditions(valid_operation, "sbp").ok?
      mismatch = service.create_request(valid_operation, "card")

      refute mismatch.ok?
      assert_equal "recipient_payment_method_mismatch", mismatch.message
      assert_empty calls
    end
  end

  def test_the_integration_guide_documents_the_action_table
    guide = PayCompiler::Emission::DocumentationRenderer.new(production_context).render

    assert_includes guide, "## Request methods"
    assert_includes guide, "| `cancel` | Cancel an operation | `cancelPayout` | `POST` | `/payouts/{payout_id}/cancel` |"
    assert_includes guide, "`check` → `status`"
    assert_includes guide, "provider.unsupported_request_method"
    assert_includes guide, "Omitting it performs `create`"
  end

  def test_the_integration_guide_lists_every_heuristic_reading_and_its_axis
    guide = PayCompiler::Emission::DocumentationRenderer.new(production_context).render
    assumptions = guide[/## Assumptions.*?\n## /m]

    refute_nil assumptions
    %w[amount_unit required_if signature_encoding signature_material status_mapping].each do |axis|
      assert_includes assumptions, "| `#{axis}` |"
    end
    assert_includes guide, "## Overrides"
    assert_includes guide, "field.required_if.<Schema>.<field>"
    assert_includes guide, "money.unit.<field>"
    assert_includes guide, "webhook.signature_encoding.<operation>"
  end

  # An overrides mechanism stops being a mechanism the moment the compiler
  # knows a provider by name.
  def test_the_emission_and_decision_layers_name_no_provider
    assert_empty offending_sources(
      "lib/pay_compiler/{emission,decisions}/**/*.rb",
      /\b(?:novapay|nova_pay|steppepay|certgate|fintrail|cascade|adyen|yookassa)\b/i
    )
  end

  # The code generator reads the payment-method vocabulary out of the request
  # schema, so no payment scheme is written into the compiler itself.
  def test_the_code_generator_names_no_payment_scheme
    assert_empty offending_sources(
      "lib/pay_compiler/{emission/ruby_service/**/*.rb,emission/documentation_renderer.rb,decisions/**/*.rb}",
      /\bsbp\b|\bpix\b|\bsepa\b|\bswift\b/i
    )
  end

  def offending_sources(glob, pattern)
    root = File.expand_path("../..", __dir__)
    sources = Dir[File.join(root, glob)]

    refute_empty sources, glob
    sources.select { |path| File.read(path).match?(pattern) }.map { |path| path.delete_prefix("#{root}/") }
  end

  private

  def production_context
    @production_context ||= PayCompiler::Emission::Context.new(
      EmissionFixture.production_compilation,
      strict_mir: true
    )
  end

  def action_table
    PayCompiler::Emission::RubyService::ActionTable.new(production_context)
  end

  # Replaces the transport with a recorder, so the assertions are about which
  # provider operation the action selected rather than about HTTP.
  def record_requests(service, code, body)
    calls = []
    response = Struct.new(:code, :body, :headers).new(code, JSON.generate(body), {})
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      calls << { method: method, path: path, payload: payload, headers: headers, auth_role: auth_role }
      response
    end
    calls
  end

  def valid_operation
    {
      amount: BigDecimal("1500"),
      currency: "RUB",
      id: "op_dispatch",
      payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
    }
  end

  def created_body
    { id: "np-1", external_id: "op_dispatch", status: "pending", amount: 150_000, currency: "RUB" }
  end

  def cancelled_body
    { id: "np-1", external_id: "op_dispatch", status: "cancelled", amount: 150_000, currency: "RUB" }
  end

  def with_generated_service
    Dir.mktmpdir("paycompiler-request-method") do |directory|
      context = production_context
      service_path = File.join(directory, context.service_filename)
      harness_path = File.join(directory, "platform_contract.rb")
      File.write(service_path, PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      File.write(harness_path, PayCompiler::Conformance::HarnessRenderer.new(context).render)
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      load harness_path
      load service_path
      yield Provider.const_get("#{context.provider_class}Service").new
    ensure
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    end
  end
end
