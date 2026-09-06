# frozen_string_literal: true

require_relative "model"
require_relative "verifier"

module PayCompiler
  module IR
    # Deterministic helpers shared by the MIR passes.
    #
    # Every function here is order preserving: hashes are walked in insertion
    # order, derived keys are sorted with String#<=>, and no result ever depends
    # on object identity or on the process hash seed. That is what makes a pass
    # pipeline byte-for-byte reproducible for a given input program.
    module ValueReferences
      PREFIX = "%"

      module_function

      def reference?(value)
        value.is_a?(String) && value.start_with?(PREFIX)
      end

      # "%response.status" -> "%response"
      def base(reference)
        reference.split(".", 2).first
      end

      # "%response.status" -> ".status"
      def suffix(reference)
        _head, tail = reference.split(".", 2)
        tail.nil? ? "" : ".#{tail}"
      end

      def rewrite(value, mapping)
        return value if mapping.empty?

        case value
        when String
          return value unless reference?(value)

          replacement = mapping[base(value)]
          replacement ? "#{replacement}#{suffix(value)}" : value
        when Array
          value.map { |entry| rewrite(entry, mapping) }
        when Hash
          value.each_with_object({}) { |(key, entry), result| result[key] = rewrite(entry, mapping) }
        else
          value
        end
      end

      # Types are nominal in this compiler, so the printed form is not precise
      # enough as an equality key (Scalar#to_s drops the representation).
      # Data#inspect prints every member and is stable across processes.
      def type_key(type)
        type.nil? ? "nil" : type.inspect
      end

      def canonical(value)
        case value
        when Hash then "{#{value.map { |key, entry| "#{key}=#{canonical(entry)}" }.sort.join(',')}}"
        when Array then "[#{value.map { |entry| canonical(entry) }.join(',')}]"
        when Symbol then ":#{value}"
        when String then value.inspect
        when NilClass then "nil"
        else "#{value.class}(#{value})"
        end
      end
    end

    # Ordered MIR optimization pipeline.
    #
    #   PassManager.new(level: :O1).call(program)
    #     #=> Result(program:, diagnostics:, statistics:)
    #
    # A pass is any object answering `#name` (Symbol) and `#call(program)`
    # returning a Program. A pass may additionally answer `#removals` with the
    # list of PassManager::Removal records it produced during the last call;
    # that is what turns the statistics into an explanation rather than a
    # number.
    #
    # The verifier runs before AND after the pipeline. A pipeline that breaks
    # verification is a compiler bug, never an accepted result: the manager
    # reports MIR-PASS-001 as fatal and hands back the *unoptimized* program.
    class PassManager
      Removal = Data.define(:pass, :procedure, :result, :opcode, :reason) do
        def initialize(pass:, procedure:, opcode:, reason:, result: nil)
          super(
            pass: pass.to_sym,
            procedure: procedure.to_sym,
            result: result&.to_s,
            opcode: opcode.to_sym,
            reason: reason.to_s
          )
        end

        def to_h
          { pass: pass, procedure: procedure, result: result, opcode: opcode, reason: reason }.compact
        end
      end

      PassStatistic = Data.define(:pass, :instructions_before, :instructions_after, :removals) do
        def initialize(pass:, instructions_before:, instructions_after:, removals: [])
          super(
            pass: pass.to_sym,
            instructions_before: Integer(instructions_before),
            instructions_after: Integer(instructions_after),
            removals: Array(removals).freeze
          )
        end

        def removed
          instructions_before - instructions_after
        end

        def to_h
          {
            pass: pass,
            instructions_before: instructions_before,
            instructions_after: instructions_after,
            removed: removed,
            removals: removals.map(&:to_h)
          }
        end
      end

      Statistics = Data.define(:entries, :instructions_before, :instructions_after) do
        def initialize(instructions_before:, instructions_after:, entries: [])
          super(
            entries: Array(entries).freeze,
            instructions_before: Integer(instructions_before),
            instructions_after: Integer(instructions_after)
          )
        end

        def removed_total
          instructions_before - instructions_after
        end

        def entry(pass)
          entries.find { |candidate| candidate.pass == pass.to_sym }
        end

        def removed_by(pass)
          entry(pass)&.removed || 0
        end

        def removals
          entries.flat_map(&:removals)
        end

        # True when the per-pass counters add up to the pipeline delta, i.e. the
        # statistics fully explain why O1 is smaller than O0.
        def explained?
          entries.sum(&:removed) == removed_total
        end

        def to_h
          {
            instructions_before: instructions_before,
            instructions_after: instructions_after,
            removed: removed_total,
            passes: entries.map(&:to_h)
          }
        end
      end

      Result = Data.define(:program, :diagnostics, :statistics, :level) do
        def initialize(program:, statistics:, diagnostics: [], level: :O1)
          super(program: program, diagnostics: Array(diagnostics).freeze, statistics: statistics, level: level.to_sym)
        end

        def success?
          diagnostics.none?(&:fatal?)
        end
      end

      LEVELS = {
        O0: [].freeze,
        O1: %i[
          constant_fold
          common_subexpression_elimination
          redundant_check_elimination
          dead_code_elimination
        ].freeze
      }.freeze

      PASS_CLASSES = {
        constant_fold: :ConstantFold,
        common_subexpression_elimination: :CommonSubexpressionElimination,
        redundant_check_elimination: :RedundantCheckElimination,
        dead_code_elimination: :DeadCodeElimination
      }.freeze

      attr_reader :level

      def initialize(level: :O1, verifier: Verifier.new, profile: nil, passes: nil)
        normalized = level.to_s.upcase.to_sym
        raise ArgumentError, "unknown optimization level: #{level.inspect}; expected one of #{LEVELS.keys.join(', ')}" unless LEVELS.key?(normalized)

        @level = normalized
        @verifier = verifier
        @profile = profile
        @requested = passes.nil? ? LEVELS.fetch(normalized) : Array(passes)
      end

      def pass_names
        build_passes.map(&:name)
      end

      def call(program)
        bag = Diagnostics::Bag.new
        entry_verification = verifier.call(program)
        bag.concat(entry_verification.diagnostics)
        unless entry_verification.success?
          return Result.new(program: program, diagnostics: bag.to_a, statistics: statistics_for([], program, program), level: level)
        end

        entries = []
        current = program
        build_passes.each do |pass|
          instructions_before = instruction_count(current)
          produced = pass.call(current)
          raise TypeError, "pass #{pass.name} did not return an IR::Program" unless produced.is_a?(Program)

          entries << PassStatistic.new(
            pass: pass.name,
            instructions_before: instructions_before,
            instructions_after: instruction_count(produced),
            removals: pass.respond_to?(:removals) ? Array(pass.removals) : []
          )
          current = produced
        end

        statistics = statistics_for(entries, program, current)
        return Result.new(program: current, diagnostics: bag.to_a, statistics: statistics, level: level) if entries.empty?

        exit_verification = verifier.call(current)
        if exit_verification.diagnostics.any?(&:fatal?)
          return rejected(program, bag, statistics, exit_verification)
        end

        added_diagnostics(entry_verification.diagnostics, exit_verification.diagnostics).each { |diagnostic| bag << diagnostic }
        audit_trail(statistics).each { |diagnostic| bag << diagnostic }
        Result.new(program: current, diagnostics: bag.to_a, statistics: statistics, level: level)
      end

      private

      attr_reader :verifier, :profile

      def build_passes
        @requested.map do |entry|
          next entry if entry.respond_to?(:call) && entry.respond_to?(:name)

          build_pass(entry.to_sym)
        end
      end

      def build_pass(key)
        constant = PASS_CLASSES.fetch(key) { raise ArgumentError, "unknown MIR pass: #{key.inspect}" }
        klass = Passes.const_get(constant)
        return klass.for_profile(profile) if profile && klass.respond_to?(:for_profile)

        klass.new
      end

      def rejected(program, bag, statistics, exit_verification)
        failures = exit_verification.diagnostics.select(&:fatal?)
        bag.add(
          "MIR-PASS-001", :fatal,
          "Optimization level #{level} produced MIR that fails verification; the unoptimized program was kept",
          details: {
            level: level.to_s,
            passes: statistics.entries.map { |item| item.pass.to_s },
            failures: failures.map(&:message)
          }
        )
        failures.each { |diagnostic| bag << diagnostic }
        Result.new(program: program, diagnostics: bag.to_a, statistics: statistics, level: level)
      end

      # Verification runs twice on programs that passes may not have changed, so
      # identical diagnostics must not be reported twice.
      def added_diagnostics(before, after)
        known = before.map { |diagnostic| diagnostic_key(diagnostic) }
        after.reject { |diagnostic| known.include?(diagnostic_key(diagnostic)) }
      end

      def diagnostic_key(diagnostic)
        [diagnostic.code, diagnostic.severity, diagnostic.message, diagnostic.pointer]
      end

      # Removing a proven-redundant runtime check is the one optimization that
      # deletes an instruction carrying an effect, so each one is written into
      # the diagnostics stream and stays auditable after the fact.
      def audit_trail(statistics)
        statistics.removals.select { |removal| removal.pass == :redundant_check_elimination }.map do |removal|
          Diagnostics::Diagnostic.new(
            code: "MIR-OPT-001",
            severity: :info,
            message: "Removed redundant #{removal.opcode} in #{removal.procedure}: #{removal.reason}",
            pointer: nil,
            details: removal.to_h
          )
        end
      end

      def statistics_for(entries, before_program, after_program)
        Statistics.new(
          entries: entries,
          instructions_before: instruction_count(before_program),
          instructions_after: instruction_count(after_program)
        )
      end

      def instruction_count(program)
        program.procedures.sum { |procedure| procedure.instructions.length }
      end
    end
  end
end
