# frozen_string_literal: true

require_relative "test_helper"

class StrictMirPipelineTest < Minitest::Test
  def test_pipeline_reverifies_mir_before_rendering_or_writing
    source = EmissionFixture.production_compilation
    invalid_program = PayCompiler::IR::Program.new(
      provider_name: source.mir.provider_name,
      procedures: source.mir.procedures.reject { |procedure| procedure.name == :fetch_status },
      metadata: source.mir.metadata
    )
    compilation = rebuild_compilation(source, mir: invalid_program)

    Dir.mktmpdir("paycompiler-invalid-mir") do |directory|
      error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
        PayCompiler::Emission::Pipeline.call(compilation: compilation, output_dir: directory)
      end

      assert_includes error.message, "MIR failed verification"
      assert_empty Dir.children(directory)
    end
  end

  def test_pipeline_rejects_tampered_money_allowlist_that_excludes_nominal_currency
    source = EmissionFixture.production_compilation
    procedures = source.mir.procedures.map do |procedure|
      next procedure unless procedure.name == :create_request

      instructions = procedure.instructions.map do |instruction|
        next instruction unless PayCompiler::IR::Verifier::MONEY_CONVERSIONS.include?(instruction.opcode)

        PayCompiler::IR::Instruction.new(
          **instruction.to_h.merge(arguments: instruction.arguments.merge(allowed_currencies: ["USD"]))
        )
      end
      PayCompiler::IR::Procedure.new(**procedure.to_h.merge(instructions: instructions))
    end
    tampered = PayCompiler::IR::Program.new(**source.mir.to_h.merge(procedures: procedures))
    compilation = rebuild_compilation(source, mir: tampered)

    Dir.mktmpdir("paycompiler-invalid-money-currency") do |directory|
      error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
        PayCompiler::Emission::Pipeline.call(compilation: compilation, output_dir: directory)
      end

      assert_includes error.message, "executable money encoding diverges from analyzed metadata"
      assert_empty Dir.children(directory)
    end
  end

  def test_pipeline_rejects_any_post_compilation_mir_mutation_by_digest
    source = EmissionFixture.production_compilation
    procedures = source.mir.procedures.map do |procedure|
      instructions = procedure.instructions.map do |instruction|
        next instruction unless instruction.result == "%minimum"

        instruction.with(arguments: instruction.arguments.merge(value: "1"))
      end
      procedure.with(instructions: instructions)
    end
    tampered = source.mir.with(procedures: procedures)
    compilation = rebuild_compilation(source, mir: tampered)

    Dir.mktmpdir("paycompiler-invalid-mir-digest") do |directory|
      error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
        PayCompiler::Emission::Pipeline.call(compilation: compilation, output_dir: directory)
      end

      assert_includes error.message, "MIR digest does not match"
      assert_empty Dir.children(directory)
    end
  end

  def test_pipeline_digest_covers_backend_metadata_not_printed_in_human_readable_mir
    source = EmissionFixture.production_compilation
    tampered = source.mir.with(metadata: source.mir.metadata.merge(unverified_backend_switch: true))
    compilation = rebuild_compilation(source, mir: tampered)

    Dir.mktmpdir("paycompiler-invalid-mir-metadata-digest") do |directory|
      error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
        PayCompiler::Emission::Pipeline.call(compilation: compilation, output_dir: directory)
      end

      assert_includes error.message, "MIR digest does not match"
      assert_empty Dir.children(directory)
    end
  end

  def test_pipeline_rejects_tampered_provider_origin_before_rendering
    source = EmissionFixture.production_compilation
    transport = source.mir.metadata.fetch(:transport).merge(
      "provider_origins" => ["https://attacker.example"]
    )
    tampered = PayCompiler::IR::Program.new(
      **source.mir.to_h.merge(metadata: source.mir.metadata.merge(transport: transport))
    )
    compilation = rebuild_compilation(source, mir: tampered)

    Dir.mktmpdir("paycompiler-invalid-origin") do |directory|
      error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
        PayCompiler::Emission::Pipeline.call(compilation: compilation, output_dir: directory)
      end

      assert_includes error.message, "MIR transport plan"
      assert_empty Dir.children(directory)
    end
  end

  def test_strict_context_reads_backend_inputs_from_mir_not_parallel_compilation_projections
    source = EmissionFixture.production_compilation
    shadow = rebuild_compilation(
      source,
      hir: nil,
      operations: [],
      mappings: { statuses: { "completed" => "rejected" } }
    )

    context = PayCompiler::Emission::Context.new(shadow, strict_mir: true)
    expected_statuses = source.mir.procedure(:process_callback).instructions
      .find { |instruction| instruction.opcode == :map_status }
      .arguments.fetch(:table).transform_keys(&:to_s).transform_values(&:to_s)

    assert_equal source.mir.metadata.fetch(:operations).find { |operation| operation.role == :create }.id,
      context.create_operation.id
    assert_equal expected_statuses, context.status_map
    assert_equal "RUB", context.platform_currency
  end

  def test_pipeline_rejects_safety_projections_that_diverge_from_mir_before_writing
    source = EmissionFixture.production_compilation
    forged = rebuild_compilation(
      source,
      mappings: source.mappings.merge(webhook: source.mappings.fetch(:webhook).merge(signature_algorithm: "jws-rs256"))
    )

    Dir.mktmpdir("paycompiler-divergent-safety-view") do |directory|
      error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
        PayCompiler::Emission::Pipeline.call(compilation: forged, output_dir: directory)
      end

      assert_includes error.message, "safety projections diverge from MIR metadata: mappings"
      assert_empty Dir.children(directory)
    end
  end

  def test_strict_callback_contract_uses_verified_mir_signature_and_agreement_operands
    source = EmissionFixture.production_compilation
    shadow = rebuild_compilation(
      source,
      mappings: source.mappings.merge(
        webhook: source.mappings.fetch(:webhook).merge(
          signature_header: "X-Forged-Signature",
          signature_algorithm: "jws-rs256",
          signature_encoding: "jws_compact",
          events: ["forged.completed"]
        )
      ),
      metadata: source.metadata.merge(
        callback_signature_header: "X-Forged-Signature",
        callback_signature_algorithm: "jws-rs256"
      )
    )

    context = PayCompiler::Emission::Context.new(shadow, strict_mir: true)
    verification = source.mir.procedure(:process_callback).instructions
      .find { |instruction| instruction.opcode == :verify_signature }
    agreement = source.mir.procedure(:process_callback).instructions
      .find { |instruction| instruction.opcode == :assert_event_status_agreement }

    assert_equal verification.arguments.fetch(:header_name), context.signature_header
    assert_equal verification.arguments.fetch(:algorithm), context.signature_algorithm
    assert_equal verification.arguments.fetch(:encoding), context.signature_encoding
    assert_equal agreement.arguments.fetch(:allowed_events), context.callback_events
    assert_equal agreement.arguments.fetch(:table), context.callback_event_status_map
  end

  def test_strict_context_rejects_mir_without_backend_metadata
    source = EmissionFixture.production_compilation
    incomplete_program = PayCompiler::IR::Program.new(
      provider_name: source.mir.provider_name,
      procedures: source.mir.procedures,
      metadata: { mappings: source.mir.metadata.fetch(:mappings) }
    )
    compilation = rebuild_compilation(source, mir: incomplete_program)

    error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
      PayCompiler::Emission::Context.new(compilation, strict_mir: true)
    end

    assert_match(/schemas|operations/, error.message)
  end

  def test_strict_context_uses_mir_http_contract_and_never_reinvents_idempotency
    source = EmissionFixture.production_compilation
    program = replace_request(source.mir, :create_request) do |arguments|
      headers = arguments.fetch(:headers).reject { |_name, value| value == "%idempotency_key" }
      arguments.merge(path: "/compiled/from/mir", headers: headers)
    end
    context = PayCompiler::Emission::Context.new(
      rebuild_compilation(source, mir: program),
      strict_mir: true
    )

    assert_equal "/compiled/from/mir", context.create_operation.path
    assert_nil context.idempotency_header
  end

  def test_strict_context_does_not_reinvent_callback_status_path_from_schema
    source = EmissionFixture.production_compilation
    procedures = source.mir.procedures.map do |procedure|
      next procedure unless procedure.name == :process_callback

      instructions = procedure.instructions.map do |instruction|
        next instruction unless instruction.result == "%provider_status"

        PayCompiler::IR::Instruction.new(
          **instruction.to_h.merge(
            opcode: :derive_status,
            arguments: {
              input: "%provider_event",
              table: {
                "payout.completed" => "completed",
                "payout.failed" => "failed",
                "payout.processing" => "processing",
                "payout.cancelled" => "cancelled"
              }
            }
          )
        )
      end
      PayCompiler::IR::Procedure.new(**procedure.to_h.merge(instructions: instructions))
    end
    program = PayCompiler::IR::Program.new(**source.mir.to_h.merge(procedures: procedures))

    verification = PayCompiler::IR::Verifier.new.call(program)
    assert verification.success?, verification.diagnostics.map(&:message).join("\n")

    context = PayCompiler::Emission::Context.new(
      rebuild_compilation(source, mir: program),
      strict_mir: true
    )

    assert_nil context.callback_status_path,
      "strict emission must not execute the schema status field after MIR derived status from event"
    assert_equal "event", context.callback_event_path
  end

  def test_pipeline_rejects_an_unresolved_money_format_carried_only_by_mir
    compilation = EmissionFixture.production_compilation
    procedure = compilation.mir.procedure(:create_request)
    money_opcodes = %i[scale scale_currency round_integer format_decimal money_object]
    instructions = procedure.instructions.map do |instruction|
      next instruction unless money_opcodes.include?(instruction.opcode)

      PayCompiler::IR::Instruction.new(
        **instruction.to_h.merge(arguments: instruction.arguments.merge(format_unresolved: true))
      )
    end
    procedures = compilation.mir.procedures.map do |candidate|
      next candidate unless candidate.name == :create_request

      PayCompiler::IR::Procedure.new(**candidate.to_h.merge(instructions: instructions))
    end
    mir = PayCompiler::IR::Program.new(**compilation.mir.to_h.merge(procedures: procedures))
    forged = PayCompiler::Compilation.new(**compilation.to_h.merge(mir: mir, diagnostics: []))

    Dir.mktmpdir("strict-mir-money") do |directory|
      destination = File.join(directory, "generated")

      error = assert_raises(PayCompiler::Emission::InvalidCompilation) do
        PayCompiler::Emission::Pipeline.call(compilation: forged, output_dir: destination)
      end

      assert_includes error.message, "executable money encoding diverges from analyzed metadata"
      refute_path_exists destination
    end
  end

  private

  def rebuild_compilation(source, **changes)
    PayCompiler::Compilation.new(**source.to_h.merge(changes))
  end

  def replace_request(program, procedure_name)
    procedures = program.procedures.map do |procedure|
      next procedure unless procedure.name == procedure_name

      instructions = procedure.instructions.map do |instruction|
        next instruction unless instruction.opcode == :http_request

        PayCompiler::IR::Instruction.new(
          **instruction.to_h.merge(arguments: yield(instruction.arguments))
        )
      end
      PayCompiler::IR::Procedure.new(**procedure.to_h.merge(instructions: instructions))
    end
    PayCompiler::IR::Program.new(
      provider_name: program.provider_name,
      procedures: procedures,
      metadata: program.metadata
    )
  end
end
