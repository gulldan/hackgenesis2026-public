# frozen_string_literal: true

module PayCompiler
  module Application
    class ApplyDecisionLock
      Result = Data.define(:hir, :diagnostics, :lockfile, :resolution)
      RESOLVABLE_SUBJECT = /\A(?:status\.|money\.unit\.|money\.exponent\.|role\.|field\.required_if\.|field\.source\.|webhook\.(?:signature_(?:algorithm|encoding|material)|unverified_callback)\.|direction\.)/

      def call(hir:, source_path:, spec_digest:, provider_name:, diagnostics:, lock_path: nil, profile: nil)
        lockfile = lock_path ? Decisions::Lockfile.load(lock_path, required: true) : Decisions::Lockfile.empty
        lock_valid = validate_lockfile(lockfile, provider_name:, spec_digest:, diagnostics:)
        resolver = Decisions::Resolver.new(
          resolver_input(hir, source_path:, spec_digest:, provider_name:, diagnostics:, profile:)
        )
        resolution = resolver.apply(lock_valid ? lockfile : Decisions::Lockfile.empty)
        resolved_diagnostics = apply_diagnostics(
          diagnostics,
          resolution,
          enforce_lock: !lockfile.source_digest.nil?
        )

        Result.new(
          hir: apply_to_hir(hir, resolution, diagnostics: resolved_diagnostics.to_a),
          diagnostics: resolved_diagnostics,
          lockfile: lockfile,
          resolution: resolution
        )
      end

      private

      # The profile travels with the input: a question's default may be a
      # platform fact (what process_callback is handed), not a guess.
      def resolver_input(hir, source_path:, spec_digest:, provider_name:, diagnostics:, profile:)
        {
          provider_name: provider_name,
          source_path: source_path,
          spec_digest: spec_digest,
          profile: profile,
          hir: hir,
          operations: hir.operations,
          mappings: hir.mappings,
          diagnostics: diagnostics.to_a
        }
      end

      def validate_lockfile(lockfile, provider_name:, spec_digest:, diagnostics:)
        return true unless lockfile.source_digest

        provider_valid = lockfile.provider.to_s == provider_name.to_s
        digest_valid = lockfile.spec_digest == spec_digest
        unless provider_valid
          diagnostics.add(
            "DECISION-LOCK-PROVIDER-001", :error,
            "Decisions lock belongs to provider #{lockfile.provider.inspect}, not #{provider_name.inspect}",
            pointer: lockfile.path
          )
        end
        unless digest_valid
          diagnostics.add(
            "DECISION-LOCK-DIGEST-001", :error,
            "Decisions lock was recorded for a different specification digest",
            pointer: lockfile.path,
            details: { recorded_digest: lockfile.spec_digest, current_digest: spec_digest }
          )
        end
        provider_valid && digest_valid
      end

      # A question the compiler settled is no longer open, so the diagnostic
      # that raised it is replaced by the DECISION-* record of how it was
      # settled. Assumptions are always reported, lock or no lock: an unreported
      # assumption is a guess.
      #
      # An answer and an assumption settle different things. An answer closes
      # the finding - somebody read the specification and said what it means, so
      # there is nothing left to report. An assumption closes only the decision:
      # the specification still does not say, and `resolve` must keep offering
      # the question. So an assumed finding stays in the report as information -
      # visible, no longer blocking, and still the reason the question exists.
      def apply_diagnostics(diagnostics, resolution, enforce_lock:)
        applied = resolution.applied.reject { |answer| answer.value == "unresolved" }
        answered = applied.to_h { |answer| [answer.question_id, true] }
        assumed = resolution.assumed.to_h { |question| [question.id, true] }
        retained = diagnostics.filter_map do |diagnostic|
          candidates = questions_for(diagnostic, resolution.questions)
          settled = candidates.any? && candidates.all? do |question|
            (answered[question.id] || assumed[question.id]) && question.subject.match?(RESOLVABLE_SUBJECT)
          end
          next diagnostic unless settled
          next nil if candidates.all? { |question| answered[question.id] }

          diagnostic.severity == :info ? diagnostic : diagnostic.with(severity: :info)
        end

        bag = Diagnostics::Bag.new(retained)
        if enforce_lock
          bag.concat(resolution.diagnostics)
        else
          bag.concat(resolution.diagnostics.select { |diagnostic| diagnostic.code == "DECISION-ASSUMED-001" })
        end
        report_unsupported_decisions(bag, applied)
        bag
      end

      def questions_for(diagnostic, questions)
        questions.select do |question|
          question.code == diagnostic.code &&
            (diagnostic.pointer.to_s.empty? || question.pointer.to_s == diagnostic.pointer.to_s)
        end
      end

      def report_unsupported_decisions(diagnostics, answers)
        answers.reject { |answer| answer.subject.to_s.match?(RESOLVABLE_SUBJECT) }.each do |answer|
          diagnostics.add(
            "DECISION-UNSUPPORTED-001", :error,
            "Decision #{answer.subject}=#{answer.value} cannot yet be lowered into the target contract",
            pointer: answer.pointer,
            details: { question_id: answer.question_id, subject: answer.subject, value: answer.value }
          )
        end
      end

      def apply_to_hir(hir, resolution, diagnostics:)
        Domain::HIR::ApiModel.new(
          provider_name: hir.provider_name,
          title: hir.title,
          version: hir.version,
          servers: hir.servers,
          transport: hir.transport,
          operations: apply_roles(apply_directions(hir.operations, resolution.decisions), resolution.decisions),
          schemas: hir.schemas,
          security_schemes: hir.security_schemes,
          mappings: resolution.apply_to_mappings(hir.mappings),
          diagnostics: diagnostics,
          provenance: hir.provenance
        )
      end

      def apply_directions(operations, decisions)
        directions = decisions.each_with_object({}) do |(subject, value), selected|
          next unless subject.start_with?("direction.") && %w[inbound outbound].include?(value)

          selected[subject.delete_prefix("direction.")] = value.to_sym
        end
        operations.map do |operation|
          direction = directions[operation.id]
          direction ? operation.class.new(**operation.to_h.merge(direction: direction)) : operation
        end
      end

      # A contract role the operator awarded by hand. The analyzer's election
      # ran on evidence and could not separate the candidates; the answer names
      # one, so it is bound here and every other holder of that role is demoted
      # to :unknown before lowering sees the program. Two operations sharing a
      # role would compile two create_requests, which the target contract has no
      # room for and which nothing downstream would notice.
      def apply_roles(operations, decisions)
        chosen = decisions.each_with_object({}) do |(subject, value), selected|
          next unless subject.start_with?("role.") && !value.to_s.empty? && value != "unresolved"

          selected[subject.delete_prefix("role.").to_sym] = value.to_s
        end
        return operations if chosen.empty?

        operations.map do |operation|
          awarded = chosen.key(operation.id)
          next operation.with(role: awarded) if awarded
          next operation.with(role: :unknown) if chosen.key?(operation.role)

          operation
        end
      end
    end
  end
end
