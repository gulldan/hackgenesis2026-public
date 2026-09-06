# frozen_string_literal: true

require_relative "../media_types"
require_relative "../domain/immutable"

module PayCompiler
  # Payment Safety Pass.
  #
  # The compiler front end answers "did this specification lower cleanly?".
  # This pass answers the question a payments risk officer actually asks:
  # "if we switch this integration on tomorrow, how can it pay twice, pay the
  # wrong amount, un-finalise a settled operation, or trust a forged message?"
  #
  # Every rule reads the compiled model — HIR operations, the lowered MIR and
  # the target profile — never the raw specification text. A finding is
  # therefore a statement about what the generated integration will do, and
  # each piece of evidence carries the JSON Pointer or MIR procedure it came
  # from so a human can re-check it in seconds.
  module Safety
    # Data.define evaluates its block in the enclosing lexical scope, so a
    # constant written inside it belongs to this module rather than to the
    # value class. They are declared here instead, where they actually live.
    FINDING_STATUSES = %i[pass warn fail not_applicable].freeze
    FINDING_ORDER = { fail: 0, warn: 1, pass: 2, not_applicable: 3 }.freeze
    FINDING_LABELS = { not_applicable: "N/A" }.freeze

    # One machine-checkable fact behind a finding. `pointer` is a JSON Pointer
    # into the provider specification, or a `mir:<procedure>` reference into a
    # lowered procedure.
    Evidence = Data.define(:fact, :pointer) do
      def initialize(fact:, pointer: nil)
        text = pointer.to_s
        super(
          fact: fact.to_s.dup.freeze,
          pointer: text.empty? ? nil : text.dup.freeze
        )
      end

      def to_s
        pointer ? "#{fact}  @ #{pointer}" : fact.to_s
      end

      def to_h
        { fact: fact, pointer: pointer }.compact
      end
    end

    # The verdict of exactly one rule.
    #
    #   pass           - the risk is structurally impossible in the compiled
    #                    integration
    #   warn           - the risk is contained but a human must accept the
    #                    residual
    #   fail           - the risk is live; do not route real money through
    #                    this build
    #   not_applicable - the construct the rule audits does not exist in this
    #                    build, so the rule was never reached. It is rendered
    #                    N/A and never counted as a pass: an integration that
    #                    cannot receive a callback has not earned anything on
    #                    the callback rules.
    Finding = Data.define(:code, :title, :status, :message, :evidence, :pointer, :remediation) do
      def initialize(code:, title:, status:, message:, evidence: [], pointer: nil, remediation: nil)
        normalized = status.to_sym
        raise ArgumentError, "unknown finding status: #{status.inspect}" unless FINDING_STATUSES.include?(normalized)

        text = pointer.to_s
        super(
          code: code.to_s.tr("_", "-").upcase.freeze,
          title: title.to_s.dup.freeze,
          status: normalized,
          message: message.to_s.dup.freeze,
          evidence: Domain::Immutable.deep_freeze(
            Array(evidence).map { |item| item.is_a?(Evidence) ? item : Evidence.new(fact: item) }
          ),
          pointer: text.empty? ? nil : text.dup.freeze,
          remediation: remediation.nil? ? nil : remediation.to_s.dup.freeze
        )
      end

      def pass?
        status == :pass
      end

      def warn?
        status == :warn
      end

      def fail?
        status == :fail
      end

      def not_applicable?
        status == :not_applicable
      end

      # Neither a live risk nor a residual a human has to accept, and so not a
      # finding the release verdict has to carry.
      def clear?
        pass? || not_applicable?
      end

      def label
        FINDING_LABELS.fetch(status) { status.to_s.upcase }
      end

      # Findings are reported worst first so the reader triages top-down; the
      # code breaks ties, which keeps the output byte-stable.
      def sort_key
        [FINDING_ORDER.fetch(status), code]
      end

      def to_h
        {
          code: code,
          title: title,
          status: status,
          message: message,
          pointer: pointer,
          remediation: remediation,
          evidence: evidence.map(&:to_h)
        }.compact
      end

      def to_s
        "#{label.ljust(4)} #{code} #{message}"
      end
    end

    # Base contract for every audit rule.
    #
    # A rule is stateless, deterministic and total: it must return a Finding
    # for any Compilation, including one whose provider has no webhook, no
    # status endpoint or no resolved money unit. "Not applicable" is a verdict,
    # not an exception.
    class Rule
      MONEY_CONVERSION_OPCODES = %i[
        scale scale_currency round_integer format_decimal preserve_decimal money_object
      ].freeze

      def code
        raise NotImplementedError, "#{self.class}#code"
      end

      def title
        raise NotImplementedError, "#{self.class}#title"
      end

      def call(_compilation)
        raise NotImplementedError, "#{self.class}#call"
      end

      private

      def verdict(status, message, evidence: [], pointer: nil, remediation: nil)
        Finding.new(
          code: code,
          title: title,
          status: status,
          message: message,
          evidence: evidence,
          pointer: pointer,
          remediation: remediation
        )
      end

      def fact(text, pointer = nil)
        Evidence.new(fact: text, pointer: pointer)
      end

      # --- compiled model access ------------------------------------------

      def operations(compilation)
        Array(compilation&.operations)
      end

      def operation_with_role(compilation, role)
        operations(compilation).find { |operation| operation.role.to_sym == role }
      end

      def create_operation(compilation)
        operation_with_role(compilation, :create)
      end

      def callback_operation(compilation)
        operations(compilation).find do |operation|
          operation.direction.to_sym == :inbound && operation.role.to_sym == :callback
        end
      end

      def mappings(compilation)
        compilation&.mappings || {}
      end

      def money(compilation)
        mappings(compilation)[:money] || {}
      end

      def webhook(compilation)
        mappings(compilation)[:webhook] || {}
      end

      def status_map(compilation)
        mappings(compilation)[:statuses] || {}
      end

      def error_map(compilation)
        mappings(compilation)[:errors] || {}
      end

      def profile_statuses(compilation)
        compilation&.profile.respond_to?(:statuses) ? (compilation.profile.statuses || {}) : {}
      end

      def final_platform_statuses(compilation)
        profile_statuses(compilation).select { |_name, kind| kind.to_s.start_with?("final") }.keys.sort
      end

      def non_final_platform_statuses(compilation)
        profile_statuses(compilation).reject { |_name, kind| kind.to_s.start_with?("final") }.keys.sort
      end

      # --- MIR access ------------------------------------------------------

      def procedure(compilation, name)
        compilation&.mir.respond_to?(:procedure) ? compilation.mir.procedure(name) : nil
      end

      def procedure_instructions(compilation, name)
        Array(procedure(compilation, name)&.instructions)
      end

      def procedure_terminator(compilation, name)
        procedure(compilation, name)&.terminator
      end

      def find_instruction(compilation, name, *opcodes)
        procedure_instructions(compilation, name).find { |item| opcodes.include?(item.opcode) }
      end

      def instruction_index(compilation, name, *opcodes)
        procedure_instructions(compilation, name).index { |item| opcodes.include?(item.opcode) }
      end

      # A procedure the lowerer could not build at all — the provider simply
      # does not offer that surface.
      def unsupported_procedure?(compilation, name)
        procedure_instructions(compilation, name).any? { |item| item.opcode == :unsupported }
      end

      def mir_ref(name)
        "mir:#{name}"
      end

      # --- specification access --------------------------------------------

      def pointer_of(operation)
        operation.respond_to?(:source) ? operation.source&.pointer : nil
      end

      def parameter_pointer(operation, parameter)
        base = pointer_of(operation)
        index = Array(operation.parameters).index(parameter)
        return base if base.nil? || index.nil?

        "#{base}/parameters/#{index}"
      end

      def header_parameters(operation)
        Array(operation&.parameters).select { |item| item.is_a?(Hash) && item["in"].to_s == "header" }
      end

      def escape_pointer(value)
        value.to_s.gsub("~", "~0").gsub("/", "~1")
      end

      def schemas(compilation)
        compilation&.hir.respond_to?(:schemas) ? (compilation.hir.schemas || {}) : {}
      end

      def resolve_schema(compilation, node, depth = 0)
        return node unless node.is_a?(Hash) && depth < 16

        name = Source::JsonPointer.schema_name(node["$ref"])
        return node unless name

        target = schemas(compilation)[name]
        target ? resolve_schema(compilation, target, depth + 1) : node
      end

      # Depth-first walk over a schema, yielding [dotted path, resolved node]
      # for every property. Keys are visited in sorted order so callers that
      # take "the first match" are deterministic.
      # When `follow_refs` is false a `$ref` child is yielded as written and not
      # descended into, which keeps a pointer built from `path` addressable in
      # the original document instead of pointing through a resolved copy.
      def each_property(compilation, schema, path = [], seen = [], follow_refs: true, &block)
        reference = schema.is_a?(Hash) && schema.key?("$ref")
        return if reference && !follow_refs

        node = follow_refs ? resolve_schema(compilation, schema) : schema
        return unless node.is_a?(Hash)
        return if seen.include?(node.object_id)

        visited = seen + [node.object_id]
        properties = node["properties"]
        if properties.is_a?(Hash)
          properties.keys.map(&:to_s).sort.each do |name|
            raw = properties[name]
            reference = raw.is_a?(Hash) && raw.key?("$ref")
            child = follow_refs ? resolve_schema(compilation, raw) : raw
            yield(path + [name], child)
            next if reference && !follow_refs

            each_property(compilation, child, path + [name], visited, follow_refs: follow_refs, &block)
          end
        end
        %w[allOf oneOf anyOf].each do |combinator|
          Array(node[combinator]).each do |part|
            next if !follow_refs && part.is_a?(Hash) && part.key?("$ref")

            each_property(compilation, part, path, visited, follow_refs: follow_refs, &block)
          end
        end
      end

      def diagnostics_with(compilation, code)
        Array(compilation&.diagnostics).select { |item| item.code.to_s == code }
      end

      def quote_list(values)
        Array(values).map { |value| "`#{value}`" }.join(", ")
      end
    end
  end
end
