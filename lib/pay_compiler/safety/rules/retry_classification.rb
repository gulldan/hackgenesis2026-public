# frozen_string_literal: true

require_relative "../rule"

module PayCompiler
  module Safety
    module Rules
      # Which failures of a money-moving request may be retried, and how?
      #
      # Retrying a 422 is pointless; blindly retrying a 500 is unsafe, because
      # the provider may already have created the payout. A server failure is
      # an unknown outcome that must be reconciled before any resend.
      #
      # The rule requires the compiled program to give retry-safe and
      # non-retryable responses different actions, and to consume the backoff
      # signal the provider publishes (Retry-After, X-RateLimit-Reset) rather
      # than guessing an interval.
      class RetryClassification < Rule
        RETRY_SAFE = %w[402 408 409 423 425 429 500 502 503 504].freeze
        NON_RETRYABLE = %w[400 401 403 404 405 410 422].freeze
        TERMINAL_ACTIONS = %w[reject not_found unauthorized failure].freeze
        BLIND_RETRY_ACTIONS = %w[retry retry_later backoff].freeze
        BACKOFF_HEADERS = /\A(?:retry-after|x-ratelimit-reset|x-rate-limit-reset|ratelimit-reset|x-ratelimit-retry-after)\z/i
        BACKOFF_ARGUMENTS = %i[retry_after backoff retries retry_policy rate_limit].freeze

        def code
          "PAY-RETRY-001"
        end

        def title
          "Retry classification and backoff"
        end

        def call(compilation)
          operation = create_operation(compilation)
          return no_create_operation unless operation

          actions = compiled_actions(compilation, operation)
          safe = actions.select { |status, _action| RETRY_SAFE.include?(status) }
          unsafe = actions.select { |status, _action| NON_RETRYABLE.include?(status) }
          collisions = (safe.values & unsafe.values).sort
          terminal_retryables = safe.select { |_status, action| TERMINAL_ACTIONS.include?(action) }
          blind_server_retries = actions.select do |status, action|
            status.match?(/\A5\d\d\z/) && BLIND_RETRY_ACTIONS.include?(action)
          end
          hints = backoff_hints(compilation)
          consumed = backoff_consumed?(compilation)
          evidence = collect_evidence(compilation, operation, safe, unsafe, collisions, hints, consumed)
          pointer = "#{pointer_of(operation)}/responses"

          return collision(evidence, pointer, collisions) unless collisions.empty?
          return terminal_retryable(evidence, pointer, terminal_retryables) unless terminal_retryables.empty?
          return blind_server_retry(evidence, pointer, blind_server_retries) unless blind_server_retries.empty?
          return no_retryable_class(evidence, pointer, operation) if safe.empty?
          return ignored_hint(evidence, pointer, hints) if !hints.empty? && !consumed

          verdict(
            :pass,
            "Retry-safe and non-retryable failures of the money-moving request are compiled to distinct actions.",
            evidence: evidence,
            pointer: pointer
          )
        end

        private

        def no_create_operation
          verdict(
            :warn,
            "No money-moving create operation was identified, so retry behaviour cannot be audited.",
            evidence: [fact("no operation was classified with role=create")],
            remediation: "Bind the money-moving operation explicitly, then re-run the audit."
          )
        end

        def collision(evidence, pointer, collisions)
          verdict(
            :fail,
            "Retry-safe and non-retryable failures are compiled to the same action #{quote_list(collisions)}: the caller cannot tell a rejection from a timeout.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Give transport-level and rate-limit failures their own action. A 5xx may mean the payout exists; it must be reconciled through the status endpoint, never re-sent as a fresh request."
          )
        end

        def terminal_retryable(evidence, pointer, terminal)
          verdict(
            :fail,
            "Response #{quote_list(terminal.keys.sort)} is compiled to a terminal #{quote_list(terminal.values.uniq.sort)}, which abandons a payment that may already exist at the provider.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Map transport and server failures to a retry or reconcile action, never to a rejection."
          )
        end

        def no_retryable_class(evidence, pointer, operation)
          verdict(
            :warn,
            "The specification declares no retry-safe failure for #{operation.method} #{operation.path}, so a timeout or a 5xx falls into the unknown branch.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Ask the provider which failures are safe to repeat and document a rate-limit contract. Until then treat every non-answer as an unknown outcome and reconcile through the status endpoint before any retry."
          )
        end

        def blind_server_retry(evidence, pointer, responses)
          verdict(
            :fail,
            "Server response #{quote_list(responses.keys.sort)} is compiled to a blind retry instead of an unknown outcome.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Return the compiled unknown-outcome policy and reconcile through the status operation before deciding whether the original create may be sent again."
          )
        end

        def ignored_hint(evidence, pointer, hints)
          verdict(
            :warn,
            "The provider publishes a backoff signal #{quote_list(hints.keys.sort)} that the compiled program never reads.",
            evidence: evidence,
            pointer: pointer,
            remediation: "Read #{quote_list(hints.keys.sort)} from the response and wait for the interval the provider asked for. Blind exponential backoff against a published reset time extends outages and burns the rate-limit budget."
          )
        end

        def compiled_actions(compilation, operation)
          map = error_map(compilation)
          targets = terminator_targets(compilation, :create_request)
          Array(operation.responses.keys).map(&:to_s).sort.each_with_object({}) do |status, result|
            next if status.match?(/\A2\d\d\z/)

            result[status] = (targets[status] || map[status] || "unknown").to_s
          end
        end

        def terminator_targets(compilation, name)
          terminator = procedure_terminator(compilation, name)
          return {} unless terminator

          terminator.targets.each_with_object({}) { |(condition, target), result| result[condition.to_s] = target.to_s }
        end

        # Headers the provider declares on its own rate-limit / retry responses.
        def backoff_hints(compilation)
          hints = {}
          operations(compilation).each do |candidate|
            candidate.responses.each do |status, response|
              next unless response.is_a?(Hash)

              headers = response["headers"]
              next unless headers.is_a?(Hash)

              headers.each_key do |header|
                next unless header.to_s.match?(BACKOFF_HEADERS)

                hints[header.to_s] ||= "#{pointer_of(candidate)}/responses/#{status}/headers/#{escape_pointer(header)}"
              end
            end
          end
          hints.sort.to_h
        end

        def backoff_consumed?(compilation)
          procedure_instructions(compilation, :create_request).any? do |item|
            item.arguments.keys.map(&:to_sym).any? { |key| BACKOFF_ARGUMENTS.include?(key) } ||
              (item.opcode == :extract && item.arguments[:path].to_s.match?(BACKOFF_HEADERS))
          end
        end

        def collect_evidence(compilation, operation, safe, unsafe, collisions, hints, consumed)
          entries = []
          entries << fact(
            "create_request declares responses #{quote_list(Array(operation.responses.keys).map(&:to_s).sort)}",
            "#{pointer_of(operation)}/responses"
          )
          entries << fact(
            safe.empty? ? "no declared response is retry-safe" : "retry-safe: #{format_actions(safe)}",
            mir_ref(:create_request)
          )
          entries << fact(
            unsafe.empty? ? "no declared response is a definitive rejection" : "non-retryable: #{format_actions(unsafe)}",
            mir_ref(:create_request)
          )
          entries << fact(
            collisions.empty? ? "the two classes share no action, so a caller can branch on the compiled action alone" : "shared action(s) #{quote_list(collisions)}",
            mir_ref(:create_request)
          )
          hints.each do |header, pointer|
            entries << fact("the provider publishes `#{header}` on a rate-limit response", pointer)
          end
          entries << fact("no rate-limit or retry hint header is declared anywhere in the specification") if hints.empty?
          entries << fact(
            consumed ? "the compiled program reads the published backoff hint" : "no instruction reads a retry hint: backoff would be blind",
            mir_ref(:create_request)
          )
          entries.compact
        end

        def format_actions(actions)
          actions.sort.map { |status, action| "#{status} -> #{action}" }.join(", ")
        end
      end
    end
  end
end
