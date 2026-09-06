# frozen_string_literal: true

require "forwardable"

module PayCompiler
  module Analysis
    class OperationExtractor
      class RoleClassifier
        extend Forwardable

        Result = Data.define(:operations, :provenance)
        Candidate = Data.define(:fact, :score, :signals, :matched)
        Facts = Data.define(
          :index, :operation, :verb, :shape, :segments, :resource, :terminal_parameter,
          :parameterized, :tokens, :prose, :tags, :request, :response, :success_codes
        )

        # Contract roles resolved globally, in this order. `cancel` uses the
        # elected `create` as pairing evidence, and `status` uses both. When a
        # document declares no creation, cancellation can strengthen its paired
        # reader, but it cannot choose between several independent lifecycles.
        RESOLUTION_ORDER = %i[create cancel status].freeze
        # Roles the generated BaseService cannot work around silently.
        REQUIRED_ROLES = %i[create status].freeze
        RULES = { create: "ROLE-CREATE-001", status: "ROLE-STATUS-001", cancel: "ROLE-CANCEL-001" }.freeze
        THRESHOLDS = { create: 10, status: 6, cancel: 5 }.freeze
        # Below this gap the winner is only ahead because of the document order
        # tie-break, which is a decision worth surfacing rather than hiding.
        AMBIGUITY_MARGIN = 2
        RUNNER_UP_LIMIT = 3
        # How many contesting operations an ambiguity report names. Every
        # candidate within AMBIGUITY_MARGIN of the winner is contesting the role
        # and becomes a selectable answer on the `role` decision axis, so the
        # list is not capped at the runner-up count: a document that exposes six
        # equally documented payment rails has six answers, not three.
        CONTESTED_LIMIT = 8

        CREATE_METHODS = %w[POST PUT].freeze
        CANCEL_METHODS = %w[POST PUT PATCH DELETE].freeze

        # Schema walking is bounded: a vendor document can carry >1000 schemas
        # and nested resource envelopes still need a finite traversal budget.
        REQUEST_DEPTH = 8
        RESOURCE_DEPTH = 8
        SCAN_BUDGET = 400
        # Descriptions run to paragraphs and are mostly prose about unrelated
        # concepts; the discriminating words sit at the front.
        PROSE_LIMIT = 240

        VERSION_SEGMENT = /\Av\d+(?:[._]\d+)*\z/
        MONEY_FIELD = /
          \A(?:amount|amounts|money|sum|total|price|value|charge)(?:_[a-z0-9]+)*\z
          |_(?:amount|money|sum|total|price|value)\z
        /x
        RECIPIENT_FIELD = /
          recipient|beneficiar|counterpart|destination|payee|instrument|requisite|
          iban|card|wallet|receiver|shopper|creditor|bank_?account|account_?number
        /x
        COLLECTION_FIELDS = %w[items data results entries records content list].freeze
        WRAPPER_FIELDS = %w[data result payload response object item attributes].freeze
        STATUS_FIELDS = %w[status state resultcode result_code].freeze

        # Stems are matched as token prefixes after camelCase and punctuation
        # are split apart, so `createPayout`, `create_payout` and `/payouts`
        # all reach the same evidence.
        CREATE_STEMS = %w[
          create creat new submit initiat start execute make issue order send
          pay payout payin payment deposit withdraw transfer charge disburs
          remit cashout topup fund
          созда выплат платеж перевод отправ пополн оплат
        ].freeze
        NON_CREATE_STEMS = %w[
          find list search lookup query filter eligib estimat quote calculat
          preview simulat validat verif check ping health
          capture void cancel decline reject reverse revoke refund return
          approve confirm settle reauthor adjust close delete remove modif
          webhook callback notif subscri token oauth login logout session auth
          config setting export report download upload statement
          список поиск найти отмен подтверд проверк
        ].freeze
        STATUS_STEMS = %w[
          status state get retriev fetch show detail info describ read poll
          информац состоян статус получ
        ].freeze
        NON_STATUS_STEMS = %w[list search find query export report download batch bulk список поиск].freeze
        # Creations that are not the creation the contract compiles, and which
        # every other create signal reads as one: same method, same amount and
        # recipient fields, same 201. A draft or a proposal is a record filed
        # for a later approval, and a bulk or batch submission carries many
        # payments where create_request creates exactly one. Both routinely
        # outrank the plain single payment they sit next to, because a document
        # spends more words on them.
        #
        # Justified on the train split by bunq (CREATE_DraftPayment and
        # CREATE_PaymentServiceProviderDraftPayment outscoring CREATE_Payment),
        # revolut_business (createPaymentDraft) and yapily (createBulkPayment
        # outscoring createPayment).
        DEFERRED_CREATE_STEMS = %w[draft proposal batch bulk черновик].freeze
        CANCEL_STEMS = %w[cancel void abort revoke decline reject terminate отмен аннул].freeze
        FOLLOW_UP_STEMS = %w[confirm capture commit approve settle подтверд].freeze
        # Exact tokens: `authorization` is a payments noun, `oauth` is not.
        AUTH_TOKENS = %w[oauth token authenticate login logout session credentials].freeze
        BALANCE_TOKENS = %w[balance balances баланс балансы].freeze

        CREATE_WEIGHTS = {
          method: 2,
          collection_path: 2,
          subordinate_path: -6,
          request_money: 4,
          request_recipient: 3,
          money_and_recipient: 3,
          required_money: 1,
          response_money: 2,
          lexicon: 3,
          anti_lexicon: -6,
          prose: 1,
          anti_prose: -3,
          tag: 1,
          anti_tag: -3,
          # Enough to put a draft or a batch behind the plain payment beside it,
          # not enough to drop it below the threshold on its own: a document
          # whose only creation is a batch submission still has a creation.
          deferred: -6,
          created_code: 3,
          no_content: -2,
          response_identifier: 2,
          response_status: 1,
          response_status_enum: 1,
          paired_reader: 3,
        }.freeze

        STATUS_WEIGHTS = {
          method: 2,
          item_path: 5,
          nested_parameter: 1,
          collection_path: -4,
          lexicon: 2,
          anti_lexicon: -5,
          response_identifier: 2,
          response_status: 1,
          response_status_enum: 2,
          response_collection: -5,
          response_money: 1,
          paired_with_create: 6,
          paired_with_cancel: 3,
          same_resource: 2,
          same_tag: 2,
          # One point per further operation attached to the same resource,
          # capped: the resource a document spends most of its surface on is
          # the resource whose state the integration has to poll. It is small
          # on purpose — it separates otherwise identical candidates without
          # overruling a direct pairing.
          resource_cohort: 1,
        }.freeze
        MAX_RESOURCE_COHORT = 3

        CANCEL_WEIGHTS = {
          path_segment: 6,
          operation_id: 4,
          prose: 2,
          subordinate_path: 2,
          same_resource: 2,
        }.freeze

        def initialize(operations:, definition_facts:, view:, source_path:, diagnostics:)
          @operations = operations
          @definition_facts = definition_facts
          @view = view
          @source_path = source_path
          @diagnostics = diagnostics
          @provenance = []
          @fact_builder = OperationFactBuilder.new(
            definition_facts: definition_facts, view: view, fact_class: Facts
          )
        end

        def call
          facts = @operations.each_with_index.map { |operation, index| build_fact(operation, index) }
          @reader_shapes = facts.each_with_object({}) do |fact, memo|
            memo[fact.shape] = true if fact.verb == "GET" && fact.operation.outbound?
          end

          @cohorts = resource_cohorts(facts)

          elected = {}
          RESOLUTION_ORDER.each { |role| elected[role] = elect(role, facts, elected) }
          Result.new(operations: assign(facts, elected), provenance: @provenance.freeze)
        end

        private

        attr_reader :definition_facts, :view, :source_path, :diagnostics

        # --------------------------------------------------------- resolution

        def elect(role, facts, elected)
          ranked = facts
            .select { |fact| eligible?(role, fact) }
            .map { |fact| score(role, fact, elected) }
            .sort_by { |candidate| [-candidate.score, candidate.fact.index] }
          ranked = related_to_create(ranked, elected) if role == :status

          winner = ranked.first
          threshold = THRESHOLDS.fetch(role)
          if conflicting_unanchored_status_resources?(role, ranked, elected, threshold)
            report_unresolved_status_resources(ranked, threshold)
            return nil
          end
          if winner.nil? || winner.score < threshold
            report_unresolved(role, ranked, threshold) unless @unrelated_status
            return nil
          end

          report_assignment(role, ranked)
          winner
        end

        # A status endpoint reads back the resource creation made. Relatedness
        # is scored, and on a small document that is enough - but on a vendor
        # document of several hundred operations the only `GET /.../{id}` in the
        # file wins on being unopposed, and the integration ends up polling some
        # other product's resource while its status vocabulary looks perfectly
        # well formed. So the path relation is a precondition, not a bonus: a
        # candidate addressing a different resource is not a weaker answer to
        # the question, it is an answer to a different one. A shared tag is not
        # enough on its own - vendors routinely tag a whole document with one
        # product name, and a signal every operation carries separates nothing.
        RELATED_TO_CREATE = %i[paired_with_create same_resource paired_with_cancel].freeze

        def related_to_create(ranked, elected)
          return ranked unless elected[:create]

          related = ranked.select { |candidate| candidate.signals.keys.intersect?(RELATED_TO_CREATE) }
          return related unless related.empty? && ranked.any?

          @unrelated_status = true
          report_unrelated_status(ranked.first, elected.fetch(:create))
          []
        end

        # Without create there is no lifecycle resource to anchor fetch_status.
        # One strong reader can still describe a status-only API, but two strong
        # readers of different collections describe different lifecycles. A
        # cancel on one of them does not turn that resource into the provider's
        # global payment resource, so leave the choice explicit for the operator.
        def conflicting_unanchored_status_resources?(role, ranked, elected, threshold)
          return false unless role == :status && elected[:create].nil?

          viable = ranked.select { |candidate| candidate.score >= threshold }
          viable.map { |candidate| collection_shape(candidate.fact) }.uniq.length > 1
        end

        def report_unrelated_status(best, create)
          diagnostics.add(
            "ROLE-STATUS-UNRELATED-001", :error,
            "No status candidate reads the resource #{create.fact.operation.id} creates: the strongest, " \
              "#{best.fact.operation.id} (#{best.fact.verb} #{best.fact.operation.path}), addresses a different " \
              "resource",
            pointer: create.fact.operation.source.pointer,
            details: {
              role: :status,
              create_operation: create.fact.operation.id,
              create_resource: create.fact.resource,
              rejected: best.fact.operation.id,
              rejected_resource: best.fact.resource,
              rejected_score: best.score
            }
          )
        end

        def eligible?(role, fact)
          return false unless fact.operation.outbound?

          case role
          when :create
            CREATE_METHODS.include?(fact.verb) && (fact.request[:money] || fact.response[:money])
          when :status
            fact.verb == "GET" ||
              (fact.verb == "POST" && fact.request[:identifier] && fact.response[:status] &&
                !fact.request[:money] && !fact.request[:recipient])
          when :cancel then CANCEL_METHODS.include?(fact.verb)
          else false
          end
        end

        def score(role, fact, elected)
          matched = {}
          signals = case role
                    when :create then create_evidence(fact, elected, matched)
                    when :status then status_evidence(fact, elected, matched)
                    when :cancel then cancel_evidence(fact, elected, matched)
                    else {}
                    end
          Candidate.new(fact: fact, score: signals.values.sum, signals: signals, matched: matched.freeze)
        end

        def assign(facts, elected)
          winners = elected.each_with_object({}) do |(role, candidate), memo|
            memo[candidate.fact.index] = [role, candidate] if candidate
          end

          facts.map do |fact|
            role, candidate = winners[fact.index]
            if fact.operation.inbound?
              inbound_role(fact)
            elsif role
              bind(fact, role, RULES.fetch(role), candidate.signals.merge(score: candidate.score))
            else
              auxiliary(fact)
            end
          end
        end

        # Endpoints named after webhooks come in two shapes. One receives the
        # provider's notification; the other registers where notifications
        # should go. Only the first can be lowered to process_callback, and the
        # request body separates them: a notification never carries the
        # platform's own endpoint, and a registration always does.
        SUBSCRIPTION_TARGET_FIELDS = %w[url callback_url webhook_url notification_url target_url endpoint].freeze

        def inbound_role(fact)
          if fact.request[:subscription_target]
            bind(fact, :unknown, "ROLE-CALLBACK-001", { rejected: :subscription_registration })
          else
            bind(fact, :callback, "ROLE-CALLBACK-001", { direction: :inbound })
          end
        end

        # Roles outside the four-method contract. They never compete for the
        # contract roles, so they are decided per operation once the global
        # election is over.
        def auxiliary(fact)
          identity = fact.tokens
          if (identity & AUTH_TOKENS).any?
            bind(fact, :auth, "ROLE-AUX-001", { lexicon: :auth })
          elsif (identity & BALANCE_TOKENS).any?
            bind(fact, :balance, "ROLE-AUX-001", { lexicon: :balance })
          elsif follow_up?(fact)
            bind(fact, :follow_up, "ROLE-AUX-001", { lexicon: :follow_up })
          else
            fact.operation
          end
        end

        def follow_up?(fact)
          return false unless %w[POST PUT PATCH].include?(fact.verb)

          any_stem?(tokenize(fact.segments.last), FOLLOW_UP_STEMS) ||
            any_stem?(tokenize(fact.operation.id), FOLLOW_UP_STEMS)
        end

        def bind(fact, role, rule, evidence)
          provenance = Domain::Provenance.new(
            rule: rule,
            decision: :inferred,
            source: fact.operation.source,
            evidence: evidence.merge(role: role)
          )
          fact.operation.with(role: role, provenance: fact.operation.provenance + [provenance])
        end

        # ----------------------------------------------------------- evidence

        def create_evidence(fact, _elected, matched = {})
          weights = CREATE_WEIGHTS
          signals = {}
          signals[:method] = weights[:method]
          signals[fact.parameterized ? :subordinate_path : :collection_path] =
            weights[fact.parameterized ? :subordinate_path : :collection_path]
          signals[:request_money] = weights[:request_money] if fact.request[:money]
          signals[:request_recipient] = weights[:request_recipient] if fact.request[:recipient]
          signals[:money_and_recipient] = weights[:money_and_recipient] if fact.request[:money] && fact.request[:recipient]
          signals[:required_money] = weights[:required_money] if fact.request[:required_money]
          signals[:response_money] = weights[:response_money] if fact.response[:money]
          merge_lexicon(signals, weights, fact, CREATE_STEMS, NON_CREATE_STEMS, matched)
          merge_hits(signals, matched, :deferred, weights[:deferred], stem_hits(fact.tokens + fact.prose, DEFERRED_CREATE_STEMS))
          signals[:created_code] = weights[:created_code] if fact.success_codes.intersect?(%w[201 202])
          signals[:no_content] = weights[:no_content] if fact.success_codes.any? && (fact.success_codes - %w[204]).empty?
          signals[:response_identifier] = weights[:response_identifier] if fact.response[:identifier]
          signals[:response_status] = weights[:response_status] if fact.response[:status]
          signals[:response_status_enum] = weights[:response_status_enum] if fact.response[:status_enum]
          signals[:paired_reader] = weights[:paired_reader] if @reader_shapes["#{fact.shape}/{}"]
          signals
        end

        def status_evidence(fact, elected, matched = {})
          weights = STATUS_WEIGHTS
          signals = { method: weights[:method] }
          shape_signal = if fact.terminal_parameter
                           :item_path
                         elsif fact.parameterized
                           :nested_parameter
                         else
                           :collection_path
                         end
          signals[shape_signal] = weights[shape_signal]
          words = fact.tokens + fact.prose
          merge_hits(signals, matched, :lexicon, weights[:lexicon], stem_hits(words, STATUS_STEMS))
          merge_hits(signals, matched, :anti_lexicon, weights[:anti_lexicon], stem_hits(words, NON_STATUS_STEMS))
          signals[:response_identifier] = weights[:response_identifier] if fact.response[:identifier]
          signals[:response_status] = weights[:response_status] if fact.response[:status]
          signals[:response_status_enum] = weights[:response_status_enum] if fact.response[:status_enum]
          signals[:response_collection] = weights[:response_collection] if fact.response[:collection]
          signals[:response_money] = weights[:response_money] if fact.response[:money]
          cohort = [@cohorts.fetch(collection_shape(fact), 1) - 1, MAX_RESOURCE_COHORT].min
          signals[:resource_cohort] = weights[:resource_cohort] * cohort if cohort.positive?
          merge_pairing(signals, weights, fact, elected)
          signals
        end

        def merge_pairing(signals, weights, fact, elected)
          create = elected[:create]
          if create
            signals[:paired_with_create] = weights[:paired_with_create] if fact.shape == "#{create.fact.shape}/{}"
            signals[:same_resource] = weights[:same_resource] if fact.resource && fact.resource == create.fact.resource
            signals[:same_tag] = weights[:same_tag] if (fact.tags & create.fact.tags).any?
          end

          cancel = elected[:cancel]
          return unless cancel && fact.shape == cancel_anchor_shape(cancel.fact)

          signals[:paired_with_cancel] = weights[:paired_with_cancel]
        end

        # The resource a cancellation acts on: `POST /payouts/{id}/cancel` and
        # `POST /transfers/cancel` both speak about `/payouts/{}` resp.
        # `/transfers/{}` — the same item a status read addresses.
        def cancel_anchor_shape(fact)
          return fact.shape if fact.terminal_parameter

          parent = fact.shape.split("/")[0..-2].join("/")
          return nil if parent.empty?

          parent.end_with?("{}") ? parent : "#{parent}/{}"
        end

        def cancel_evidence(fact, elected, matched = {})
          weights = CANCEL_WEIGHTS
          create = elected[:create]
          signals = {}
          merge_hits(signals, matched, :path_segment, weights[:path_segment], stem_hits(tokenize(fact.segments.last), CANCEL_STEMS))
          merge_hits(signals, matched, :operation_id, weights[:operation_id], stem_hits(tokenize(fact.operation.id), CANCEL_STEMS))
          merge_hits(signals, matched, :prose, weights[:prose], stem_hits(fact.prose, CANCEL_STEMS))
          signals[:subordinate_path] = weights[:subordinate_path] if fact.parameterized
          if create && fact.resource && fact.resource == create.fact.resource
            signals[:same_resource] = weights[:same_resource]
          end
          signals
        end

        # A lexicon signal says a word fired; `matched` says which one, and in
        # which of the three vocabularies the document offers - the operationId
        # and path, the summary, the tags. A reviewer reading `anti_lexicon: -6`
        # cannot check the classifier's reading; one reading
        # `anti_lexicon: ["refund"]` can.
        def merge_lexicon(signals, weights, fact, stems, anti_stems, matched = {})
          {
            lexicon: [fact.tokens, stems], anti_lexicon: [fact.tokens, anti_stems],
            prose: [fact.prose, stems], anti_prose: [fact.prose, anti_stems],
            tag: [fact.tags, stems], anti_tag: [fact.tags, anti_stems],
          }.each { |name, (words, vocabulary)| merge_hits(signals, matched, name, weights[name], stem_hits(words, vocabulary)) }
        end

        # Scores a vocabulary signal and records the words that produced it.
        def merge_hits(signals, matched, name, weight, hits)
          return if hits.empty?

          signals[name] = weight
          matched[name] = hits
        end

        # The stems a vocabulary actually matched, in the vocabulary's own
        # order so the report cannot depend on the order of the document.
        def stem_hits(tokens, stems)
          stems.select { |stem| tokens.any? { |token| token.start_with?(stem) } }
        end

        # -------------------------------------------------------- diagnostics

        def report_assignment(role, ranked)
          winner = ranked.first
          runners_up = ranked[1, RUNNER_UP_LIMIT].to_a.map do |candidate|
            { operation: candidate.fact.operation.id, score: candidate.score, matched: candidate.matched }
          end
          diagnostics.add(
            "ROLE-ASSIGNED-001", :info,
            "Bound role=#{role} to #{winner.fact.operation.id} " \
              "(#{winner.fact.operation.method} #{winner.fact.operation.path}) at weight #{winner.score}" \
              "#{closest_rival_note(runners_up)}",
            pointer: winner.fact.operation.source.pointer,
            details: {
              role: role, score: winner.score, signals: winner.signals,
              matched: winner.matched, runners_up: runners_up
            }
          )
          report_ambiguity(role, ranked)
        end

        # The closest rival is stated even when it lost by more than the
        # ambiguity margin. A reader who sees 32 against 31 knows the binding
        # was one point away from being a question, so a bind that is merely
        # confident stops looking like a bind that is certain. The margin
        # decides whether to ASK; this decides what to SAY, and the numbers
        # were computed either way.
        def closest_rival_note(runners_up)
          rival = runners_up.first
          return "" unless rival

          ", closest rival #{rival[:operation]} at #{rival[:score]}"
        end

        def report_ambiguity(role, ranked)
          winner, contender = ranked
          return unless contender
          return if (winner.score - contender.score) > AMBIGUITY_MARGIN

          margin = winner.score - contender.score
          resolution = margin.zero? ? "document order would select" : "the evidence favours"
          severity = margin.zero? ? :error : :warning
          diagnostics.add(
            "ROLE-AMBIGUOUS-001", severity,
            "role=#{role} is contested: #{winner.fact.operation.id} (#{winner.score}) and " \
              "#{contender.fact.operation.id} (#{contender.score}); #{resolution} " \
              "#{winner.fact.operation.id} by #{margin}",
            pointer: winner.fact.operation.source.pointer,
            details: {
              role: role,
              selected: winner.fact.operation.id,
              contender: contender.fact.operation.id,
              margin: margin,
              candidates: contesting(ranked),
            }
          )
        end

        # Every operation the evidence cannot separate from the winner, in
        # ranked order. These are the answers the `role` decision axis offers,
        # so they carry enough of the endpoint for an operator to recognise it
        # without opening the specification.
        def contesting(ranked)
          winner = ranked.first
          ranked
            .take_while { |candidate| (winner.score - candidate.score) <= AMBIGUITY_MARGIN }
            .first(CONTESTED_LIMIT)
            .map { |candidate| describe(candidate) }
        end

        def describe(candidate)
          {
            operation: candidate.fact.operation.id,
            method: candidate.fact.verb,
            path: candidate.fact.operation.path,
            score: candidate.score,
          }
        end

        def report_unresolved(role, ranked, threshold)
          return unless REQUIRED_ROLES.include?(role)

          best = ranked.first
          message = if best
                      "No operation carries enough evidence for role=#{role}: the strongest candidate " \
                        "#{best.fact.operation.id} reached #{best.score} of the #{threshold} required"
                    else
                      "No operation is eligible for role=#{role}"
                    end
          details = {
            role: role,
            threshold: threshold,
            candidates: ranked.first(RUNNER_UP_LIMIT).map do |candidate|
              describe(candidate).merge(signals: candidate.signals)
            end,
          }
          record_unresolved(role, message, details)
        end

        def report_unresolved_status_resources(ranked, threshold)
          viable = ranked.select { |candidate| candidate.score >= threshold }
          resources = viable.group_by { |candidate| collection_shape(candidate.fact) }
          named_resources = resources.keys.first(RUNNER_UP_LIMIT)
          named_resources << "..." if resources.length > RUNNER_UP_LIMIT
          message = "No single status operation can be inferred without a create operation: " \
            "the candidates read different resources (#{named_resources.join(', ')})"
          details = {
            role: :status,
            threshold: threshold,
            reason: :multiple_resources_without_create,
            candidates: viable.first(RUNNER_UP_LIMIT).map do |candidate|
              describe(candidate).merge(
                resource: collection_shape(candidate.fact),
                signals: candidate.signals
              )
            end,
          }
          record_unresolved(:status, message, details)
        end

        def record_unresolved(role, message, details)
          diagnostics.add("ROLE-UNRESOLVED-001", :warning, message, details: details)
          @provenance << Domain::Provenance.new(
            rule: RULES.fetch(role),
            decision: :unresolved,
            source: Domain::Source.new(path: source_path, pointer: "#/paths"),
            evidence: details,
            note: message
          )
        end

        # --------------------------------------------------------------- facts

        attr_reader :fact_builder

        def_delegators :fact_builder, :build_fact, :collection_shape, :resource_cohorts, :tokenize, :any_stem?
      end
    end
  end
end
