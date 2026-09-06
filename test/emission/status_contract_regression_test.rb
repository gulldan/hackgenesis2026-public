# frozen_string_literal: true

require "psych"
require_relative "test_helper"

class StatusContractRegressionTest < Minitest::Test
  ROOT = EmissionFixture::ROOT
  SPEC_PATH = File.join(ROOT, "docs/provider_api.yaml")
  PROFILE_PATH = File.join(ROOT, "profiles/space_payments.v1.yml")

  def setup
    @profile = PayCompiler::Domain::TargetProfile.load(PROFILE_PATH)
  end

  def test_independent_open_status_schema_does_not_inherit_create_enum
    Dir.mktmpdir("paycompiler-independent-status") do |directory|
      document = load_document
      schema = deep_copy(document.dig("components", "schemas", "PayoutResponse"))
      schema.dig("properties", "status").delete("enum")
      document.fetch("components").fetch("schemas")["OpenPayoutStatusResponse"] = schema
      document.dig("paths", "/payouts/{payout_id}", "get", "responses", "200", "content", "application/json")[
        "schema"
      ] = { "$ref" => "#/components/schemas/OpenPayoutStatusResponse" }
      spec_path = write_document(document, directory, "independent-status.yaml")

      compiled = compile(spec_path, provider: "novapay_independent_status")

      # The open vocabulary is reported against the schema that actually
      # carries it, exactly once — the create enum is not smuggled in to make
      # the status response look closed.
      assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
      refute_predicate compiled, :releasable?, "an open status vocabulary may not be cleared for production"
      diagnostics = compiled.diagnostics.select { |item| item.code == "STATUS-VOCAB-OPEN-001" }
      assert_equal 1, diagnostics.length
      diagnostic = diagnostics.fetch(0)
      assert_equal "#/components/schemas/OpenPayoutStatusResponse/properties/status", diagnostic.pointer
      assert_equal "getPayoutStatus", diagnostic.details.fetch(:operation_id)
      assert_equal "status", diagnostic.details.fetch(:role)

      output = File.join(directory, "generated")
      generated = generate(spec_path, provider: "novapay_independent_status", output: output)

      # The artifacts are the evidence needed to close the vocabulary, so they
      # are written; the release verdict is what withholds the integration.
      assert_predicate generated, :success?, generated.diagnostics.join("\n")
      refute_predicate generated, :releasable?
      assert_includes generated.blocking_diagnostics.map(&:code), "STATUS-VOCAB-OPEN-001"
      assert_includes generated.artifacts.keys, "INTEGRATION.md"
      assert_includes generated.artifacts.keys, "diagnostics.json"
      published = JSON.parse(File.binread(generated.artifacts.fetch("diagnostics.json")))
      assert_includes published.map { |item| item["code"] }, "STATUS-VOCAB-OPEN-001"
    end
  end

  def test_any_of_response_and_event_wrappers_compile_generate_and_run
    Dir.mktmpdir("paycompiler-anyof-status") do |directory|
      document = load_document
      schemas = document.fetch("components").fetch("schemas")
      payout = schemas.fetch("PayoutResponse")
      payout_values = payout.dig("properties", "status", "enum")
      schemas["PayoutResponse"] = any_of_object(payout, field: "status", values: payout_values)

      webhook = deep_copy(schemas.fetch("WebhookPayload"))
      webhook.fetch("properties").delete("status")
      webhook["required"] = Array(webhook["required"]) - ["status"]
      events = webhook.dig("properties", "event", "enum")
      schemas["WebhookPayload"] = any_of_object(webhook, field: "event", values: events)
      spec_path = write_document(document, directory, "anyof-status.yaml")

      compiled = compile(spec_path, provider: "novapay_anyof")

      assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
      assert_equal(
        {
          "cancelled" => "rejected",
          "completed" => "approved",
          "failed" => "rejected",
          "pending" => "in_progress",
          "processing" => "in_progress"
        },
        compiled.compilation.mappings.fetch(:statuses)
      )
      derivation = compiled.compilation.mir.procedure(:process_callback).instructions.find do |instruction|
        instruction.opcode == :derive_status
      end
      assert_equal "completed", derivation.arguments.fetch(:table).fetch("payout.completed")

      generated = generate(
        spec_path,
        provider: "novapay_anyof",
        output: File.join(directory, "generated")
      )
      assert_predicate generated, :success?, generated.diagnostics.join("\n")

      with_generated_service(generated) do |service, context|
        secret = "anyof-callback-secret"
        ENV["#{context.env_prefix}_CALLBACK_SECRET"] = secret
        raw_body = JSON.generate(event: "payout.completed", payout_id: "np-anyof")
        signature = OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body)

        result = service.process_callback(
          raw_body: raw_body,
          headers: { "X-NovaPay-Signature" => signature }
        )

        assert result.ok?, result.inspect
        assert_equal "approved", result[:status]
      ensure
        ENV.delete("#{context.env_prefix}_CALLBACK_SECRET")
      end
    end
  end

  def test_idempotent_409_vocabulary_is_inferred_and_executable_under_response_permutation
    Dir.mktmpdir("paycompiler-idempotent-status") do |directory|
      variants = [false, true].map do |reverse|
        document = load_document
        schemas = document.fetch("components").fetch("schemas")
        duplicate = deep_copy(schemas.fetch("PayoutResponse"))
        duplicate.dig("properties", "status")["enum"] = ["created"]
        schemas["DuplicatePayoutResponse"] = duplicate
        responses = document.dig("paths", "/payouts", "post", "responses")
        responses.fetch("409").fetch("content").fetch("application/json")["schema"] = {
          "$ref" => "#/components/schemas/DuplicatePayoutResponse"
        }
        document.dig("paths", "/payouts", "post")["responses"] = responses.to_a.reverse.to_h if reverse
        spec_path = write_document(document, directory, "idempotent-#{reverse ? 'reversed' : 'original'}.yaml")
        [spec_path, compile(spec_path, provider: "novapay_idempotent")]
      end

      variants.each do |_spec_path, compiled|
        assert_predicate compiled, :success?, compiled.diagnostics.join("\n")
        assert_equal "in_progress", compiled.compilation.mappings.fetch(:statuses).fetch("created")
        request = create_http_request(compiled.compilation)
        assert_includes request.arguments.fetch(:success_statuses), "409"
        assert_equal "status", request.arguments.dig(:response_paths, :status)
      end
      assert_equal(
        variants.first.last.compilation.mappings.fetch(:statuses),
        variants.last.last.compilation.mappings.fetch(:statuses)
      )

      generated = generate(
        variants.first.first,
        provider: "novapay_idempotent",
        output: File.join(directory, "generated")
      )
      assert_predicate generated, :success?, generated.diagnostics.join("\n")

      with_generated_service(generated) do |service, _context|
        response = Struct.new(:code, :body, :headers).new(
          "409",
          JSON.generate(
            id: "np-idempotent",
            external_id: "op-idempotent",
            status: "created",
            amount: 150_000,
            currency: "RUB"
          ),
          {}
        )
        service.define_singleton_method(:perform_request) { |*args, **kwargs| response }

        result = service.create_request(valid_operation)

        assert result.ok?, result.inspect
        assert_equal "in_progress", result[:status]
        assert_equal "np-idempotent", result[:provider_operation_id]
      end
    end
  end

  def test_runtime_409_success_follows_the_lowered_action_not_the_description
    Dir.mktmpdir("paycompiler-idempotent-action") do |directory|
      conflict_document = load_document
      conflict_response = conflict_document.dig("paths", "/payouts", "post", "responses", "409")
      conflict_response["description"] = "Duplicate request"
      conflict_response.dig("content", "application/json")["schema"] = {
        "$ref" => "#/components/schemas/ErrorResponse"
      }
      conflict_path = write_document(conflict_document, directory, "conflict.yaml")
      conflict = compile(conflict_path, provider: "novapay_conflict")
      assert_predicate conflict, :success?, conflict.diagnostics.join("\n")

      conflict_context = PayCompiler::Emission::Context.new(conflict.compilation)
      conflict_create = conflict_context.create_operation
      assert_equal "conflict", conflict_context.response_actions(conflict_create).fetch("409")
      refute_includes conflict_context.success_codes(conflict_create), 409

      conflict_generated = generate(
        conflict_path,
        provider: "novapay_conflict",
        output: File.join(directory, "conflict-generated")
      )
      assert_predicate conflict_generated, :success?, conflict_generated.diagnostics.join("\n")
      with_generated_service(conflict_generated) do |service, _context|
        response = Struct.new(:code, :body, :headers).new(
          "409",
          JSON.generate(error: { code: "conflict", message: "duplicate" }),
          {}
        )
        service.define_singleton_method(:perform_request) { |*args, **kwargs| response }

        result = service.create_request(valid_operation)

        refute result.ok?, result.inspect
        assert_equal "provider.conflict", result.message
      end

      successful_document = load_document
      successful_response = successful_document.dig("paths", "/payouts", "post", "responses", "409")
      successful_response["description"] = "Request could not be completed"
      successful_path = write_document(successful_document, directory, "successful.yaml")
      successful = compile(successful_path, provider: "novapay_replay")
      assert_predicate successful, :success?, successful.diagnostics.join("\n")

      successful_context = PayCompiler::Emission::Context.new(successful.compilation)
      successful_create = successful_context.create_operation
      assert_equal "idempotent_success", successful_context.response_actions(successful_create).fetch("409")
      assert_includes successful_context.success_codes(successful_create), 409

      generated = generate(
        successful_path,
        provider: "novapay_replay",
        output: File.join(directory, "generated")
      )
      assert_predicate generated, :success?, generated.diagnostics.join("\n")
      with_generated_service(generated) do |service, _context|
        response = Struct.new(:code, :body, :headers).new(
          "409",
          JSON.generate(
            id: "np-idempotent",
            external_id: "op-idempotent",
            status: "pending",
            amount: 150_000,
            currency: "RUB"
          ),
          {}
        )
        service.define_singleton_method(:perform_request) { |*args, **kwargs| response }

        result = service.create_request(valid_operation)

        assert result.ok?, result.inspect
        assert_equal "np-idempotent", result[:provider_operation_id]
      end
    end
  end

  private

  def load_document
    Psych.safe_load(File.binread(SPEC_PATH), aliases: false)
  end

  def deep_copy(value)
    Marshal.load(Marshal.dump(value))
  end

  def any_of_object(schema, field:, values:)
    source = deep_copy(schema)
    common_properties = source.fetch("properties").reject { |name, _value| name == field }
    required = Array(source["required"])
    {
      "type" => "object",
      "anyOf" => values.map do |value|
        {
          "type" => "object",
          "required" => deep_copy(required),
          "properties" => deep_copy(common_properties).merge(
            field => { "type" => "string", "const" => value }
          )
        }
      end
    }
  end

  def write_document(document, directory, filename)
    path = File.join(directory, filename)
    File.binwrite(path, Psych.dump(document))
    path
  end

  def compile(spec_path, provider:)
    PayCompiler::Application::CompileSpecification.new.call(
      spec_path: spec_path,
      provider_name: provider,
      profile: @profile,
      optimize: false
    )
  end

  def generate(spec_path, provider:, output:)
    PayCompiler::Application::GenerateIntegration.new.call(
      spec_path: spec_path,
      provider_name: provider,
      profile: @profile,
      output_dir: output
    )
  end

  def create_http_request(compilation)
    compilation.mir.procedure(:create_request).instructions.find do |instruction|
      instruction.opcode == :http_request && instruction.arguments[:role] == :create
    end
  end

  def valid_operation
    {
      amount: BigDecimal("1500"),
      currency: "RUB",
      id: "op-idempotent",
      payout_requisite: { sbp: { phone: "79001234567", bank_code: "044525225" } }
    }
  end

  def with_generated_service(generated)
    context = PayCompiler::Emission::Context.new(generated.compilation)
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    load generated.artifacts.fetch("conformance/platform_contract.rb")
    load generated.artifacts.fetch(context.service_filename)
    service_class = Provider.const_get("#{context.provider_class}Service")
    yield service_class.new, context
  ensure
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
  end
end
