# frozen_string_literal: true

require "minitest/autorun"

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "pay_compiler"

# The pass pipeline is wired into lib/pay_compiler.rb separately; requiring the
# files here keeps the suite runnable either way (require is idempotent).
require "pay_compiler/ir/pass_manager"
require "pay_compiler/ir/passes/dead_code_elimination"
require "pay_compiler/ir/passes/common_subexpression_elimination"
require "pay_compiler/ir/passes/redundant_check_elimination"
require_relative "../support/target_profile_fixture"

module IRTestSupport
  ROOT = File.expand_path("../..", __dir__)
  PROFILE_PATH = File.join(ROOT, "profiles/space_payments.v1.yml")
  SPECIFICATIONS = {
    novapay: "docs/provider_api.yaml",
    fintrail: "docs/specs/fintrail.yaml",
    steppepay: "docs/specs/steppepay.yaml",
    cascade: "docs/specs/cascade.yaml",
    tollgate: "docs/specs/tollgate.yaml"
  }.freeze
  PROFILE_CURRENCIES = {
    novapay: "RUB",
    fintrail: "EUR",
    steppepay: "KZT",
    cascade: "USD",
    tollgate: "EUR"
  }.freeze

  # Mutable on purpose: memoises one provider-compatible test compilation per
  # specification. Default-profile incompatibility is covered end-to-end.
  LOWERED = {} # rubocop:disable Style/MutableConstant
  MONEY = PayCompiler::Domain::Types::Money.new(currency: "RUB", scale: :major, representation: :decimal).freeze
  MINOR_MONEY = PayCompiler::Domain::Types::Money.new(currency: "RUB", scale: :minor, representation: :integer).freeze
  BOOLEAN = PayCompiler::Domain::Types::BOOLEAN
  RESULT = PayCompiler::Domain::Types::RESULT
  RESPONSE = PayCompiler::Domain::Types::RESPONSE

  def profile
    @profile ||= PayCompiler::Domain::TargetProfile.load(PROFILE_PATH)
  end

  def profile_for(provider)
    TargetProfileFixture.for_currency(PROFILE_CURRENCIES.fetch(provider))
  end

  # Unoptimized (-O 0) MIR straight out of the lowerer.
  def lowered(provider)
    LOWERED[provider] ||= begin
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: File.join(ROOT, SPECIFICATIONS.fetch(provider)),
        provider_name: provider.to_s,
        profile: profile_for(provider),
        optimize: false
      )
      raise "#{provider} failed analysis: #{result.diagnostics.join("\n")}" unless result.compilation

      result.compilation.mir
    end
  end

  def optimize(program, level: :O1, **options)
    PayCompiler::IR::PassManager.new(level: level, **options).call(program)
  end

  def instruction_count(program)
    program.procedures.sum { |procedure| procedure.instructions.length }
  end

  def all_instructions(program)
    program.procedures.flat_map(&:instructions)
  end

  # The observable surface a pass may never touch: which effects happen, and
  # under which opcode. Arguments may legitimately be rewritten by CSE.
  def effect_signature(program)
    all_instructions(program)
      .reject { |instruction| instruction.effects.empty? }
      .map { |instruction| [instruction.opcode, instruction.effects.sort] }
      .sort
  end

  def printed(program)
    PayCompiler::IR::Printer.new.print(program)
  end

  def instruction(opcode:, result: nil, arguments: {}, type: nil, effects: [])
    PayCompiler::IR::Instruction.new(
      result: result, opcode: opcode, arguments: arguments, type: type, effects: effects
    )
  end

  def terminator(opcode: :return, arguments: { value: "success" }, targets: {})
    PayCompiler::IR::Terminator.new(opcode: opcode, arguments: arguments, targets: targets)
  end

  def procedure(name:, instructions: [], terminator: nil, parameters: { operation: "Operation" }, return_type: RESULT)
    PayCompiler::IR::Procedure.new(
      name: name,
      parameters: parameters,
      return_type: return_type,
      instructions: instructions,
      terminator: terminator || self.terminator,
      metadata: {}
    )
  end

  # Builds a program that satisfies the contract procedure set so a verifier
  # assertion is about the thing under test and nothing else.
  def program(*procedures, provider_name: "testpay")
    given = procedures.map(&:name)
    filler = (PayCompiler::IR::Verifier::REQUIRED_PROCEDURES - given).map { |name| procedure(name: name) }
    PayCompiler::IR::Program.new(
      provider_name: provider_name,
      procedures: procedures + filler,
      metadata: {}
    )
  end

  def diagnostic_codes(result)
    result.diagnostics.map(&:code)
  end

  def fatal_messages(result)
    result.diagnostics.select(&:fatal?).map(&:message)
  end

  # check_conditions body of the NovaPay shape, already constant folded.
  def minimum_amount_check(procedure_name: :check_conditions, minimum: "1000", parameters: { operation: "Operation", request_method: "RequestMethod" })
    procedure(
      name: procedure_name,
      parameters: parameters,
      instructions: [
        instruction(result: "%amount", opcode: :load, arguments: { path: "operation.amount" }, type: MONEY),
        instruction(result: "%minimum", opcode: :const, arguments: { value: minimum }, type: MONEY),
        instruction(result: "%amount_ok", opcode: :compare_gte, arguments: { left: "%amount", right: "%minimum" }, type: BOOLEAN),
        instruction(opcode: :guard, arguments: { predicate: "%amount_ok", failure: "amount_too_low" }, type: RESULT, effects: [:control])
      ]
    )
  end
end
