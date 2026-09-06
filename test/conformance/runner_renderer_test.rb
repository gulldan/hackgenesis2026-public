# frozen_string_literal: true

require_relative "test_helper"

class ConformanceRunnerRendererTest < Minitest::Test
  # A specification with no operation that creates a payment: settlements are
  # opened somewhere else and this API only reports on them and notifies about
  # them. It is written out here rather than checked in because it exists to
  # pin one property of the renderer - that the harness drives what the
  # integration implements instead of demanding a full lifecycle.
  NO_CREATE_SPEC = <<~'YAML'
    openapi: 3.0.3
    info:
      title: Seedonly Settlements
      version: "1.0.0"
      description: >-
        A settlement API with no operation that creates a settlement.
    servers:
      - url: https://api.seedonly.test
    components:
      securitySchemes:
        apiKey:
          type: apiKey
          in: header
          name: X-Seedonly-Key
      schemas:
        Settlement:
          type: object
          required: [id, status, amount, currency, external_id]
          properties:
            id:
              type: string
              example: sto_00000001
            status:
              type: string
              enum: [pending, processing, settled, failed]
              example: pending
            amount:
              type: integer
              description: Amount in minor units.
              example: 125000
            currency:
              type: string
              enum: [EUR]
              example: EUR
            external_id:
              type: string
              example: op_seedonly_1
        Error:
          type: object
          required: [code, message]
          properties:
            code:
              type: string
              enum: [unauthorized, not_found, validation_error]
            message:
              type: string
        SettlementEvent:
          type: object
          required: [event, settlement_id, status]
          properties:
            event:
              type: string
              enum: [settlement.pending, settlement.processing, settlement.settled, settlement.failed]
              example: settlement.settled
            settlement_id:
              type: string
              example: sto_00000001
            status:
              type: string
              enum: [pending, processing, settled, failed]
              example: settled
            external_id:
              type: string
              example: op_seedonly_1
    security:
      - apiKey: []
    paths:
      /settlements/{settlement_id}:
        get:
          operationId: getSettlement
          summary: Retrieve the current status of a settlement
          description: Returns the settlement with its current status.
          parameters:
            - name: settlement_id
              in: path
              required: true
              schema:
                type: string
          responses:
            "200":
              description: The settlement
              content:
                application/json:
                  schema:
                    $ref: '#/components/schemas/Settlement'
            "401":
              description: Bad credentials
              content:
                application/json:
                  schema:
                    $ref: '#/components/schemas/Error'
            "404":
              description: No such settlement
              content:
                application/json:
                  schema:
                    $ref: '#/components/schemas/Error'
      /webhooks/settlement:
        post:
          operationId: settlementWebhook
          summary: Settlement status notification delivered to the platform
          description: Signed with a lowercase hexadecimal HMAC-SHA256 over the exact raw request body bytes.
          parameters:
            - name: X-Seedonly-Signature
              in: header
              required: true
              schema:
                type: string
          requestBody:
            required: true
            content:
              application/json:
                schema:
                  $ref: '#/components/schemas/SettlementEvent'
          responses:
            "200":
              description: Accepted
  YAML

  def test_generated_runner_is_valid_ruby_for_every_specification
    ConformanceFixture::SPECS.each_key do |provider|
      source = ConformanceFixture.runner(provider)
      assert Ripper.sexp(source), "generated runner for #{provider} failed Ripper validation"
      assert_match(%r{\A#!/usr/bin/env ruby\n# frozen_string_literal: true\n}, source)
    end
  end

  def test_rendering_is_deterministic
    ConformanceFixture::SPECS.each_key do |provider|
      first = PayCompiler::Conformance::RunnerRenderer.new(ConformanceFixture.context(provider)).render
      second = PayCompiler::Conformance::RunnerRenderer.new(ConformanceFixture.context(provider)).render
      assert_equal first, second, "runner for #{provider} is not deterministic"
    end
  end

  def test_runner_is_wired_from_the_specification
    novapay = ConformanceFixture.runner("novapay")
    assert_includes novapay, 'load_artifact("platform_contract.rb")'
    assert_includes novapay, 'load_artifact("mock_provider.rb")'
    assert_includes novapay, 'load_artifact("novapay_service.rb")'
    assert_includes novapay, "NovapayMock::Server.new(host: \"127.0.0.1\", port: 0"
    assert_includes novapay, "Provider::NovapayService.new"
    assert_includes novapay, "X-NovaPay-Signature"
    refute_match(/\bsleep[( ]/, novapay)
    refute_match(/port:\s*9292/, novapay)

    cascade = ConformanceFixture.runner("cascade")
    assert_includes cascade, "CascadeMock::Server"
    assert_includes cascade, "/v3/payouts"
    refute_includes cascade, "NovaPay"
    refute_match(/\bsleep[( ]/, cascade)
  end

  def test_supported_callbacks_are_cryptographically_exercised
    fintrail = ConformanceFixture.runner("fintrail")
    assert_includes fintrail, "verifies the jws-rs256 signature over the raw body"
    assert_includes fintrail, "a webhook with a forged signature is refused"

    novapay = ConformanceFixture.runner("novapay")
    assert_includes novapay, "a webhook with a forged signature is refused"
    assert_includes novapay, "a webhook whose body was tampered with after signing is refused"
  end

  def test_end_to_end_lifecycle_runs_green_against_the_generated_mock
    ConformanceFixture.with_workspace("novapay") do |_directory, conformance|
      stdout, stderr, status = ConformanceFixture.run_ruby("run.rb", chdir: conformance)

      assert status.success?, "run.rb exited #{status.exitstatus}\n#{stdout}\n#{stderr}"
      assert_match(/^\d+ checks, 0 failures$/, stdout)
      refute_includes stdout, "FAIL"

      %w[
        check_conditions\ accepts
        check_conditions\ rejects\ an\ amount\ below
        create_request\ reaches\ POST\ /payouts
        replaying\ create_request
        an\ invalid\ X-API-Key\ is\ answered\ with\ HTTP\ 401
        is\ answered\ with\ a\ real\ HTTP\ 422
        fetch_status\ polls\ /payouts/\{payout_id\}
        advances\ pending\ ->\ processing
        delivers\ a\ webhook
        verifies\ the\ hmac-sha256\ signature
        a\ webhook\ without\ a\ signature\ header\ is\ refused
        final\ approved\ state
      ].each do |fragment|
        assert_includes stdout, fragment.tr("\\", "")
      end
    end
  end

  def test_a_specification_without_a_create_operation_still_states_what_it_checked
    runner = no_create_runner

    assert Ripper.sexp(runner), "generated runner for a create-less specification failed Ripper validation"
    refute_match(/\bsleep[( ]/, runner)

    # The reason, not silence.
    assert_includes runner, 'report.note("no create operation resolved; lifecycle scenarios not applicable")'
    assert_includes runner, 'report.note("see diagnostics.json for ROLE-UNRESOLVED-001 (role=create)")'
    assert_includes runner, "report.note(\"check_conditions is compiled from the create request schema"

    # check_conditions is compiled entirely from the create request schema, so
    # with no create there is nothing to assert and nothing is emitted.
    refute_includes runner, "service.check_conditions"
    refute_includes runner, "service.create_request"

    # The resource comes from the seed endpoint instead.
    assert_includes runner, "SeedonlyMock::SEED_PATH"
    assert_includes runner, "the provider is seeded with a resource in state pending without any create call"
    assert_includes runner, "fetch_status polls /settlements/{settlement_id} and decodes the seeded resource"
    assert_includes runner, "the provider state pending is mapped onto the platform status in_progress"
    assert_includes runner, "an invalid X-Seedonly-Key is answered with HTTP 401"
    assert_includes runner, "fetch_status for an identifier the provider never issued is refused"
    assert_includes runner, "the control endpoint moves the seeded resource to its terminal state settled"
    assert_includes runner, "fetch_status reconciles the seeded resource to its final approved state"

    # A signed callback is driven from the seeded resource exactly as it is
    # from a created one.
    assert_includes runner, "process_callback verifies the hmac-sha256 signature over the raw body"
    assert_includes runner, "a webhook whose body was tampered with after signing is refused"

    # The API key the document also declares on the inbound operation is a
    # credential the compiled handler compares, so the run drives it too.
    assert_includes runner, "the delivered webhook carries the api_key credential in X-Seedonly-Key"
    assert_includes runner, "a webhook carrying the wrong api_key credential is refused"
  end

  def test_a_specification_without_a_create_operation_runs_green_end_to_end
    with_no_create_workspace do |conformance|
      stdout, stderr, status = ConformanceFixture.run_ruby("run.rb", chdir: conformance)

      assert status.success?, "run.rb exited #{status.exitstatus}\n#{stdout}\n#{stderr}"
      assert_match(/^15 checks, 0 failures$/, stdout)
      refute_includes stdout, "FAIL"
      assert_includes stdout, "  note no create operation resolved"
    end
  end

  def test_notes_are_not_counted_as_checks
    with_no_create_workspace do |conformance|
      stdout, _stderr, _status = ConformanceFixture.run_ruby("run.rb", chdir: conformance)
      counted = stdout.lines.count { |line| line.match?(/^  (?:ok|FAIL) /) }
      noted = stdout.lines.count { |line| line.start_with?("  note ") }

      assert_operator noted, :>, 0, "the create-less run states no reason at all"
      assert_match(/^#{counted} checks, /, stdout.lines.last(3).join)
    end
  end

  def test_a_missing_status_role_is_reported_rather_than_passed_over
    novapay = ConformanceFixture.runner("novapay")
    refute_includes novapay, "no status operation resolved"

    runner = no_status_runner
    assert_includes runner, 'report.note("no status operation resolved; polling scenarios not applicable")'
    assert_includes runner, 'report.note("see diagnostics.json for ROLE-UNRESOLVED-001 (role=status)")'
    refute_includes runner, "service.fetch_status"

    # Neither role binds, yet the callback the provider does declare is still
    # driven from a seeded resource all the way through process_callback.
    assert_includes runner, "the provider is seeded with a resource in state pending"
    assert_includes runner, "process_callback verifies the hmac-sha256 signature over the raw body"
  end

  def test_a_specification_with_only_a_callback_still_drives_process_callback
    with_workspace_for(no_status_context, no_status_runner) do |conformance|
      stdout, stderr, status = ConformanceFixture.run_ruby("run.rb", chdir: conformance)

      assert status.success?, "run.rb exited #{status.exitstatus}\n#{stdout}\n#{stderr}"
      assert_match(/^10 checks, 0 failures$/, stdout)
      assert_includes stdout, "a webhook whose body was tampered with after signing is refused"
    end
  end

  # The placeholder wording the conformance ratchet counts by is a literal in
  # this template; changing it silently would make the ratchet miscount.
  def test_the_unexercised_callback_placeholder_keeps_its_recorded_wording
    refute_includes ConformanceFixture.runner("fintrail"), "callback signing is jws-rs256"
    assert_includes ConformanceFixture.runner("cascade"),
      'report.check("callback signing is unresolved, so process_callback is not exercised here")'
  end

  def test_runner_exits_non_zero_when_the_provider_disagrees
    ConformanceFixture.with_workspace("novapay") do |_directory, conformance|
      # Break exactly one compiled fact - the minor-unit scale - and the loop
      # must catch it as a real HTTP rejection rather than a green run.
      service = File.join(conformance, "..", "novapay_service.rb")
      source = File.read(service)
      File.write(service, source.sub('MONEY_SCALE = "100.0"', 'MONEY_SCALE = "1.0"'))

      stdout, _stderr, status = ConformanceFixture.run_ruby("run.rb", chdir: conformance)

      refute status.success?, stdout
      assert_includes stdout, "FAIL"
      refute_match(/^\d+ checks, 0 failures$/, stdout)
    end
  end

  private

  # The compiler is driven exactly the way the CLI drives it, so the roles the
  # classifier refuses to bind are the ones the harness has to cope with.
  def no_create_context
    @no_create_context ||= compile_inline(NO_CREATE_SPEC, "seedonly")
  end

  def no_create_runner
    @no_create_runner ||= PayCompiler::Conformance::RunnerRenderer.new(no_create_context).render
  end

  # The same specification with its status route removed: neither create nor
  # status binds, so only the callback is left and the run has to say so.
  def no_status_context
    @no_status_context ||= compile_inline(
      NO_CREATE_SPEC.sub(/  \/settlements\/\{settlement_id\}:.*?(?=  \/webhooks\/settlement:)/m, ""),
      "seedonly_notify",
    )
  end

  def no_status_runner
    @no_status_runner ||= PayCompiler::Conformance::RunnerRenderer.new(no_status_context).render
  end

  def compile_inline(document, provider)
    Dir.mktmpdir("paycompiler-inline-spec") do |directory|
      path = File.join(directory, "spec.yaml")
      File.write(path, document)
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: path,
        provider_name: provider,
        profile: ConformanceFixture.profile,
        optimize: false,
      )
      raise "inline analysis failed: #{result.diagnostics.map(&:to_s)}" unless result.compilation

      PayCompiler::Emission::Context.new(result.compilation)
    end
  end

  def with_no_create_workspace(&block)
    with_workspace_for(no_create_context, no_create_runner, &block)
  end

  # Lays the four artifacts out the way the pipeline does, for a context the
  # shared fixture does not know about.
  def with_workspace_for(context, runner)
    Dir.mktmpdir("paycompiler-inline-workspace") do |directory|
      conformance = File.join(directory, "conformance")
      Dir.mkdir(conformance)
      File.write(File.join(directory, context.service_filename), PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      File.write(File.join(conformance, "mock_provider.rb"), PayCompiler::Conformance::MockServerRenderer.new(context).render)
      File.write(File.join(conformance, "platform_contract.rb"), PayCompiler::Conformance::HarnessRenderer.new(context).render)
      File.write(File.join(conformance, "run.rb"), runner)
      yield conformance
    end
  end
end
