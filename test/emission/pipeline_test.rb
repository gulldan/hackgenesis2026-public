# frozen_string_literal: true

require "psych"
require_relative "test_helper"

class EmissionPipelineTest < Minitest::Test
  def test_generated_callback_uses_openssl_constant_time_comparison
    context = PayCompiler::Emission::Context.new(
      EmissionFixture.production_compilation,
      strict_mir: true
    )
    source = PayCompiler::Emission::RubyServiceRenderer.new(context).render.content

    assert_includes source, "OpenSSL.fixed_length_secure_compare(expected, actual)"
    refute_includes source, "expected.bytes.zip(actual.bytes)"
  end

  def test_emits_all_artifacts_and_valid_ruby
    Dir.mktmpdir("paycompiler-emission") do |directory|
      result = PayCompiler::Emission::Pipeline.call(
        compilation: EmissionFixture.production_compilation,
        output_dir: directory
      )

      expected = %w[
        INTEGRATION.md
        INTEGRATION_RECEIPT.md
        fixtures.json
        nova_pay_service.rb
        nova_pay_service.rb.map.json
        nova_pay_service_spec.rb
        report.html
        SAFETY.md
        conformance/mock_provider.rb
        conformance/platform_contract.rb
        conformance/run.rb
      ].sort
      assert_equal expected, result.artifacts.keys.sort
      expected.each { |name| assert File.file?(File.join(directory, name)), name }

      stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-c", result["nova_pay_service.rb"])
      assert status.success?, "#{stdout}\n#{stderr}"
      assert_includes stdout, "Syntax OK"
    end
  end

  def test_output_is_byte_for_byte_deterministic
    Dir.mktmpdir("paycompiler-first") do |first|
      Dir.mktmpdir("paycompiler-second") do |second|
        compilation = EmissionFixture.production_compilation
        first_result = PayCompiler::Emission::Pipeline.call(compilation: compilation, output_dir: first)
        second_result = PayCompiler::Emission::Pipeline.call(compilation: compilation, output_dir: second)

        first_result.artifacts.each_key do |name|
          assert_equal File.binread(first_result[name]), File.binread(second_result[name]), name
        end
      end
    end
  end

  def test_generated_service_uses_decimal_money_env_secrets_and_fallbacks
    context = PayCompiler::Emission::Context.new(EmissionFixture.compilation)
    source = PayCompiler::Emission::RubyServiceRenderer.new(context).render.content

    assert_includes source, "amount.scaled_integer(money_integer_factor(currency))"
    assert_includes source, "MoneyPrecisionError"
    refute_match(/\.round\b/, source[/  def encode_money.*?\n  def read_first/m])
    refute_match(/operation\.amount\s*\*\s*100/, source)
    assert_includes source, 'value = required_env(credential.fetch("env"))'
    assert_includes source, "required_env(CALLBACK_SECRET_ENV)"
    assert_includes source, 'AUTH_HEADER = "X-API-Key"'
    refute_includes source, 'AUTH_HEADER = "ApiKeyAuth"'
    assert_includes source, 'MINIMUM_AMOUNT = BigDecimal("1000.0")'
    assert_includes source, '{"source"=>"amount", "target"=>"amount", "transform"=>"money"}.freeze'
    refute_includes source, '"target" => "operation.amount"'
    assert_includes source, 'STATUS_MAP.fetch(provider_status.to_s, UNKNOWN_STATUS)'
    assert_includes source, 'mapped || ERROR_MAP[http_status.to_s] || UNKNOWN_ERROR'
    assert_includes source, 'mapped = nil if mapped == "reject" && http_status.to_i >= 500'
    refute_includes source, "must-not-leak"

    assert_includes source, "success(payload)"
    assert_includes source, "failure(status, message, details)"
    assert_includes source, "result = apply_provider_transition(**arguments)"
    refute_includes source, "respond_to?(:success, true)"
    refute_includes source, "method(:failure).parameters"
    refute_includes source, "send(CALLBACK_TRANSITION_METHOD"
    refute_includes source, "callback_transition_result?"

    rendered = [
      source,
      PayCompiler::Emission::DocumentationRenderer.new(context).render,
      PayCompiler::Emission::FixtureRenderer.new(context).render,
      PayCompiler::Emission::ReceiptRenderer.new(context).render,
      PayCompiler::Conformance::MockServerRenderer.new(context).render,
      PayCompiler::Conformance::HarnessRenderer.new(context).render,
      PayCompiler::Conformance::RunnerRenderer.new(context).render
    ]
    rendered.each { |artifact| refute_includes artifact, "also-must-not-leak" }
  end

  def test_generated_money_conversion_and_callback_are_executable
    Dir.mktmpdir("paycompiler-emission") do |directory|
      context = PayCompiler::Emission::Context.new(EmissionFixture.compilation)
      service_path = File.join(directory, context.service_filename)
      harness_path = File.join(directory, "platform_contract.rb")
      File.write(service_path, PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      File.write(harness_path, PayCompiler::Conformance::HarnessRenderer.new(context).render)
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
      load harness_path
      load service_path
      service = Provider::NovaPayService.new

      assert Provider::NovaPayService::FIELD_MAPPINGS.frozen?
      assert Provider::NovaPayService::FIELD_MAPPINGS.first.frozen?

      assert_equal 1_999, service.send(:encode_money, BigDecimal("19.99"), { currency: "RUB" })
      payload = service.send(
        :build_request_payload,
        amount: BigDecimal("19.99"),
        currency: "RUB",
        id: "op_1",
        payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
      )
      assert_equal 1_999, payload["amount"]
      assert_equal({ "phone" => "79001234567", "bank_code" => "044525225", "type" => "sbp" }, payload["recipient"])
      assert_equal "provider_error", service.send(:map_error, 599, "not_declared")
      first_key = service.send(:deterministic_idempotency_key, "op_1", "createPayout")
      assert_equal first_key, service.send(:deterministic_idempotency_key, "op_1", "createPayout")
      refute_equal first_key, service.send(:deterministic_idempotency_key, "op_1", "confirmPayout")
      assert_match(/\A[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/, first_key)

      raw_body = JSON.generate(event: "payout.completed", payout_id: "np_1", status: "completed")
      secret = "callback-test-secret"
      signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      callback_envelope = { raw_body: raw_body, body: JSON.parse(raw_body), headers: { "X-NovaPay-Signature" => signature } }
      assert_equal 1, service.method(:process_callback).arity
      result_value = service.process_callback(callback_envelope)
      assert result_value[:ok]
      assert_equal "approved", result_value[:status]

      # A replayed delivery reaches the platform helper again; the helper is
      # idempotent on a terminal state, so nothing is applied twice.
      duplicate = service.process_callback(callback_envelope)
      assert duplicate[:ok]
      assert_equal "terminal", duplicate[:ignored]
      assert_equal 1, service.journal.length

      late_body = JSON.generate(event: "payout.failed", payout_id: "np_1", status: "failed")
      late = service.process_callback(
        raw_body: late_body,
        headers: { "X-NovaPay-Signature" => OpenSSL::HMAC.hexdigest("SHA256", secret, late_body) }
      )
      assert late[:ok], late.inspect
      assert_equal "approved", late[:status]
      assert_equal "terminal", late[:ignored]
      assert_equal 1, service.journal.length

      signed_body = JSON.generate(event: "payout.failed", payout_id: "np_1", status: "failed")
      forged_body = { "event" => "payout.completed", "payout_id" => "np_other", "status" => "completed" }
      authenticated = OpenSSL::HMAC.hexdigest("SHA256", secret, signed_body)
      split_envelope = {
        raw_body: signed_body,
        body: forged_body,
        headers: { "X-NovaPay-Signature" => authenticated }
      }
      split_service = Provider::NovaPayService.new
      split_result = split_service.process_callback(split_envelope)
      assert split_result[:ok]
      assert_equal "rejected", split_result[:status], "callback fields must come from the authenticated raw body"
      assert_equal "np_1", split_service.journal.first[:provider_operation_id]

      malformed = "{"
      invalid_signature = split_service.process_callback(
        raw_body: malformed,
        headers: { "X-NovaPay-Signature" => "0" * 64 }
      )
      refute invalid_signature[:ok]
      assert_equal "unauthorized", invalid_signature[:status]
      assert_equal "provider.callback_signature_invalid", invalid_signature[:message]

      invalid_json = split_service.process_callback(
        raw_body: malformed,
        headers: { "X-NovaPay-Signature" => OpenSSL::HMAC.hexdigest("SHA256", secret, malformed) }
      )
      refute invalid_json[:ok]
      assert_equal "unprocessable_entity", invalid_json[:status]

      mismatch_body = JSON.generate(event: "payout.completed", payout_id: "np_2", status: "failed")
      mismatch = split_service.process_callback(
        raw_body: mismatch_body,
        headers: { "X-NovaPay-Signature" => OpenSSL::HMAC.hexdigest("SHA256", secret, mismatch_body) }
      )
      refute mismatch[:ok]
      assert_equal "provider.callback_event_status_mismatch", mismatch[:message]

      unknown_body = JSON.generate(event: "payout.completed", payout_id: "np_1", status: "mystery")
      unknown = service.process_callback(
        raw_body: unknown_body,
        body: JSON.parse(unknown_body),
        headers: { "X-NovaPay-Signature" => OpenSSL::HMAC.hexdigest("SHA256", secret, unknown_body) }
      )
      refute unknown[:ok]
      assert_equal "provider.callback_event_status_mismatch", unknown[:message]
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
      Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    end
  end

  def test_event_only_callback_derives_status_from_the_closed_mir_table
    Dir.mktmpdir("paycompiler-event-status") do |directory|
      document = Psych.safe_load(File.binread(File.join(EmissionFixture::ROOT, "docs/provider_api.yaml")), aliases: false)
      webhook = document.dig("components", "schemas", "WebhookPayload")
      webhook.fetch("required").delete("status")
      webhook.fetch("properties").delete("status")
      spec_path = File.join(directory, "provider.yaml")
      File.binwrite(spec_path, Psych.dump(document))
      profile = PayCompiler::Domain::TargetProfile.load(
        File.join(EmissionFixture::ROOT, "profiles/space_payments.v1.yml")
      )
      compiled = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: spec_path,
        provider_name: "nova_pay",
        profile: profile,
        optimize: false
      )

      assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
      verification = PayCompiler::IR::Verifier.new.call(compiled.compilation.mir)
      assert_predicate verification, :success?, verification.diagnostics.join("\n")
      derivation = compiled.compilation.mir.procedure(:process_callback).instructions.find do |instruction|
        instruction.opcode == :derive_status
      end
      refute_nil derivation
      assert_equal "completed", derivation.arguments.fetch(:table).fetch("payout.completed")

      context = PayCompiler::Emission::Context.new(compiled.compilation)
      assert_nil context.callback_status_path
      assert_equal derivation.arguments.fetch(:table), context.callback_event_status_map

      with_generated_service(compiled.compilation) do |service|
        secret = "event-only-secret"
        ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
        raw_body = JSON.generate(event: "payout.completed", payout_id: "np_event", status: "failed")
        signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)

        result = service.process_callback(
          raw_body: raw_body,
          headers: { "X-NovaPay-Signature" => signature }
        )

        assert result[:ok], result.inspect
        assert_equal "approved", result[:status]
      ensure
        ENV.delete("NOVA_PAY_CALLBACK_SECRET")
      end
    end
  end

  def test_generated_contract_normalizes_transport_failures_and_invalid_configuration
    with_generated_service(EmissionFixture.compilation) do |service|
      ENV["NOVA_PAY_BASE_URL"] = "https://novapay.invalid"
      [SocketError, OpenSSL::SSL::SSLError, Net::HTTPBadResponse].each do |error_class|
        if service.singleton_class.method_defined?(:perform_request, false)
          service.singleton_class.send(:remove_method, :perform_request)
        end
        service.define_singleton_method(:perform_request) { |*| raise error_class, "network failure" }

        result = service.create_request(valid_operation)

        refute result[:ok], error_class.name
        assert_equal "service_unavailable", result[:status], error_class.name
        assert_equal "provider.unknown_outcome", result[:message], error_class.name
      end

      service.singleton_class.send(:remove_method, :perform_request)
      ENV["NOVA_PAY_BASE_URL"] = "://invalid"
      result = service.create_request(valid_operation)

      refute result[:ok]
      assert_equal "internal_server_error", result[:status]
      assert_equal "provider.configuration_invalid", result[:message]
    ensure
      ENV.delete("NOVA_PAY_BASE_URL")
    end
  end

  def test_successful_responses_enforce_operation_correlation_and_money_echoes
    with_generated_service(EmissionFixture.production_compilation) do |service|
      response_class = Struct.new(:code, :body, :headers)
      operation = valid_operation
      response = nil
      service.define_singleton_method(:perform_request) { |*args, **kwargs| response }

      scenarios = {
        missing_provider_id: [
          "201",
          { status: "pending", external_id: operation.fetch(:id), amount: 150_000, currency: "RUB" }
        ],
        mismatched_platform_id_on_replay: [
          "409",
          { id: "np-1", external_id: "op-other", status: "pending", amount: 150_000, currency: "RUB" }
        ],
        mismatched_amount: [
          "201",
          { id: "np-1", external_id: operation.fetch(:id), status: "pending", amount: 150_001, currency: "RUB" }
        ],
        mismatched_currency: [
          "201",
          { id: "np-1", external_id: operation.fetch(:id), status: "pending", amount: 150_000, currency: "USD" }
        ]
      }

      scenarios.each do |name, (code, body)|
        response = response_class.new(code, JSON.generate(body), {})
        result = service.create_request(operation)

        refute result.ok?, name
        assert_equal "provider.unknown_outcome", result.message, name
        assert_equal "never", result[:retry_policy], name
        assert_equal "reconcile", result[:reconciliation], name
        assert_equal "getPayoutStatus", result[:reconciliation_operation_id], name
        assert_equal operation.fetch(:id), result[:platform_operation_id], name
      end

      response = response_class.new(
        "201",
        JSON.generate(
          id: "np-1", external_id: operation.fetch(:id), status: "pending",
          amount: 150_000, currency: "RUB"
        ),
        {}
      )
      result = service.create_request(operation)
      assert result.ok?
      assert_equal "np-1", result[:provider_operation_id]
      assert_equal "1500.0", result[:amount]
      assert_equal "RUB", result[:currency]
    end
  end

  # The platform stores the provider's operation id itself, and the only place
  # it looks is payload.dig(:result, :id) on the create payload. Everything the
  # reconciliation path already reads stays alongside it; a failure carries no
  # result at all.
  def test_create_success_puts_the_provider_id_where_the_platform_reads_it
    with_generated_service(EmissionFixture.production_compilation) do |service|
      operation = valid_operation
      response_class = Struct.new(:code, :body, :headers)
      response = response_class.new(
        "201",
        JSON.generate(
          id: "np_7f3a9b2c", external_id: operation.fetch(:id), status: "pending",
          amount: 150_000, currency: "RUB"
        ),
        {}
      )
      service.define_singleton_method(:perform_request) { |*args, **kwargs| response }

      result = service.create_request(operation)

      assert result.ok?, result.to_s
      assert_equal "np_7f3a9b2c", result[:data].dig(:result, :id)
      assert_equal "np_7f3a9b2c", result[:provider_operation_id]
      assert_equal "in_progress", result[:status]
      assert_equal "1500.0", result[:amount]
      assert_equal "RUB", result[:currency]

      response = response_class.new("422", JSON.generate(error: { code: "validation_error" }), {})
      failed = service.create_request(operation)

      refute failed.ok?
      assert_nil failed[:data][:result]
    end
  end

  def test_polling_preserves_final_snapshots_before_and_during_transport
    with_generated_service(EmissionFixture.production_compilation) do |service|
      operation = valid_operation.merge(provider_operation_id: "np-1", status: "approved")
      calls = 0
      service.define_singleton_method(:perform_request) do |*args, **kwargs|
        calls += 1
        operation[:status] = "rejected"
        Struct.new(:code, :body, :headers).new("200", '{"id":"np-1","status":"processing"}', {})
      end
      result = service.fetch_status(operation)
      refute result.ok?
      assert_equal "provider.operation_already_final", result.message
      assert_equal "approved", result[:current_status]
      assert_equal 0, calls
      operation[:status] = "in_progress"
      result = service.fetch_status(operation)
      refute result.ok?
      assert_equal "provider.operation_already_final", result.message
      assert_equal "rejected", result[:current_status]
      assert_equal 1, calls
    end
  end

  # The guard is only a safety property if the field it reads is part of the
  # platform contract. A path the target profile never binds is a path no
  # caller is obliged to supply, and the guard would silently never fire.
  def test_the_poll_guard_reads_an_operation_field_the_target_profile_binds
    compilation = EmissionFixture.production_compilation
    bound = compilation.profile.operation.values.filter_map { |field| field["path"] }
    guards = compilation.mir.procedure(:fetch_status).instructions.select do |item|
      item.opcode == :guard_final_snapshot
    end

    refute_empty guards
    guards.each { |guard| assert_includes bound, guard.arguments[:path], guard.arguments.inspect }
  end

  def test_a_profile_that_binds_no_status_compiles_no_poll_guard_and_claims_none
    compilation = compile_with_profile(profile_without_status_binding)
    context = PayCompiler::Emission::Context.new(compilation, strict_mir: true)

    assert_empty compilation.mir.procedure(:fetch_status).instructions.select { |item|
      item.opcode == :guard_final_snapshot
    }
    refute_includes PayCompiler::Emission::RubyServiceRenderer.new(context).render.content, "operation_already_final"
    refute_includes PayCompiler::Emission::DocumentationRenderer.new(context).render, "operation_already_final"
  end

  def test_the_integration_guide_documents_the_final_snapshot_failure_it_can_return
    context = PayCompiler::Emission::Context.new(EmissionFixture.production_compilation, strict_mir: true)

    assert_includes PayCompiler::Emission::DocumentationRenderer.new(context).render,
      "provider.operation_already_final"
  end

  def test_fetch_status_rejects_a_response_for_another_provider_operation
    with_generated_service(EmissionFixture.production_compilation) do |service|
      response_class = Struct.new(:code, :body, :headers)
      operation = valid_operation.merge(provider_operation_id: "np-expected")
      response = nil
      service.define_singleton_method(:perform_request) { |*args, **kwargs| response }
      valid_body = {
        id: "np-expected", external_id: operation.fetch(:id), status: "completed",
        amount: 150_000, currency: "RUB"
      }

      scenarios = {
        provider_id: [valid_body.merge(id: "np-other"), "provider operation"],
        platform_id: [valid_body.merge(external_id: "op-other"), "platform operation"],
        amount: [valid_body.merge(amount: 150_001), "amount"],
        currency: [valid_body.merge(currency: "USD"), "currency"]
      }

      scenarios.each do |name, (body, detail)|
        response = response_class.new("200", JSON.generate(body), {})
        result = service.fetch_status(operation)

        refute result.ok?, name
        assert_equal "provider.response_invalid", result.message, name
        assert_includes result[:detail], detail, name
      end

      response = response_class.new("200", JSON.generate(valid_body), {})
      result = service.fetch_status(operation)

      assert result.ok?
      assert_equal "approved", result[:status]
      assert_equal "np-expected", result[:provider_operation_id]
      assert_equal "1500.0", result[:amount]
      assert_equal "RUB", result[:currency]

      response = response_class.new("200", "{", {})
      malformed = service.fetch_status(operation)
      refute malformed.ok?
      assert_equal "provider.response_invalid", malformed.message

      response = response_class.new("200", JSON.generate(valid_body.merge(status: "mystery")), {})
      unknown_status = service.fetch_status(operation)
      refute unknown_status.ok?
      assert_equal "provider.response_invalid", unknown_status.message
    end
  end

  def test_create_idempotent_replay_requires_exact_provider_and_platform_correlation
    with_generated_service(EmissionFixture.production_compilation) do |service|
      operation = valid_operation.merge(provider_operation_id: "np-expected")
      response_class = Struct.new(:code, :body, :headers)
      response = nil
      service.define_singleton_method(:perform_request) { |*args, **kwargs| response }
      valid_body = {
        id: "np-expected", external_id: operation.fetch(:id), status: "pending",
        amount: 150_000, currency: "RUB"
      }

      scenarios = {
        missing_platform_id: [valid_body.reject { |key, _value| key == :external_id }, "platform operation id is missing"],
        wrong_platform_id: [valid_body.merge(external_id: "op-other"), "platform operation id does not match"],
        wrong_provider_id: [valid_body.merge(id: "np-other"), "provider operation id does not match"]
      }

      scenarios.each do |name, (body, detail)|
        response = response_class.new("409", JSON.generate(body), {})
        result = service.create_request(operation)

        refute result.ok?, name
        assert_equal "provider.unknown_outcome", result.message, name
        assert_includes result[:detail], detail, name
        assert_equal "never", result[:retry_policy], name
        assert_equal operation.fetch(:id), result[:platform_operation_id], name
        assert_equal "np-expected", result[:provider_operation_id], name
      end

      response = response_class.new("409", JSON.generate(valid_body), {})
      result = service.create_request(operation)

      assert result.ok?
      assert_equal "in_progress", result[:status]
      assert_equal "np-expected", result[:provider_operation_id]
    end
  end

  def test_response_identifiers_reject_values_outside_the_compiled_json_type
    with_generated_service(EmissionFixture.production_compilation) do |service|
      operation = valid_operation
      response_class = Struct.new(:code, :body, :headers)
      response = nil
      service.define_singleton_method(:perform_request) { |*args, **kwargs| response }
      valid_body = {
        id: "np-1", external_id: operation.fetch(:id), status: "pending",
        amount: 150_000, currency: "RUB"
      }

      invalid_identifiers = [true, false, 7, 1.5, {}, [], "x" * 257]
      %i[id external_id].product(invalid_identifiers).each do |field, invalid|
        response = response_class.new("201", JSON.generate(valid_body.merge(field => invalid)), {})
        result = service.create_request(operation)

        refute result.ok?, "#{field}=#{invalid.inspect}"
        assert_equal "provider.unknown_outcome", result.message, "#{field}=#{invalid.inspect}"
      end

      # A blank string is inside the compiled JSON type but names nothing, so
      # it is read as an absent identifier rather than as a malformed one. The
      # provider operation id is required on a create and is reported missing;
      # the echoed platform id is optional and is tolerated, exactly as an
      # omitted one is.
      ["", " \n"].each do |blank|
        response = response_class.new("201", JSON.generate(valid_body.merge(id: blank)), {})
        result = service.create_request(operation)

        refute result.ok?, "id=#{blank.inspect}"
        assert_includes result[:detail], "provider response operation id is missing", "id=#{blank.inspect}"

        response = response_class.new("201", JSON.generate(valid_body.merge(external_id: blank)), {})

        assert service.create_request(operation).ok?, "external_id=#{blank.inspect}"
      end
    end
  end

  def test_nominal_create_success_with_an_uninterpretable_body_has_unknown_outcome
    with_generated_service(EmissionFixture.production_compilation) do |service|
      operation = valid_operation
      response_class = Struct.new(:code, :body, :headers)
      response = nil
      calls = 0
      service.define_singleton_method(:perform_request) do |*args, **kwargs|
        calls += 1
        response
      end
      scenarios = {
        malformed_json: "{",
        unknown_status: JSON.generate(
          id: "np-1", external_id: operation.fetch(:id), status: "mystery",
          amount: 150_000, currency: "RUB"
        )
      }

      scenarios.each do |name, body|
        response = response_class.new(
          "201", body, { "X-Request-ID" => "provider-request-1" }
        )
        result = service.create_request(operation)

        refute result.ok?, name
        assert_equal "provider.unknown_outcome", result.message, name
        assert_equal "never", result[:retry_policy], name
        assert_equal "reconcile", result[:reconciliation], name
        assert_equal "getPayoutStatus", result[:reconciliation_operation_id], name
        assert_equal operation.fetch(:id), result[:platform_operation_id], name
        assert_equal "provider-request-1", result[:provider_request_id], name
      end
      assert_equal scenarios.length, calls
    end
  end

  def test_unknown_errors_and_rate_limits_never_trigger_a_hidden_retry
    with_generated_service(EmissionFixture.production_compilation) do |service|
      calls = 0
      response = nil
      service.define_singleton_method(:perform_request) do |*args, **kwargs|
        calls += 1
        response
      end
      response_class = Struct.new(:code, :body, :headers)
      response = response_class.new("418", '{"error":{"code":"undocumented_vendor_error"}}', {})
      unknown = service.create_request(valid_operation)
      refute unknown.ok?
      assert_equal "provider.provider_error", unknown.message
      assert_equal 1, calls
      response = response_class.new("429", '{"error":{"code":"new_throttle_code"}}', { "Retry-After" => "17" })
      limited = service.create_request(valid_operation)
      refute limited.ok?
      assert_equal "provider.backoff", limited.message
      assert_equal "17", limited[:retry_after]
      assert_equal 2, calls
    end
  end

  def test_integer_response_identifier_is_allowed_only_when_compiled_from_the_schema
    Dir.mktmpdir("paycompiler-integer-response-id") do |directory|
      source = File.join(EmissionFixture::ROOT, "docs/provider_api.yaml")
      document = Psych.safe_load(File.binread(source), aliases: false)
      identifiers = document.dig("components", "schemas", "PayoutResponse", "properties")
        .values_at("id", "external_id")
      identifiers.each_with_index do |identifier, index|
        identifier.replace("type" => "integer", "example" => index + 7)
      end
      spec_path = File.join(directory, "provider.yaml")
      File.binwrite(spec_path, Psych.dump(document))
      profile = PayCompiler::Domain::TargetProfile.load(
        File.join(EmissionFixture::ROOT, "profiles/space_payments.v1.yml")
      )
      compiled = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: spec_path,
        provider_name: "integer_id_pay",
        profile: profile
      )
      assert_predicate compiled, :success?, compiled.diagnostics.join("\n")

      with_generated_service(compiled.compilation) do |service|
        operation = valid_operation.merge(id: 8)
        response = Struct.new(:code, :body, :headers).new(
          "201",
          JSON.generate(
            id: 7, external_id: 8, status: "pending",
            amount: 150_000, currency: "RUB"
          ),
          {}
        )
        service.define_singleton_method(:perform_request) { |*args, **kwargs| response }

        result = service.create_request(operation)

        assert result.ok?
        assert_equal 7, result[:provider_operation_id]
      end
    end
  end

  def test_create_http_5xx_uses_the_compiled_unknown_outcome_policy
    with_generated_service(EmissionFixture.production_compilation) do |service|
      response = Struct.new(:code, :body, :headers).new(
        "500", JSON.generate(error: { code: "internal_error" }), { "Retry-After" => "12" }
      )
      calls = 0
      service.define_singleton_method(:perform_request) do |*args, **kwargs|
        calls += 1
        response
      end

      result = service.create_request(valid_operation)

      refute result.ok?
      assert_equal 1, calls
      assert_equal "provider.unknown_outcome", result.message
      assert_equal "never", result[:retry_policy]
      assert_equal "reconcile", result[:reconciliation]
      assert_equal "getPayoutStatus", result[:reconciliation_operation_id]
      assert_equal "12", result[:retry_after]
    end
  end

  def test_platform_callback_hook_errors_are_not_misreported_as_provider_input
    with_generated_service(EmissionFixture.compilation) do |service|
      secret = "callback-test-secret"
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      transition = service.class.const_get(:CALLBACK_TRANSITION_METHOD)
      service.define_singleton_method(transition) { |**| raise ArgumentError, "database adapter bug" }
      raw_body = JSON.generate(event: "payout.completed", payout_id: "np_hook", status: "completed")
      signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)

      error = assert_raises(ArgumentError) do
        service.process_callback(raw_body: raw_body, headers: { "X-NovaPay-Signature" => signature })
      end

      assert_equal "database adapter bug", error.message
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  def test_external_failure_values_are_fingerprinted_without_hiding_protocol_pacing
    with_generated_service(EmissionFixture.compilation) do |service|
      secret = "callback-test-secret"
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      event_canary = "event-leak-canary"
      raw_body = JSON.generate(event: event_canary, payout_id: "np_unknown", status: "completed")
      signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)

      callback_result = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => signature }
      )

      refute callback_result.ok?
      refute_includes callback_result.inspect, event_canary
      assert_equal "string", callback_result[:event][:type]

      parser_canary = "{runtime-parser-leak-canary"
      parser_result = service.process_callback(
        raw_body: parser_canary,
        headers: { "X-NovaPay-Signature" => OpenSSL::HMAC.hexdigest("SHA256", secret, parser_canary) }
      )
      refute parser_result.ok?
      refute_includes parser_result.inspect, "runtime-parser-leak-canary"

      currency_result = service.create_request(valid_operation.merge(currency: "XYZ"))
      refute currency_result.ok?
      refute_includes currency_result.inspect, "XYZ"

      provider_canary = "provider-code-leak-canary"
      header_canary = "retry-header-leak-canary"
      response = Struct.new(:code, :body, :headers).new(
        "429", JSON.generate(error: { code: provider_canary }), { "Retry-After" => header_canary }
      )
      provider_result = service.send(
        :provider_http_failure, response, [201], response_actions: {}, operation_id: "createPayout"
      )

      refute provider_result.ok?
      refute_includes provider_result.inspect, provider_canary
      refute_includes provider_result.inspect, header_canary
      assert_equal "string", provider_result[:provider_code][:type]
      assert_equal "string", provider_result[:retry_after][:type]
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  # The currency of an operation is a runtime value, not a compile-time
  # constant: the profile names the nominal one, the provider names the set it
  # will accept, and the generated service enforces exactly that set. Anything
  # narrower would refuse payments the provider is willing to take.
  def test_a_multi_currency_provider_accepts_every_currency_it_declares_and_nothing_else
    compilation = compilation_with_money_currencies("RUB", "USD")
    verification = PayCompiler::IR::Verifier.new.call(compilation.mir)
    assert_predicate verification, :success?, verification.diagnostics.map(&:message).join("\n")

    context = PayCompiler::Emission::Context.new(compilation, strict_mir: true)
    assert_equal "RUB", context.platform_currency
    assert_equal %w[RUB USD], context.currencies.sort
    assert_equal 1_999, context.encode_money("19.99", { "currency" => "RUB" })
    assert_equal 1_999, context.encode_money("19.99", { "currency" => "USD" })
    assert_raises(PayCompiler::Money::UnknownCurrency) do
      context.encode_money("19.99", { "currency" => "GBP" })
    end

    with_generated_service(compilation) do |service|
      assert_equal "RUB", service.class.const_get(:PLATFORM_CURRENCY)
      assert_equal %w[RUB USD], service.class.const_get(:ALLOWED_CURRENCIES).sort
      assert_equal 1_999, service.send(:encode_money, "19.99", { "currency" => "RUB" })
      assert_raises(service.class.const_get(:MoneyCurrencyError)) do
        service.send(:encode_money, "19.99", { "currency" => "GBP" })
      end
    end
  end

  # A provider that does not take the profile's nominal currency is a finding,
  # not a broken program: the operation still carries its own currency and the
  # generated allowlist still rejects everything else. The generated regression
  # therefore has to build itself an operation the provider would accept —
  # a RUB fixture against a USD-only provider would fail on its own contract.
  def test_a_provider_allowlist_without_the_nominal_currency_warns_and_moves_the_fixture
    compilation = compilation_with_money_currencies("USD")
    verification = PayCompiler::IR::Verifier.new.call(compilation.mir)

    assert_predicate verification, :success?, verification.diagnostics.map(&:message).join("\n")
    mismatch = verification.diagnostics.find { |item| item.code == "MONEY-CURRENCY-001" }
    refute_nil mismatch
    assert_equal :warning, mismatch.severity
    assert_equal "RUB", mismatch.details.fetch(:nominal_currency)
    assert_equal ["USD"], mismatch.details.fetch(:allowed_currencies)

    context = PayCompiler::Emission::Context.new(compilation, strict_mir: true)
    assert_equal "RUB", context.platform_currency, "the profile still names the nominal currency"
    assert_equal ["USD"], context.currencies
    assert_equal 1_999, context.encode_money("19.99", { "currency" => "USD" })
    assert_raises(PayCompiler::Money::UnknownCurrency) do
      context.encode_money("19.99", { "currency" => "RUB" })
    end

    rspec = PayCompiler::Emission::RSpecRenderer.new(context)
    assert_equal "USD", rspec.operation_attributes.fetch(:currency)
    assert_includes rspec.render, 'currency: "USD"'

    with_generated_service(compilation) do |service|
      assert_equal ["USD"], service.class.const_get(:ALLOWED_CURRENCIES)
      error = assert_raises(service.class.const_get(:MoneyCurrencyError)) do
        service.send(:encode_money, "19.99", { "currency" => "RUB" })
      end
      assert_includes error.message, "not allowed by the provider"
    end
  end

  def test_non_result_callback_transition_values_fail_closed
    with_generated_service(EmissionFixture.compilation) do |service|
      secret = "callback-test-secret"
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      transition = service.class.const_get(:CALLBACK_TRANSITION_METHOD)
      raw_body = JSON.generate(event: "payout.completed", payout_id: "np_nil", status: "completed")
      signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)

      current_result = nil
      service.define_singleton_method(transition) { |**| current_result }
      non_boolean_result = Object.new
      non_boolean_result.define_singleton_method(:failed?) { :unknown }
      [nil, { ok: true }, non_boolean_result].each do |invalid_result|
        current_result = invalid_result
        result = service.process_callback(
          raw_body: raw_body,
          headers: { "X-NovaPay-Signature" => signature }
        )

        refute result.ok?
        assert_equal "internal_server_error", result.status
        assert_equal "provider.callback_transition_invalid_result", result.message
      end
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  def test_missing_callback_transition_fails_closed_without_dynamic_dispatch
    with_generated_service(EmissionFixture.compilation) do |service|
      secret = "callback-test-secret"
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      # The harness is the platform canon: no atomic hook, only the helpers.
      # Without those either, nothing can change a status, and the service
      # says so instead of pretending.
      %i[CALLBACK_APPROVE_METHOD CALLBACK_REJECT_METHOD].each do |name|
        service.singleton_class.undef_method(service.class.const_get(name))
      end
      raw_body = JSON.generate(event: "payout.completed", payout_id: "np_missing_hook", status: "completed")
      signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)

      result = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => signature }
      )

      refute result.ok?
      assert_equal "internal_server_error", result.status
      assert_equal "provider.callback_transition_not_configured", result.message
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  def test_base_service_result_helpers_are_strict_and_fail_closed
    with_generated_service(EmissionFixture.compilation) do |service|
      invalid_predicate = Object.new
      invalid_predicate.define_singleton_method(:failed?) { :unknown }
      service.define_singleton_method(:success) { |_payload| invalid_predicate }

      error = assert_raises(service.class.const_get(:ResultContractError)) do
        service.send(:emit_success)
      end
      assert_includes error.message, "Result#failed? must return a boolean"
    end

    with_generated_service(EmissionFixture.compilation) do |service|
      service.define_singleton_method(:failure) do |_status, _message, _details|
        Provider::Result.succeeded
      end

      error = assert_raises(service.class.const_get(:ResultContractError)) do
        service.send(:emit_failure, :unprocessable_entity, "invalid")
      end
      assert_includes error.message, "#failure must return a failed Result"
    end

    with_generated_service(EmissionFixture.compilation) do |service|
      service.singleton_class.undef_method(:success)

      error = assert_raises(NoMethodError) { service.send(:emit_success) }
      assert_equal :success, error.name
    end

    with_generated_service(EmissionFixture.compilation) do |service|
      service.define_singleton_method(:failure) { |_status, _message| Provider::Result.failed(:invalid, "invalid") }

      assert_raises(ArgumentError) do
        service.send(:emit_failure, :unprocessable_entity, "invalid", field: "amount")
      end
    end
  end

  def test_base_service_result_helpers_preserve_the_profile_abi
    with_generated_service(EmissionFixture.compilation) do |service|
      success = service.send(:emit_success, status: "in_progress")
      failure = service.send(
        :emit_failure,
        :unprocessable_entity,
        "provider.request_invalid",
        field: "amount"
      )

      assert_instance_of Provider::Result, success
      refute success.failed?
      assert_equal "in_progress", success[:status]
      assert_instance_of Provider::Result, failure
      assert failure.failed?
      assert_equal "provider.request_invalid", failure.message
      assert_equal "amount", failure[:field]
    end
  end

  def test_callback_hook_receives_exact_money_and_bounded_audit_metadata
    compilation = callback_compilation_with_money(
      signature_material: "timestamp.raw_body",
      signature_tolerance_seconds: 300
    )
    with_generated_service(compilation) do |service|
      secret = "callback-audit-secret"
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      captured = nil
      transition = service.class.const_get(:CALLBACK_TRANSITION_METHOD)
      service.define_singleton_method(transition) do |**arguments|
        captured = arguments
        Provider::Result.succeeded
      end
      raw_body = <<~JSON.strip
        {"event":"payout.completed","event_id":"evt_77","occurred_at":"2026-07-30T10:05:00Z","payout_id":"np_audit","status":"completed","amount":150.00,"currency":"EUR","customer_email":"audit-leak@example.com"}
      JSON
      timestamp = Time.now.to_i.to_s
      digest = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{raw_body}")
      signature = "t=#{timestamp},v1=#{digest}"

      result = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => signature }
      )

      assert result[:ok]
      assert_equal "150.0", captured.fetch(:provider_amount)
      assert_equal "EUR", captured.fetch(:provider_currency)
      audit = captured.fetch(:callback_audit)
      assert_equal "evt_77", audit.fetch(:delivery_id)
      assert_equal "evt_77", audit.fetch(:event_id)
      assert_equal "payout.completed", audit.fetch(:event)
      assert_equal "2026-07-30T10:05:00Z", audit.fetch(:event_timestamp)
      refute audit.key?(:raw_body)
      refute_includes audit.inspect, "audit-leak@example.com"
      assert_equal raw_body.bytesize, audit.fetch(:body_bytes)
      assert_equal Digest::SHA256.hexdigest(raw_body), audit.fetch(:body_sha256)
      assert audit.dig(:signature, :verified)
      assert_equal "X-NovaPay-Signature", audit.dig(:signature, :header)
      assert_equal "hmac-sha256", audit.dig(:signature, :algorithm)
      assert_equal Digest::SHA256.hexdigest(signature), audit.dig(:signature, :value_sha256)
      assert_equal timestamp, audit.dig(:signature, :timestamp)
      refute_includes audit.fetch(:signature).values, signature

      without_event_id = <<~JSON.strip
        {"event":"payout.completed","occurred_at":"2026-07-30T10:06:00Z","payout_id":"np_audit_2","status":"completed","amount":"150.00","currency":"EUR"}
      JSON
      second_timestamp = Time.now.to_i.to_s
      second_digest = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{second_timestamp}.#{without_event_id}")
      captured = nil
      second = service.process_callback(
        raw_body: without_event_id,
        headers: { "X-NovaPay-Signature" => "t=#{second_timestamp},v1=#{second_digest}" }
      )

      assert second[:ok]
      refute captured.fetch(:callback_audit).key?(:event_id),
        "the body digest fallback must not be presented as a provider event id"
      assert_equal Digest::SHA256.hexdigest(without_event_id), captured.fetch(:delivery_id)
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  def test_callback_currency_and_correlation_are_exact_and_bounded_before_transition
    compilation = callback_compilation_with_money
    with_generated_service(compilation) do |service|
      secret = "callback-input-contract-secret"
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      transition = service.class.const_get(:CALLBACK_TRANSITION_METHOD)
      transitioned = false
      service.define_singleton_method(transition) do |**|
        transitioned = true
        Provider::Result.succeeded
      end

      invalid_bodies = [
        [{ payout_id: "np-1", currency: "eur" }, "provider.callback_invalid"],
        [{ payout_id: "np-1", currency: "ZZZ" }, "provider.callback_invalid"],
        [{ payout_id: " ", currency: "EUR" }, "provider.callback_correlation_invalid"],
        [{ payout_id: "x" * 257, currency: "EUR" }, "provider.callback_correlation_invalid"]
      ]
      invalid_bodies.each do |override, expected_message|
        body = {
          event: "payout.completed", event_id: "evt-input", payout_id: "np-1",
          status: "completed", amount: "150.00", currency: "EUR"
        }.merge(override)
        raw_body = JSON.generate(body)
        signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)

        result = service.process_callback(
          raw_body: raw_body,
          headers: { "X-NovaPay-Signature" => signature }
        )

        refute result[:ok], override.inspect
        assert_equal expected_message, result[:message], override.inspect
      end
      refute transitioned
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  def test_callback_hook_does_not_invent_undocumented_monetary_keywords
    with_generated_service(EmissionFixture.compilation) do |service|
      secret = "callback-audit-secret"
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      captured = nil
      transition = service.class.const_get(:CALLBACK_TRANSITION_METHOD)
      service.define_singleton_method(transition) do |**arguments|
        captured = arguments
        Provider::Result.succeeded
      end
      raw_body = JSON.generate(event: "payout.completed", payout_id: "np_no_money", status: "completed")

      result = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body) }
      )

      assert result[:ok]
      refute captured.key?(:provider_amount)
      refute captured.key?(:provider_currency)
      refute captured.fetch(:callback_audit).key?(:event_id)
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  def test_callback_amount_with_resource_exhausting_exponent_fails_before_transition
    compilation = callback_compilation_with_money
    with_generated_service(compilation) do |service|
      secret = "callback-audit-secret"
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      transitioned = false
      transition = service.class.const_get(:CALLBACK_TRANSITION_METHOD)
      service.define_singleton_method(transition) do |**|
        transitioned = true
        Provider::Result.succeeded
      end
      raw_body = JSON.generate(
        event: "payout.completed", payout_id: "np_exponent", status: "completed",
        amount: "1e100000", currency: "EUR"
      )

      result = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body) }
      )

      refute result[:ok]
      assert_equal "provider.callback_invalid", result[:message]
      refute transitioned
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  def test_source_map_lines_and_human_artifacts_preserve_evidence
    Dir.mktmpdir("paycompiler-emission") do |directory|
      compilation = EmissionFixture.production_compilation
      result = PayCompiler::Emission::Pipeline.call(compilation: compilation, output_dir: directory)
      source = File.readlines(result["nova_pay_service.rb"], chomp: true)
      source_map = JSON.parse(File.read(result["nova_pay_service.rb.map.json"]))
      create_mapping = source_map.fetch("mappings").find { |mapping| mapping["symbol"] == "create_request" }

      assert_equal "nova_pay_service.rb", source_map["generated_file"]
      assert_equal compilation.spec_digest, source_map["spec_digest"]
      assert_equal "  def create_request(operation, request_method = \"create\")", source.fetch(create_mapping.dig("generated", "start_line") - 1)
      assert_equal "#/paths/~1payouts/post", create_mapping.dig("source", "pointer")

      guide = File.read(result["INTEGRATION.md"])
      assert_includes guide, "X-NovaPay-Signature"
      assert_includes guide, "Unknown provider statuses"
      assert_includes guide, "generated_self_consistency_regression"
      assert_includes guide, "Independent provider certification | `not_run`"
      receipt = File.read(result["INTEGRATION_RECEIPT.md"])
      assert_includes receipt, "SPEC-EXAMPLE-001"
      assert_includes receipt, "MONEY-UNIT-001"
      assert_includes receipt, "Generated self-consistency regression | `available_not_run`"
      assert_includes receipt, "Independent provider certification | `not_run`"

      rspec = File.read(result["nova_pay_service_spec.rb"])
      assert_includes rspec, "Generated self-consistency regression"
      assert_includes rspec, "Independent provider certification: not_run"

      html = File.read(result["report.html"])
      assert_includes html, "generated_self_consistency_regression"
      assert_includes html, "Independent provider certification"
      assert_includes html, "not_run"

      runner = File.read(result["conformance/run.rb"])
      assert_includes runner, "Generated self-consistency regression"
      assert_includes runner, "Independent provider certification: not_run"

      fixtures = JSON.parse(File.read(result["fixtures.json"]))
      assert_equal 1_500_000, fixtures.dig("create_request", "request", "amount")
      assert_equal "approved", fixtures.dig("callback", "expected_operation_status")
      assert_equal "rejected", fixtures.dig("callback_failed", "expected_operation_status")
    end
  end

  def test_partial_context_renders_polling_without_a_callback
    compilation = {
      "provider_name" => "Polling Only",
      "operations" => [
        {
          "id" => "lookupTransfer",
          "method" => "GET",
          "path" => "/transfers/{id}",
          "direction" => "outbound",
          "role" => "status",
          "responses" => { "200" => {} },
          "auth" => [{ "name" => "BearerAuth", "type" => "http", "scheme" => "bearer" }]
        }
      ],
      "mappings" => { "statuses" => { "0" => "in_progress" } },
      "diagnostics" => [],
      "provenance" => {}
    }

    context = PayCompiler::Emission::Context.new(compilation)
    source = PayCompiler::Emission::RubyServiceRenderer.new(context).render.content
    guide = PayCompiler::Emission::DocumentationRenderer.new(context).render

    assert_includes source, "CALLBACK_SUPPORTED = false"
    assert_includes source, 'provider.callback_not_supported'
    assert_includes source, 'AUTH_HEADER = "Authorization"'
    assert_includes source, 'AUTH_VALUE_ENV = "POLLING_ONLY_ACCESS_TOKEN"'
    assert_includes source, 'AUTH_SCHEME = "Bearer"'
    assert_includes guide, "status polling remains available"
  end

  def test_pipeline_rejects_duck_typed_compilations_before_writing
    Dir.mktmpdir("paycompiler-emission") do |directory|
      error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
        PayCompiler::Emission::Pipeline.call(compilation: EmissionFixture.compilation, output_dir: directory)
      end

      assert_includes error.message, "PayCompiler::Compilation"
      assert_empty Dir.children(directory)
    end
  end

  def test_nested_response_paths_are_compiled_into_runtime_extractors
    nested_response = {
      "content" => {
        "application/json" => {
          "schema" => {
            "properties" => {
              "data" => {
                "properties" => {
                  "id" => { "type" => "string" },
                  "attributes" => {
                    "properties" => {
                      "state" => { "enum" => ["created", "captured"] },
                      "amount" => { "type" => "string" }
                    }
                  }
                }
              }
            }
          }
        }
      }
    }
    callback_schema = {
      "properties" => {
        "id" => { "type" => "string" },
        "type" => { "enum" => ["deposit.captured"] },
        "data" => {
          "properties" => {
            "id" => { "type" => "string" },
            "attributes" => { "properties" => { "state" => { "enum" => ["captured"] } } }
          }
        }
      }
    }
    compilation = FakeCompilation.new(
      provider_name: "nested",
      operations: [
        FakeOperation.new(
          id: "createDeposit", method: "POST", path: "/deposits", direction: :outbound, role: :create,
          request_schema: {}, responses: { "201" => nested_response }, parameters: [], auth: {}, source: {}
        ),
        FakeOperation.new(
          id: "depositWebhook", method: "POST", path: "/callbacks", direction: :inbound, role: :callback,
          request_schema: callback_schema, responses: { "204" => {} }, parameters: [], auth: {}, source: {}
        )
      ],
      mappings: { statuses: { "created" => "in_progress", "captured" => "approved" }, fields: {} },
      diagnostics: [], provenance: {}, metadata: {}
    )

    context = PayCompiler::Emission::Context.new(compilation)
    assert_equal "data.attributes.state", context.response_status_path(context.create_operation)
    assert_equal "data.id", context.response_provider_id_path(context.create_operation)
    assert_equal "data.attributes.amount", context.response_amount_path(context.create_operation)
    assert_equal "type", context.callback_event_path
    assert_equal ["deposit.captured"], context.callback_events
    assert_equal "data.attributes.state", context.callback_status_path
    assert_equal "data.id", context.callback_provider_id_path
  end

  def test_timestamped_callback_signature_enforces_the_declared_window
    compilation = compilation_with_webhook(
      signature_algorithm: "hmac-sha256",
      signature_material: "timestamp.raw_body",
      signature_tolerance_seconds: 300
    )

    with_generated_service(compilation) do |service|
      secret = "timestamp-secret"
      ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
      raw_body = JSON.generate(event: "payout.completed", payout_id: "np_ts", status: "completed")
      timestamp = Time.now.to_i
      signature = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{raw_body}")
      accepted = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => "t=#{timestamp},v1=#{signature}" }
      )
      assert accepted[:ok]

      stale = timestamp - 301
      stale_signature = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{stale}.#{raw_body}")
      rejected = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => "t=#{stale},v1=#{stale_signature}" }
      )
      refute rejected[:ok]
      assert_equal "unauthorized", rejected[:status]
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  def test_hmac_callback_honours_the_compiled_digest_encoding
    secret = "encoding-secret"
    raw_body = JSON.generate(event: "payout.completed", payout_id: "np_encoding", status: "completed")
    digest = OpenSSL::HMAC.digest("SHA256", secret, raw_body)
    signatures = {
      "hex_lower" => digest.unpack1("H*"),
      "hex_upper" => digest.unpack1("H*").upcase,
      "base64" => [digest].pack("m0"),
      "base64url" => base64url(digest)
    }

    signatures.each do |encoding, signature|
      compilation = compilation_with_webhook(signature_algorithm: "hmac-sha256", signature_encoding: encoding)
      with_generated_service(compilation) do |service|
        ENV["NOVA_PAY_CALLBACK_SECRET"] = secret
        result = service.process_callback(
          raw_body: raw_body,
          headers: { "X-NovaPay-Signature" => signature }
        )
        assert result[:ok], encoding
      ensure
        ENV.delete("NOVA_PAY_CALLBACK_SECRET")
      end
    end
  end

  def test_unknown_hmac_encoding_fails_closed
    compilation = compilation_with_webhook(
      signature_algorithm: "hmac-sha256",
      signature_encoding: "provider_magic"
    )

    with_generated_service(compilation) do |service|
      ENV["NOVA_PAY_CALLBACK_SECRET"] = "secret"
      raw_body = JSON.generate(event: "payout.completed", payout_id: "np_bad_encoding", status: "completed")
      signature = OpenSSL::HMAC.hexdigest("SHA256", "secret", raw_body)
      result = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => signature }
      )

      refute result[:ok]
      assert_equal "unauthorized", result[:status]
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_SECRET")
    end
  end

  def test_compact_rs256_jws_must_embed_the_exact_http_body
    compilation = compilation_with_webhook(signature_algorithm: "jws-rs256")

    with_generated_service(compilation) do |service|
      key = OpenSSL::PKey::RSA.generate(2048)
      ENV["NOVA_PAY_CALLBACK_PUBLIC_KEY"] = key.public_key.to_pem
      raw_body = JSON.generate(event: "payout.completed", payout_id: "np_jws", status: "completed")
      signature = compact_jws(key, raw_body)
      accepted = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => signature }
      )
      assert accepted[:ok]

      different_body = JSON.generate(event: "payout.failed", payout_id: "np_jws", status: "failed")
      rejected = service.process_callback(
        raw_body: different_body,
        headers: { "X-NovaPay-Signature" => signature }
      )
      refute rejected[:ok]
      assert_equal "unauthorized", rejected[:status]

      unsupported_critical = compact_jws(
        key, raw_body, header: { alg: "RS256", crit: ["paycompiler-unknown"], "paycompiler-unknown": true }
      )
      critical_result = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => unsupported_critical }
      )
      refute critical_result[:ok]
      assert_equal "unauthorized", critical_result[:status]

      weak_key = OpenSSL::PKey::RSA.generate(1024)
      ENV["NOVA_PAY_CALLBACK_PUBLIC_KEY"] = weak_key.public_key.to_pem
      weak_result = service.process_callback(
        raw_body: raw_body,
        headers: { "X-NovaPay-Signature" => compact_jws(weak_key, raw_body) }
      )
      refute weak_result[:ok]
      assert_equal "unauthorized", weak_result[:status]
    ensure
      ENV.delete("NOVA_PAY_CALLBACK_PUBLIC_KEY")
    end
  end

  def test_rejects_unsafe_or_empty_provider_name
    error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
      PayCompiler::Emission::Context.new(
        FakeCompilation.new(provider_name: "../", operations: [], mappings: {})
      )
    end
    assert_match(/provider_name/, error.message)
  end

  private

  def valid_operation
    {
      amount: BigDecimal("1500"),
      currency: "RUB",
      id: "op_transport",
      payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
    }
  end

  def compilation_with_webhook(**overrides)
    source = EmissionFixture.compilation
    if overrides[:signature_algorithm] == "jws-rs256" && !overrides.key?(:signature_encoding)
      overrides = overrides.merge(signature_encoding: "jws_compact")
    end
    webhook = source.mappings.fetch(:webhook).merge(overrides)
    FakeCompilation.new(**source.to_h.merge(mappings: source.mappings.merge(webhook: webhook)))
  end

  def callback_compilation_with_money(**webhook_overrides)
    source = Marshal.load(Marshal.dump(EmissionFixture.compilation))
    callback = source.operations.find { |operation| operation.role == :callback }
    properties = callback.request_schema.fetch(:schema).fetch(:properties)
    properties[:event_id] = { type: "string" }
    properties[:occurred_at] = { type: "string", format: "date-time" }
    properties[:amount] = { type: "number" }
    properties[:currency] = { type: "string" }
    webhook = source.mappings.fetch(:webhook).merge(delivery_key: "event_id").merge(webhook_overrides)
    FakeCompilation.new(**source.to_h.merge(mappings: source.mappings.merge(webhook: webhook)))
  end

  def compilation_with_money_currencies(*currencies)
    source = EmissionFixture.production_compilation
    mappings = source.mappings.merge(
      money: source.mappings.fetch(:money).merge(allowed_currencies: currencies)
    )
    procedures = source.mir.procedures.map do |procedure|
      next procedure unless procedure.name == :create_request

      instructions = procedure.instructions.map do |instruction|
        next instruction unless PayCompiler::IR::Verifier::MONEY_CONVERSIONS.include?(instruction.opcode)

        PayCompiler::IR::Instruction.new(
          **instruction.to_h.merge(arguments: instruction.arguments.merge(allowed_currencies: currencies))
        )
      end
      PayCompiler::IR::Procedure.new(**procedure.to_h.merge(instructions: instructions))
    end
    metadata = source.mir.metadata.merge(mappings: mappings)
    mir = PayCompiler::IR::Program.new(**source.mir.to_h.merge(procedures: procedures, metadata: metadata))
    PayCompiler::Compilation.new(**source.to_h.merge(mir: mir, mappings: mappings))
  end

  def profile_without_status_binding
    path = File.join(EmissionFixture::ROOT, "profiles/space_payments.v1.yml")
    data = Psych.safe_load(File.binread(path), permitted_classes: [], permitted_symbols: [], aliases: false)
    data.fetch("operation").delete("status")
    PayCompiler::Domain::TargetProfile.new(path: path, data: data)
  end

  def compile_with_profile(profile)
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: File.join(EmissionFixture::ROOT, "docs/provider_api.yaml"),
      provider_name: "nova_pay",
      profile: profile
    )
    raise result.diagnostics.map(&:message).join("\n") unless result.success?

    result.compilation
  end

  def with_generated_service(compilation)
    Dir.mktmpdir("paycompiler-callback") do |directory|
      context = PayCompiler::Emission::Context.new(compilation)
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

  def compact_jws(key, body, header: { alg: "RS256", typ: "JWT" })
    protected_segment = base64url(JSON.generate(header))
    payload_segment = base64url(body)
    signing_input = "#{protected_segment}.#{payload_segment}"
    signature = key.sign(OpenSSL::Digest.new("SHA256"), signing_input)
    "#{signing_input}.#{base64url(signature)}"
  end

  def base64url(value)
    [value].pack("m0").tr("+/", "-_").delete("=")
  end
end
