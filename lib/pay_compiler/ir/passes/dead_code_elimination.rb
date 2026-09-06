# frozen_string_literal: true

require_relative "../pass_manager"

module PayCompiler
  module IR
    module Passes
      # Removes instructions whose result nobody reads and that cannot be
      # observed in any other way.
      #
      # An instruction is a removal candidate only when all three hold:
      #
      #   * it defines a value (`result` is present) - an instruction with no
      #     result exists purely for its effect;
      #   * `Instruction#pure?` is true - that already excludes `guard`,
      #     `return` and `unsupported`;
      #   * it declares none of the protected effects.
      #
      # Liveness roots are the terminator operands plus the operands of every
      # non-candidate instruction; liveness is then the transitive closure over
      # definitions. The outer loop re-runs the closure until it reaches a fixed
      # point, so a chain of dead definitions collapses in a single call.
      #
      # `%response.status` counts as a use of `%response`: references are
      # normalized to their base value before lookup, which is what stops the
      # pass from leaving a dangling reference behind.
      class DeadCodeElimination
        PROTECTED_EFFECTS = %i[io crypto raises control].freeze
        MAX_ITERATIONS = 64

        attr_reader :removals

        def initialize
          @removals = []
        end

        def name
          :dead_code_elimination
        end

        def call(program)
          @removals = []
          Program.new(
            provider_name: program.provider_name,
            procedures: program.procedures.map { |procedure| optimize_procedure(procedure) },
            metadata: program.metadata.merge(
              optimized: true,
              passes: Array(program.metadata[:passes]) + ["dce"]
            )
          )
        end

        private

        def optimize_procedure(procedure)
          instructions = procedure.instructions
          removed_any = false

          MAX_ITERATIONS.times do
            live = live_values(instructions, procedure.terminator)
            dead, kept = instructions.partition { |instruction| candidate?(instruction) && !live.key?(instruction.result) }
            break if dead.empty?

            dead.each { |instruction| record(procedure, instruction) }
            instructions = kept
            removed_any = true
          end

          return procedure unless removed_any

          Procedure.new(
            name: procedure.name,
            parameters: procedure.parameters,
            return_type: procedure.return_type,
            instructions: instructions,
            terminator: procedure.terminator,
            metadata: procedure.metadata.merge(optimized: true)
          )
        end

        def live_values(instructions, terminator)
          definitions = {}
          instructions.each { |instruction| definitions[instruction.result] = instruction if instruction.result }

          worklist = terminator.references.map { |reference| ValueReferences.base(reference) }
          instructions.each do |instruction|
            next if candidate?(instruction)

            instruction.references.each { |reference| worklist << ValueReferences.base(reference) }
          end

          live = {}
          until worklist.empty?
            value = worklist.shift
            next if live.key?(value)

            live[value] = true
            definition = definitions[value]
            next unless definition

            definition.references.each { |reference| worklist << ValueReferences.base(reference) }
          end
          live
        end

        def candidate?(instruction)
          return false if instruction.result.nil?
          return false unless instruction.pure?

          (instruction.effects & PROTECTED_EFFECTS).empty?
        end

        def record(procedure, instruction)
          @removals << PassManager::Removal.new(
            pass: name,
            procedure: procedure.name,
            result: instruction.result,
            opcode: instruction.opcode,
            reason: "#{instruction.result} is never read and #{instruction.opcode} has no effects"
          )
        end
      end
    end
  end
end
