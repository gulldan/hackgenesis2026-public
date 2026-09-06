# frozen_string_literal: true

module PayCompiler
  module Emission
    class RSpecProvenanceResolver
      def initialize(context)
        @context = context
      end

      def origin_lines(procedure, node, code, pointer)
        lines = ["MIR #{procedure}: #{node}"]
        trace = [code, pointer && "at #{pointer}"].compact.join(" ")
        lines << trace unless trace.empty?
        lines
      end

      def money_origin
        record = context.money["provenance"]
        code = Support.read(record, :rule) || diagnostic_code_for("MONEY-UNIT-001") || "MONEY-UNIT-001"
        pointer = pointer_of(record) ||
                  Support.read(context.money, :source_pointer) ||
                  diagnostic_pointer_for("MONEY-UNIT-001") ||
                  pointer_of(context.provenance_for(:money))
        [code.to_s, pointer]
      end

      # A diagnostic pinned to the exact response pointer is the sharpest trace;
      # the default target has no response of its own, so it falls back to the
      # rule that classified the operation.
      def response_origin(operation, status)
        base = operation_pointer(operation)
        return [rule_by_pointer[base] || direction_code(operation), base] if status == "_" || base.nil?

        pointer = "#{base}/responses/#{status}"
        [diagnostic_by_pointer[pointer] || rule_by_pointer[base] || direction_code(operation), pointer]
      end

      def callback_origin
        operation = context.callback_operation
        pointer = operation_pointer(operation)
        [rule_by_pointer[pointer] || diagnostic_by_pointer[pointer] || direction_code(operation), pointer]
      end

      def signature_origin
        pointer = callback_pointer
        [diagnostic_code_for("SEC-WEBHOOK-001") || rule_by_pointer[pointer] || "SEC-WEBHOOK-001", pointer]
      end

      def callback_pointer
        operation_pointer(context.callback_operation)
      end

      def status_pointer(code)
        diagnostic_pointer_for(code) ||
          pointer_of(context.provenance_for(:statuses)) ||
          response_status_pointer
      end

      def response_status_pointer
        operation = context.create_operation || context.status_operation
        base = operation_pointer(operation)
        return nil unless base

        code = context.success_codes(operation).first
        path = context.response_status_path(operation).to_s.split(".").map { |segment| "properties/#{segment}" }.join("/")
        path.empty? ? "#{base}/responses/#{code}" : "#{base}/responses/#{code}/#{path}"
      end

      def request_property_pointer(segments)
        base = operation_pointer(context.create_operation)
        return nil unless base

        "#{base}/requestBody/#{segments.map { |segment| "properties/#{segment}" }.join('/')}"
      end

      def operation_pointer(operation)
        pointer = pointer_of(operation&.source)
        pointer && !pointer.empty? ? pointer : nil
      end

      def direction_code(operation)
        operation&.direction == "inbound" ? "DIR-INBOUND-001" : "DIR-OUTBOUND-001"
      end

      def pointer_of(record)
        return nil unless record.is_a?(Hash)

        direct = Support.read(record, :pointer)
        return direct.to_s unless direct.to_s.empty?

        nested = Support.read(record, :source)
        nested.is_a?(Hash) ? Support.read(nested, :pointer)&.to_s : nil
      end

      def provenance_records
        @provenance_records ||= collect_records(context.provenance)
      end

      def collect_records(value, accumulator = [])
        case value
        when Array then value.each { |item| collect_records(item, accumulator) }
        when Hash
          rule = Support.read(value, :rule)
          pointer = pointer_of(value)
          accumulator << [rule.to_s, pointer] if !rule.to_s.empty? && pointer
          value.each_value { |item| collect_records(item, accumulator) if item.is_a?(Hash) || item.is_a?(Array) }
        end
        accumulator
      end

      def rule_by_pointer
        @rule_by_pointer ||= provenance_records.reverse.to_h { |rule, pointer| [pointer, rule] }
      end

      def diagnostic_by_pointer
        @diagnostic_by_pointer ||= context.diagnostics.reverse.each_with_object({}) do |diagnostic, output|
          pointer = pointer_of(diagnostic["source"])
          output[pointer] = diagnostic["code"] if pointer
        end
      end

      def diagnostic_code_for(code)
        context.diagnostics.find { |diagnostic| diagnostic["code"] == code } && code
      end

      def diagnostic_pointer_for(code)
        diagnostic = context.diagnostics.find { |item| item["code"] == code }
        diagnostic && pointer_of(diagnostic["source"])
      end

      # ------------------------------------------------------------- primitives


      private

      attr_reader :context
    end
  end
end
