# frozen_string_literal: true

require "bigdecimal"

require_relative "../pass_manager"

module PayCompiler
  module IR
    module Passes
      # Folds a provider-unit threshold back into platform units.
      #
      #   %p = scale input: %amount, factor: 100 : Money<RUB,minor,integer>
      #   %m = const value: 100000               : Money<RUB,minor,integer>
      #   %ok = compare_gte left: %p, right: %m  : Boolean
      #
      # becomes a comparison in the platform's own unit, which removes a runtime
      # conversion and - just as importantly - lets the redundant check pass
      # compare the constraint against the same constraint lowered elsewhere.
      #
      # The `scale` instruction is dropped only when the comparison was its sole
      # consumer; otherwise it is left for dead code elimination to judge.
      class ConstantFold
        attr_reader :removals

        def initialize
          @removals = []
        end

        def name
          :constant_fold
        end

        def call(program)
          @removals = []
          Program.new(
            provider_name: program.provider_name,
            procedures: program.procedures.map { |procedure| optimize_procedure(procedure) },
            metadata: program.metadata.merge(optimized: true, passes: Array(program.metadata[:passes]) + ["constant-fold"])
          )
        end

        private

        def optimize_procedure(procedure)
          instructions = procedure.instructions
          definitions = instructions.filter_map do |instruction|
            [instruction.result, instruction] if instruction.result
          end.to_h
          use_counts = Hash.new(0)
          instructions.each { |instruction| instruction.references.each { |reference| use_counts[reference] += 1 } }
          procedure.terminator.references.each { |reference| use_counts[reference] += 1 }
          replacements = {}
          removals = []

          instructions.each do |instruction|
            next unless instruction.opcode == :compare_gte

            left = definitions[instruction.arguments[:left]]
            right = definitions[instruction.arguments[:right]]
            next unless left&.opcode == :scale && right&.opcode == :const
            next unless left.arguments[:factor]

            source_ref = left.arguments.fetch(:input)
            source_definition = definitions[source_ref]
            next unless source_definition

            folded_value = BigDecimal(right.arguments.fetch(:value).to_s) / BigDecimal(left.arguments.fetch(:factor).to_s)
            replacements[right.result] = Instruction.new(
              result: right.result,
              opcode: :const,
              arguments: { value: normalize_decimal(folded_value) },
              type: source_definition.type,
              effects: right.effects,
              provenance: right.provenance
            )
            replacements[instruction.result] = Instruction.new(
              result: instruction.result,
              opcode: :compare_gte,
              arguments: instruction.arguments.merge(left: source_ref),
              type: instruction.type,
              effects: instruction.effects,
              provenance: instruction.provenance
            )
            next unless use_counts[left.result] == 1

            removals << left.result
            @removals << PassManager::Removal.new(
              pass: name,
              procedure: procedure.name,
              result: left.result,
              opcode: left.opcode,
              reason: "unit conversion folded into #{instruction.result}; threshold rewritten to #{source_definition.type}"
            )
          end

          optimized = instructions.filter_map do |instruction|
            next if instruction.result && removals.include?(instruction.result)

            replacements.fetch(instruction.result, instruction)
          end

          Procedure.new(
            name: procedure.name,
            parameters: procedure.parameters,
            return_type: procedure.return_type,
            instructions: optimized,
            terminator: procedure.terminator,
            metadata: procedure.metadata.merge(optimized: !replacements.empty?)
          )
        end

        def normalize_decimal(value)
          string = value.to_s("F")
          string.end_with?(".0") ? string.delete_suffix(".0") : string
        end
      end
    end
  end
end
