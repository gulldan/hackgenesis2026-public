# frozen_string_literal: true

require_relative "../domain/immutable"

module PayCompiler
  module IR
    Instruction = Data.define(:result, :opcode, :arguments, :type, :effects, :provenance) do
      def initialize(result: nil, opcode:, arguments: {}, type: nil, effects: [], provenance: nil)
        super(
          result: Domain::Immutable.deep_freeze(result),
          opcode: opcode.to_sym,
          arguments: Domain::Immutable.deep_freeze(arguments || {}),
          type: type,
          effects: Domain::Immutable.deep_freeze(Array(effects).map(&:to_sym)),
          provenance: provenance
        )
      end

      def references
        collect_references(arguments)
      end

      def pure?
        effects.empty? && !%i[guard return unsupported].include?(opcode)
      end

      private

      def collect_references(value)
        case value
        when String
          value.start_with?("%") ? [value] : []
        when Array
          value.flat_map { |entry| collect_references(entry) }
        when Hash
          value.values.flat_map { |entry| collect_references(entry) }
        else
          []
        end
      end
    end

    Terminator = Data.define(:opcode, :arguments, :targets, :provenance) do
      def initialize(opcode:, arguments: {}, targets: {}, provenance: nil)
        super(
          opcode: opcode.to_sym,
          arguments: Domain::Immutable.deep_freeze(arguments || {}),
          targets: Domain::Immutable.deep_freeze(targets || {}),
          provenance: provenance
        )
      end

      def references
        Array(arguments).flat_map do |key, value|
          [key, value].filter_map { |entry| entry if entry.is_a?(String) && entry.start_with?("%") }
        end
      end
    end

    Procedure = Data.define(:name, :parameters, :return_type, :instructions, :terminator, :metadata) do
      def initialize(name:, parameters:, return_type:, instructions:, terminator:, metadata: {})
        super(
          name: name.to_sym,
          parameters: Domain::Immutable.deep_freeze(parameters || {}),
          return_type:,
          instructions: Domain::Immutable.deep_freeze(Array(instructions)),
          terminator:,
          metadata: Domain::Immutable.deep_freeze(metadata || {})
        )
      end
    end

    Program = Data.define(:provider_name, :procedures, :metadata) do
      def initialize(provider_name:, procedures:, metadata: {})
        super(
          provider_name: provider_name.to_s.freeze,
          procedures: Domain::Immutable.deep_freeze(Array(procedures)),
          metadata: Domain::Immutable.deep_freeze(metadata || {})
        )
      end

      def procedure(name)
        procedures.find { |procedure| procedure.name == name.to_sym }
      end
    end
  end
end
