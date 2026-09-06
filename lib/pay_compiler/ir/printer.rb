# frozen_string_literal: true

module PayCompiler
  module IR
    class Printer
      def print(program)
        lines = ["; PayCompiler MIR v1", "; provider: #{program.provider_name}"]
        program.procedures.each do |procedure|
          lines << ""
          lines.concat(print_procedure(procedure))
        end
        lines.join("\n") + "\n"
      end

      private

      def print_procedure(procedure)
        parameters = procedure.parameters.map { |name, type| "#{name}: #{type}" }.join(", ")
        lines = ["proc #{procedure.name}(#{parameters}) -> #{procedure.return_type} {", "entry:"]
        procedure.instructions.each { |instruction| lines << "  #{print_instruction(instruction)}" }
        lines << "  #{print_terminator(procedure.terminator)}"
        lines << "}"
        lines
      end

      def print_instruction(instruction)
        assignment = instruction.result ? "#{instruction.result} = " : ""
        arguments = instruction.arguments.map { |name, value| "#{name}: #{format_value(value)}" }.join(", ")
        type = instruction.type ? " : #{instruction.type}" : ""
        effects = instruction.effects.empty? ? "" : " !#{instruction.effects.join(' !')}"
        provenance = instruction.provenance ? " ; #{instruction.provenance.rule}" : ""
        "#{assignment}#{instruction.opcode} #{arguments}#{type}#{effects}#{provenance}".rstrip
      end

      def print_terminator(terminator)
        arguments = terminator.arguments.map { |name, value| "#{name}: #{format_value(value)}" }.join(", ")
        targets = if terminator.targets.empty?
                    ""
                  else
                    " [#{terminator.targets.map { |condition, target| "#{condition} -> #{target}" }.join(', ')}]"
                  end
        "#{terminator.opcode} #{arguments}#{targets}".rstrip
      end

      def format_value(value)
        case value
        when Hash
          "{ #{value.map { |key, item| "#{key}: #{format_value(item)}" }.join(', ')} }"
        when Array
          "[#{value.map { |item| format_value(item) }.join(', ')}]"
        when Symbol
          value.to_s
        when String
          value.start_with?("%", "$", "operation.", "payload", "raw_body", "success", "unsupported") ? value : value.inspect
        else
          value.inspect
        end
      end
    end
  end
end
