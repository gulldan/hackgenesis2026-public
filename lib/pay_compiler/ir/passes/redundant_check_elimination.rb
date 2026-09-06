# frozen_string_literal: true

require_relative "../pass_manager"

module PayCompiler
  module IR
    module Passes
      # Forward must-analysis over proven constraints.
      #
      # A *fact* is the symbolic form of a predicate that has been proven on
      # every path reaching a program point. Symbolic means the predicate is
      # rewritten from SSA value names, which are local to a procedure, down to
      # the contract paths they load from:
      #
      #   %a = load path: operation.amount : Money<RUB,major,decimal>
      #   %m = const value: "1000"         : Money<RUB,major,decimal>
      #   %ok = compare_gte left: %a, right: %m : Boolean
      #   guard predicate: %ok, failure: "amount_too_low"
      #
      # proves the fact
      #
      #   compare_gte({left=load({path="operation.amount"}):Money<...>,
      #                right=const({value="1000"}):Money<...>}):Boolean
      #
      # which is comparable across procedures. A later check proving a fact that
      # is already in the available set is redundant and is deleted.
      #
      # Transfer function (per procedure, straight-line body plus a terminator):
      #   * a check adds its predicate fact to the available set, because a
      #     `guard` either passes or aborts, so on every continuing path the
      #     predicate holds;
      #   * an opcode that could write through a path kills every fact (the MIR
      #     has none today - the list is here so that adding one cannot silently
      #     make this pass unsound);
      #   * everything else is transparent.
      #
      # Meet operator (interprocedural): entry facts of a procedure are the
      # INTERSECTION of the exit facts of every procedure guaranteed to run
      # before it. No guaranteed predecessor means no entry facts. This is why
      # the pass never removes a check "just in case": with an empty guarantee
      # set it degenerates to intraprocedural redundancy only.
      #
      # The guarantee edges come from the target profile contract. Only
      # check_conditions -> create_request is a real single-flow sequence:
      # process_callback is entered by the provider's webhook and fetch_status
      # by reconciliation, so nothing may be assumed at their entry.
      #
      # Soundness condition on transfer: a fact may cross a procedure boundary
      # only when every contract root it depends on (`operation`, `payload`, ...)
      # is bound to the same declared parameter type in both procedures.
      class RedundantCheckElimination
        Expression = Data.define(:key, :roots) do
          def initialize(key:, roots: [])
            super(key: key.to_s, roots: Array(roots).uniq.sort.freeze)
          end
        end

        Fact = Data.define(:key, :roots, :origin) do
          def initialize(key:, origin:, roots: [])
            super(key: key.to_s, roots: Array(roots).uniq.sort.freeze, origin: origin.to_s)
          end
        end

        # Opcodes whose whole purpose is to reject a state at runtime.
        CHECK_OPCODES = %i[guard constrain assert require_match].freeze
        PREDICATE_KEYS = %i[predicate condition].freeze
        # Opcodes that would invalidate every fact. None exist yet; if a
        # mutating opcode is ever lowered it must be listed here.
        KILLING_OPCODES = %i[store assign write set_field].freeze
        # Contract methods the platform runs, in order, inside one outbound flow.
        FLOW_PROCEDURES = %i[check_conditions create_request].freeze
        IDENTIFIER = /\A[a-z_][a-z0-9_]*\z/

        class << self
          def guarantees_for(chain)
            chain.each_with_index.each_with_object({}) do |(name, index), result|
              predecessors = chain[0...index]
              result[name] = predecessors.freeze unless predecessors.empty?
            end.freeze
          end
        end

        DEFAULT_GUARANTEES = guarantees_for(FLOW_PROCEDURES)

        # Derives the guarantee edges from profiles/<target>.yml `contract.procedures`.
        # The profile lists the contract methods in call order; only the prefix
        # that belongs to a single outbound flow may become a domination edge.
        class << self
          def for_profile(profile)
            contract = profile.respond_to?(:contract) ? profile.contract : nil
            declared = contract.is_a?(Hash) ? contract["procedures"] : nil
            names = declared.respond_to?(:keys) ? declared.keys : Array(declared)
            ordered = names.map { |name| name.to_s.to_sym }
            flow = ordered.select { |name| FLOW_PROCEDURES.include?(name) }
            return new(guarantees: {}) unless flow == FLOW_PROCEDURES

            new(guarantees: guarantees_for(flow))
          end
        end

        attr_reader :removals, :guarantees

        def initialize(guarantees: DEFAULT_GUARANTEES)
          @guarantees = guarantees.each_with_object({}) do |(name, predecessors), result|
            result[name.to_sym] = Array(predecessors).map(&:to_sym).freeze
          end.freeze
          @removals = []
        end

        def name
          :redundant_check_elimination
        end

        def call(program)
          @removals = []
          procedures = program.procedures.to_h { |procedure| [procedure.name, procedure] }
          exits = {}
          optimized = {}

          analysis_order(program).each do |procedure_name|
            procedure = procedures.fetch(procedure_name)
            entry = entry_facts(procedure, procedures, exits)
            rewritten, exit_state = analyze(procedure, entry)
            optimized[procedure_name] = rewritten
            exits[procedure_name] = exit_state
          end

          Program.new(
            provider_name: program.provider_name,
            procedures: program.procedures.map { |procedure| optimized.fetch(procedure.name, procedure) },
            metadata: program.metadata.merge(
              optimized: true,
              passes: Array(program.metadata[:passes]) + ["redundant-check-elim"]
            )
          )
        end

        private

        # Guaranteed predecessors first. A cycle (which would mean the contract
        # claims two procedures each run before the other) falls back to program
        # order, and the unresolved predecessor then contributes no facts.
        def analysis_order(program)
          names = program.procedures.map(&:name)
          remaining = names.dup
          ordered = []
          until remaining.empty?
            index = remaining.index do |candidate|
              Array(guarantees[candidate]).all? { |dependency| !names.include?(dependency) || ordered.include?(dependency) }
            end
            ordered << remaining.delete_at(index || 0)
          end
          ordered
        end

        def entry_facts(procedure, procedures, exits)
          predecessors = Array(guarantees[procedure.name]).select { |name| procedures.key?(name) }
          return {} if predecessors.empty?

          states = predecessors.map { |name| exits[name] }
          return {} if states.any?(&:nil?)

          first, *rest = states
          first.each_with_object({}) do |(key, fact), result|
            next unless rest.all? { |other| other.key?(key) }
            next unless predecessors.all? { |name| transferable?(fact, procedures.fetch(name), procedure) }

            result[key] = fact
          end
        end

        # A fact proven about `operation.amount` in check_conditions only
        # transfers into create_request because both procedures bind the same
        # `operation` parameter type. Roots that are not parameters of the
        # predecessor are literals and cannot be re-bound.
        def transferable?(fact, predecessor, successor)
          fact.roots.all? do |root|
            key = root.to_sym
            next true unless predecessor.parameters.key?(key)

            successor.parameters[key] == predecessor.parameters[key]
          end
        end

        def analyze(procedure, entry_state)
          expressions = {}
          available = entry_state.dup
          kept = []
          uses = use_counts(procedure)
          removed = false

          procedure.instructions.each do |instruction|
            available = {} if KILLING_OPCODES.include?(instruction.opcode)

            if CHECK_OPCODES.include?(instruction.opcode)
              fact = predicate_expression(instruction, expressions)
              if fact && available.key?(fact.key) && removable_check?(instruction, uses)
                record(procedure, instruction, available.fetch(fact.key))
                removed = true
                next
              end

              available[fact.key] ||= Fact.new(key: fact.key, roots: fact.roots, origin: origin(procedure, instruction)) if fact
            elsif instruction.result
              expression = expression_for(instruction, expressions)
              expressions[instruction.result] = expression if expression
            end

            kept << instruction
          end

          rewritten = if removed
                        Procedure.new(
                          name: procedure.name,
                          parameters: procedure.parameters,
                          return_type: procedure.return_type,
                          instructions: kept,
                          terminator: procedure.terminator,
                          metadata: procedure.metadata.merge(optimized: true)
                        )
                      else
                        procedure
                      end
          [rewritten, available]
        end

        # A check that also defines a value can only be deleted when nothing
        # reads that value; otherwise the deletion would dangle a reference.
        def removable_check?(instruction, uses)
          instruction.result.nil? || uses.fetch(instruction.result, 0).zero?
        end

        def use_counts(procedure)
          counts = Hash.new(0)
          procedure.instructions.each do |instruction|
            instruction.references.each { |reference| counts[ValueReferences.base(reference)] += 1 }
          end
          procedure.terminator.references.each { |reference| counts[ValueReferences.base(reference)] += 1 }
          counts
        end

        def expression_for(instruction, expressions)
          return nil unless instruction.pure?

          rendered = render(instruction.arguments, expressions)
          return nil if rendered.nil?

          Expression.new(
            key: "#{instruction.opcode}(#{rendered.key}):#{ValueReferences.type_key(instruction.type)}",
            roots: rendered.roots
          )
        end

        def predicate_expression(instruction, expressions)
          key = PREDICATE_KEYS.find { |candidate| instruction.arguments.key?(candidate) }
          return nil unless key

          reference = instruction.arguments[key]
          return nil unless ValueReferences.reference?(reference)

          inner = expressions[ValueReferences.base(reference)]
          return nil if inner.nil?

          Expression.new(key: "#{inner.key}#{ValueReferences.suffix(reference)}", roots: inner.roots)
        end

        # Returns nil as soon as any operand is opaque (defined by an impure
        # instruction, or not defined at all), which keeps unprovable predicates
        # out of the fact set entirely.
        def render(value, expressions)
          case value
          when String then render_string(value, expressions)
          when Hash then render_hash(value, expressions)
          when Array then render_array(value, expressions)
          when Symbol then Expression.new(key: ":#{value}")
          when NilClass then Expression.new(key: "nil")
          else Expression.new(key: "#{value.class}(#{value})")
          end
        end

        def render_string(value, expressions)
          unless ValueReferences.reference?(value)
            return Expression.new(key: value.inspect, roots: path_roots(value))
          end

          inner = expressions[ValueReferences.base(value)]
          return nil if inner.nil?

          Expression.new(key: "#{inner.key}#{ValueReferences.suffix(value)}", roots: inner.roots)
        end

        def render_hash(value, expressions)
          parts = []
          roots = []
          value.each do |key, entry|
            rendered = render(entry, expressions)
            return nil if rendered.nil?

            parts << "#{key}=#{rendered.key}"
            roots.concat(rendered.roots)
          end
          Expression.new(key: "{#{parts.sort.join(',')}}", roots: roots)
        end

        def render_array(value, expressions)
          parts = []
          roots = []
          value.each do |entry|
            rendered = render(entry, expressions)
            return nil if rendered.nil?

            parts << rendered.key
            roots.concat(rendered.roots)
          end
          Expression.new(key: "[#{parts.join(',')}]", roots: roots)
        end

        def path_roots(value)
          head = value.split(".", 2).first.to_s
          head.match?(IDENTIFIER) ? [head] : []
        end

        def origin(procedure, instruction)
          detail = instruction.arguments[:failure] || instruction.arguments[:reason]
          suffix = detail ? "(#{detail})" : ""
          "#{procedure.name}:#{instruction.opcode}#{suffix}"
        end

        def record(procedure, instruction, fact)
          @removals << PassManager::Removal.new(
            pass: name,
            procedure: procedure.name,
            result: instruction.result,
            opcode: instruction.opcode,
            reason: "predicate already proven on every path by #{fact.origin}"
          )
        end
      end
    end
  end
end
