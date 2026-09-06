# frozen_string_literal: true

require "psych"
require_relative "test_helper"

# Cancel is its own operation: its error table and its security requirement
# must not be inherited from create. What it may inherit is the requirement the
# specification never gave it - that is what OpenAPI says an operation without
# its own `security` does - and never silence: a cancel nobody can authenticate
# has to be refused, not sent bare.
class CancelContractTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  # The two credentials the mutated specifications below can compile. Values are
  # distinguishable on purpose: an assertion has to say which key travelled.
  CREDENTIALS = {
    "NOVA_PAY_API_KEY" => "create-key",
    "NOVA_PAY_CANCEL_AUTH_API_KEY" => "cancel-key"
  }.freeze

  def test_cancel_409_is_a_conflict_not_a_duplicate_create
    with_generated_service do |service|
      calls = record_requests(
        service,
        "409",
        { error: { code: "invalid_status", message: "Cannot cancel payout in status completed" } }
      )

      result = service.create_request(cancellable_operation, "cancel")

      refute result.ok?
      refute_includes result.message, "idempotent_success"
      assert_includes result.message, "conflict"
      assert_equal 1, calls.length
    end
  end

  def test_create_409_with_the_original_operation_stays_idempotent_success
    with_generated_service do |service|
      record_requests(
        service,
        "409",
        { id: "np-1", external_id: "op_cancel", status: "pending", amount: 150_000, currency: "RUB" }
      )

      result = service.create_request(cancellable_operation)

      assert result.ok?, result.to_s
      assert_equal "in_progress", result[:status]
    end
  end

  # The provider declares only 200 on its cancel - a real conflict then arrives
  # as a status code the cancel operation never described. It must not borrow
  # the meaning create gave the same code: reporting a refused cancellation as
  # a duplicate-payment success is the worst answer available.
  def test_a_409_the_cancel_never_declared_is_not_a_duplicate_create
    with_generated_service(compilation: mutated_compilation(:no_cancel_409)) do |service|
      record_requests(service, "409", { error: { code: "invalid_status", message: "already completed" } })

      result = service.create_request(cancellable_operation, "cancel")

      refute result.ok?
      refute_includes result.message, "idempotent_success"
    end
  end

  # Same leak, no mutation needed: the shipped specification declares 200, 401
  # and 404 on the status poll, so a real 409 is undeclared there too.
  def test_a_409_the_status_poll_never_declared_is_not_a_duplicate_create
    with_generated_service do |service|
      record_requests(service, "409", { error: { code: "invalid_status", message: "conflict" } })

      result = service.fetch_status(cancellable_operation)

      refute result.ok?
      refute_includes result.message, "idempotent_success"
    end
  end

  # D6. The assertion is on the credential the compiled cancel action actually
  # puts on the wire, not on a role handed to auth_headers by the test: a cancel
  # that declares X-Cancel-Key must never travel with the create key.
  def test_a_cancel_that_declares_its_own_security_sends_only_its_own_credential
    with_generated_service(compilation: mutated_compilation(:own_cancel_security)) do |service|
      calls = record_requests(service, "200", { id: "np-1", status: "cancelled" })
      service.create_request(cancellable_operation, "cancel")

      assert_equal({ "X-Cancel-Key" => "cancel-key" }, calls.fetch(0).fetch(:headers))
    end
  end

  # The other half of the same rule. An operation the specification never gave a
  # security requirement of its own inherits the documented one; compiling it
  # anonymous means every cancellation 401s at a provider with one API key.
  def test_a_cancel_without_its_own_security_sends_the_documented_credential
    with_generated_service(compilation: mutated_compilation(:no_cancel_security)) do |service|
      calls = record_requests(service, "200", { id: "np-1", status: "cancelled" })
      service.create_request(cancellable_operation, "cancel")

      assert_equal({ "X-API-Key" => "create-key" }, calls.fetch(0).fetch(:headers))
    end
  end

  # And when nothing can be resolved - the cancel declares a requirement of its
  # own that lowers to no credential - the request is refused. Inheriting the
  # create key would be D6; sending nothing would be an unauthenticated cancel.
  def test_a_cancel_whose_own_security_lowers_to_no_credential_is_refused
    with_generated_service(compilation: mutated_compilation(:unusable_cancel_security)) do |service|
      calls = record_requests(service, "200", { id: "np-1", status: "cancelled" })

      result = service.create_request(cancellable_operation, "cancel")

      refute result.ok?
      assert_includes result.message, "configuration_invalid"
      assert_empty calls
    end
  end

  private

  def production_compilation
    @production_compilation ||= compile_spec(File.join(ROOT, "docs/provider_api.yaml"), "nova_pay")
  end

  def compile_spec(path, provider = "nova_pay")
    profile = PayCompiler::Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: path,
      provider_name: provider,
      profile: profile
    )
    raise result.diagnostics.map(&:message).join("\n") unless result.success?

    result.compilation
  end

  def mutated_compilation(variant)
    Dir.mktmpdir("paycompiler-cancel-spec") do |directory|
      path = File.join(directory, "spec.yaml")
      File.binwrite(path, mutated_specification(variant))
      compile_spec(path)
    end
  end

  def mutated_specification(variant)
    document = Psych.safe_load(File.binread(File.join(ROOT, "docs/provider_api.yaml")), aliases: true)
    cancel = document["paths"]["/payouts/{payout_id}/cancel"]["post"]
    schemes = document["components"]["securitySchemes"]
    case variant
    when :no_cancel_409 then cancel["responses"].delete("409")
    when :no_cancel_security then cancel.delete("security")
    when :own_cancel_security
      schemes["CancelAuth"] = { "type" => "apiKey", "in" => "header", "name" => "X-Cancel-Key" }
      cancel["security"] = [{ "CancelAuth" => [] }]
    when :unusable_cancel_security
      # apiKey without the header it travels in: declared, selected, and
      # impossible to send.
      schemes["CancelAuth"] = { "type" => "apiKey", "in" => "header" }
      cancel["security"] = [{ "CancelAuth" => [] }]
    else raise ArgumentError, "unknown variant #{variant}"
    end
    Psych.dump(document)
  end

  def cancellable_operation
    {
      amount: BigDecimal("1500"),
      currency: "RUB",
      id: "op_cancel",
      provider_operation_id: "np-1",
      payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
    }
  end

  # Stands in for the transport only. Everything above it - the auth role read
  # from the compiled action table and the credential that role resolves to -
  # runs exactly as it does in perform_request.
  def record_requests(service, code, body)
    calls = []
    response = Struct.new(:code, :body, :headers).new(code, JSON.generate(body), {})
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      wire_headers = send(:auth_headers, auth_role).merge(headers)
      calls << { method: method, path: path, payload: payload, headers: wire_headers, auth_role: auth_role }
      response
    end
    calls
  end

  def with_env(values)
    previous = {}
    values.each do |name, value|
      previous[name] = ENV[name]
      ENV[name] = value
    end
    yield
  ensure
    previous.each do |name, value|
      value.nil? ? ENV.delete(name) : ENV[name] = value
    end
  end

  def with_generated_service(compilation: production_compilation)
    Dir.mktmpdir("paycompiler-cancel") do |directory|
      context = PayCompiler::Emission::Context.new(compilation, strict_mir: true)
      service_path = File.join(directory, context.service_filename)
      harness_path = File.join(directory, "platform_contract.rb")
      File.write(service_path, PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      File.write(harness_path, PayCompiler::Conformance::HarnessRenderer.new(context).render)
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      load harness_path
      load service_path
      with_env(CREDENTIALS) { yield Provider.const_get("#{context.provider_class}Service").new }
    ensure
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    end
  end
end
