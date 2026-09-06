# frozen_string_literal: true

module PayCompiler
  module Emission
    module ContextParts
      class MirReader
        def initialize(mir, required: false)
          @mir = mir
          @required = required
          if required && mir.nil?
            raise InvalidCompilation, "production emission requires a verified MIR program"
          end
          freeze
        end

        def available?
          !mir.nil?
        end

        def program
          mir
        end

        def required?
          @required
        end

        def metadata
          return {} unless available?
          raise InvalidCompilation, "compilation.mir must expose metadata" unless mir.respond_to?(:metadata)

          value = mir.metadata
          raise InvalidCompilation, "compilation.mir metadata must be a mapping" unless value.is_a?(Hash)

          value
        end

        def instructions(procedure_name)
          return [] unless available?
          raise InvalidCompilation, "compilation.mir must expose procedures" unless mir.respond_to?(:procedure)

          procedure = mir.procedure(procedure_name)
          raise InvalidCompilation, "MIR is missing procedure #{procedure_name}" unless procedure

          value = Support.read(procedure, :instructions, default: nil)
          unless value.is_a?(Array)
            raise InvalidCompilation, "MIR procedure #{procedure_name} has invalid instructions"
          end

          value
        end

        def opcode(instruction)
          Support.read(instruction, :opcode, default: nil).to_s
        end

        def arguments(instruction)
          value = Support.read(instruction, :arguments, default: nil)
          raise InvalidCompilation, "MIR instruction has invalid arguments" unless value.is_a?(Hash)

          value
        end

        def money_currency(instruction)
          type = Support.read(instruction, :type, default: nil)
          currency = Support.read(type, :currency, default: nil).to_s.upcase
          return currency if currency.match?(/\A[A-Z]{3}\z/)
          return nil unless required?

          raise InvalidCompilation, "MIR money instruction has no nominal currency type"
        end

        def request_for(operation, strict: true)
          request_for_operation_id(operation&.id, strict: strict)
        end

        def request_for_operation_id(operation_id, strict: true)
          requests = %i[create_request fetch_status].flat_map do |procedure_name|
            instructions(procedure_name).select do |instruction|
              opcode(instruction) == "http_request" &&
                Support.read(arguments(instruction), :operation_id).to_s == operation_id.to_s
            end
          end
          return requests.first if requests.one?
          return nil unless strict

          raise InvalidCompilation,
            "MIR must contain exactly one HTTP request for operation #{operation_id.inspect}; found #{requests.length}"
        end

        def first_request(procedure_name)
          instructions(procedure_name).find { |instruction| opcode(instruction) == "http_request" }
        end

        def procedure_for_role(role)
          { "create" => :create_request, "status" => :fetch_status }.fetch(role.to_s, role.to_sym)
        end

        def result_instruction(procedure_name, result, opcode: nil)
          instructions(procedure_name).find do |instruction|
            Support.read(instruction, :result, default: nil).to_s == result.to_s &&
              (opcode.nil? || self.opcode(instruction) == opcode.to_s)
          end
        end

        def status_map
          return {} unless available?

          tables = %i[create_request process_callback fetch_status].filter_map do |procedure_name|
            instruction = instructions(procedure_name).find { |item| opcode(item) == "map_status" }
            next unless instruction

            table = Support.read(arguments(instruction), :table, default: nil)
            unless table.is_a?(Hash)
              raise InvalidCompilation, "MIR #{procedure_name} status mapping must be a mapping"
            end

            table.to_h { |source, target| [source.to_s, target.to_s] }
          end
          distinct = tables.uniq
          if distinct.length > 1
            raise InvalidCompilation, "MIR procedures disagree on the provider status mapping"
          end

          distinct.first || {}
        end

        private

        attr_reader :mir
      end
    end
  end
end
