# frozen_string_literal: true

require_relative "../pass_manager"

module PayCompiler
  module IR
    module Passes
      # Merges pure instructions that compute the same value.
      #
      # Two instructions are the same expression when their opcode, their
      # canonicalized arguments and their type agree. The first definition wins
      # and stays exactly where it was; every later duplicate is dropped and all
      # of its uses (in later instructions and in the terminator) are rewritten
      # to the surviving value. Because arguments are rewritten through the
      # replacement map *before* the signature is computed, chains collapse in a
      # single forward walk: `%c = f(%b)` and `%b -> %a` becomes `%c = f(%a)`,
      # which then matches an earlier `f(%a)`.
      #
      # Only `Instruction#pure?` instructions are candidates, so `http_request`,
      # `verify_signature`, `guard`, `return` and `unsupported` are never
      # merged. The MIR has no store opcode, therefore a pure expression cannot
      # be invalidated by an intervening effect and no barrier is needed; add
      # one here the day a mutating opcode is introduced.
      class CommonSubexpressionElimination
        attr_reader :removals

        def initialize
          @removals = []
        end

        def name
          :common_subexpression_elimination
        end

        def call(program)
          @removals = []
          Program.new(
            provider_name: program.provider_name,
            procedures: program.procedures.map { |procedure| optimize_procedure(procedure) },
            metadata: program.metadata.merge(
              optimized: true,
              passes: Array(program.metadata[:passes]) + ["cse"]
            )
          )
        end

        private

        def optimize_procedure(procedure)
          available = {}
          replacements = {}
          kept = []

          procedure.instructions.each do |instruction|
            rewritten = rewrite_instruction(instruction, replacements)
            unless candidate?(rewritten)
              kept << rewritten
              next
            end

            key = signature(rewritten)
            previous = available[key]
            if previous
              replacements[rewritten.result] = previous
              record(procedure, rewritten, previous)
              next
            end

            available[key] = rewritten.result
            kept << rewritten
          end

          return procedure if replacements.empty?

          Procedure.new(
            name: procedure.name,
            parameters: procedure.parameters,
            return_type: procedure.return_type,
            instructions: kept,
            terminator: rewrite_terminator(procedure.terminator, replacements),
            metadata: procedure.metadata.merge(optimized: true)
          )
        end

        def candidate?(instruction)
          !instruction.result.nil? && instruction.pure? && instruction.effects.empty?
        end

        def signature(instruction)
          [
            instruction.opcode,
            ValueReferences.canonical(instruction.arguments),
            ValueReferences.type_key(instruction.type)
          ].join("|")
        end

        def rewrite_instruction(instruction, replacements)
          return instruction if replacements.empty?

          arguments = ValueReferences.rewrite(instruction.arguments, replacements)
          type = rewrite_type(instruction.type, replacements)
          return instruction if arguments == instruction.arguments && type == instruction.type

          Instruction.new(
            result: instruction.result,
            opcode: instruction.opcode,
            arguments: arguments,
            type: type,
            effects: instruction.effects,
            provenance: instruction.provenance
          )
        end

        def rewrite_terminator(terminator, replacements)
          arguments = ValueReferences.rewrite(terminator.arguments, replacements)
          return terminator if arguments == terminator.arguments

          Terminator.new(
            opcode: terminator.opcode,
            arguments: arguments,
            targets: terminator.targets,
            provenance: terminator.provenance
          )
        end

        # An object type carries the field map that produced it, and that map
        # quotes value names. Rewriting it keeps the type from describing a
        # value that no longer exists.
        def rewrite_type(type, replacements)
          return type unless type.is_a?(Domain::Types::Object)

          fields = ValueReferences.rewrite(type.fields, replacements)
          return type if fields == type.fields

          Domain::Types::Object.new(name: type.name, fields: fields)
        end

        def record(procedure, instruction, survivor)
          @removals << PassManager::Removal.new(
            pass: name,
            procedure: procedure.name,
            result: instruction.result,
            opcode: instruction.opcode,
            reason: "#{instruction.opcode} recomputes #{survivor}; uses rewritten to #{survivor}"
          )
        end
      end
    end
  end
end
