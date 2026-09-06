# frozen_string_literal: true

module PayCompiler
  module Decisions
    class Resolver
      class QuestionBuilder
        # The one platform state that costs nothing to be wrong about. A status
        # the dictionary does not recognise is not evidence of an ending, and
        # the three-state contract makes the consequences asymmetric: reading it
        # as `approved` pays a merchant on a guess, reading it as `rejected`
        # closes an operation that may still be running, and reading it as
        # `in_progress` keeps polling until something the compiler does
        # recognise arrives. So the compiler takes the reading it can defend,
        # says so, and keeps asking the question - which is the difference
        # between a best-effort default and a silent guess.
        UNKNOWN_STATUS_ASSUMPTION = Assumption.new(
          value: "in_progress",
          rationale: "unknown provider status is treated as non-final: polling continues and no money is " \
            "released; override on the status_mapping axis"
        ).freeze

        def initialize(compilation)
          @compilation = compilation
        end

        def call
          [
            money_questions,
            currency_exponent_questions,
            role_questions,
            conditional_requirement_questions,
            field_source_questions,
            field_source_parameter_questions,
            status_questions,
            webhook_questions,
            direction_questions
          ].flatten
            .uniq(&:id)
            .sort_by { |question| [ORDER.fetch(question.code, 99), question.code, question.subject] }
            .map { |question| SELF_SCORED_CODES.include?(question.code) ? question : question.with(blocking: question.blocking? || blocking?(question.code)) }
            .freeze
        end

        # Codes whose questions already read the severity off the individual
        # diagnostic they were built from. The per-code fallback below asks
        # whether *any* finding with that code is an error, which is right for a
        # code that raises one question per compilation and wrong for one that
        # raises several: a tied create must not drag a merely-thin cancel lead
        # into blocking the release with it.
        SELF_SCORED_CODES = %w[ROLE-AMBIGUOUS-001 ROLE-UNRESOLVED-001].freeze

        # The reconstructed conditional-requirement rules, in the shape the
        # generated service enforces them. One entry per `required_if` question,
        # carrying the subject that answers it.
        #
        # Everything here is read off TYPE-DISCRIM-001: which values implicate
        # the field, where the field is, and where the union sits in the request
        # body. The analyzer reconstructed the union once; reconstructing it a
        # second time here is how the two readings came to disagree.
        def conditional_requirements
          @conditional_requirements ||= diagnostics_with("TYPE-DISCRIM-001").flat_map do |diagnostic|
            details = Resolver.read(diagnostic, :details) || {}
            schema = Resolver.read(details, :schema).to_s
            tag = Resolver.read(details, :tag).to_s
            all_variants = Array(Resolver.read(details, :variants)).map(&:to_s).freeze
            Array(Resolver.read(details, :conditional_fields)).filter_map do |field|
              name = Resolver.read(field, :path).to_s
              next nil if schema.empty? || tag.empty? || name.empty?

              {
                "schema" => schema.freeze,
                "pointer" => Resolver.read(field, :pointer).to_s.freeze,
                "path" => Resolver.read(details, :request_path),
                "tag" => tag.freeze,
                "field" => name.freeze,
                "variants" => Array(Resolver.read(field, :variants)).map(&:to_s).freeze,
                "all_variants" => all_variants,
                "subject" => "field.required_if.#{schema}.#{name}".freeze
              }.freeze
            end
          end.freeze
        end

        private

        attr_reader :compilation

        # A field whose description says it is required for some values of a
        # sibling enum, in a schema that declares no `oneOf` and no
        # `discriminator`. The rule was read out of prose, so the compiler
        # states it as a decision instead of quietly enforcing an invention.
        def conditional_requirement_questions
          conditional_requirements.map do |requirement|
            variants = requirement.fetch("variants")
            tag = requirement.fetch("tag")
            listed = variants.map { |value| "#{tag}=#{value}" }.join(", ")
            enforceable = !requirement["path"].nil?

            Question.new(
              code: "TYPE-DISCRIM-001",
              subject: requirement.fetch("subject"),
              pointer: requirement.fetch("pointer"),
              prompt: [
                "#{requirement.fetch('schema')}.#{requirement.fetch('field')} is documented as conditional on #{tag}",
                "(#{listed}), but the schema declares no oneOf and no discriminator, so the rule was read from prose.",
                enforceable ? nil : "The compiler could not locate #{requirement.fetch('schema')} in the request body, so no option can be enforced.",
                "When is #{requirement.fetch('field')} required?"
              ].compact.join(" "),
              # An option the compiler could not carry out is not offered. Where
              # the union is unaddressable, answering "documented" would record
              # a rule that compiles into nothing, which is the silent clearance
              # this whole axis exists to prevent.
              options: [
                enforceable ? ["documented", "Required exactly when #{listed}. check_conditions rejects the operation before the request is built."] : nil,
                enforceable ? ["always", "Required for every #{tag}, including #{(requirement.fetch('all_variants') - variants).join(', ')}."] : nil,
                ["never", "Never required. The prose describes the field, it does not constrain it."],
                ["unresolved", "Keep the decision open. The generated service does not check the field at all."]
              ].compact,
              default: "unresolved",
              assumption: documented_assumption(requirement, listed, enforceable),
              # An unanswered conditional requirement is not harmless. Every
              # other open decision degrades loudly - an unmapped status refuses
              # the transition, an unresolved unit emits no scaling - but this
              # one degrades into no check at all, and the request leaves for
              # the provider missing a field the specification says it needs.
              # So it is settled by the assumption below and enforced, or it
              # blocks the release. There is no third outcome.
              blocking: true
            )
          end
        end

        # The rule is in the specification: the field's own description says it
        # is required when the sibling discriminator has a particular value, and
        # the pointer on the question points at it. The compiler enforces what
        # it read instead of dropping it, and never silently: the value is
        # reported as DECISION-ASSUMED-001, printed by the CLI, listed in the
        # integration guide, and replaced by any recorded answer.
        #
        # Nothing is assumed when the union could not be located in the request
        # body. There the compiler has no rule it can carry out, so it asks
        # instead of inventing one, and TYPE-DISCRIM-001 holds the release until
        # somebody answers.
        def documented_assumption(requirement, listed, enforceable)
          return nil unless enforceable

          path = requirement.fetch("path").to_s
          Assumption.new(
            value: "documented",
            rationale: "the description of #{requirement.fetch('schema')}.#{requirement.fetch('field')} " \
              "documents it as required when #{listed}, and the request body carries that union at " \
              "#{path.empty? ? 'its root' : path}"
          )
        end

        def money_questions
          diagnostics_with("MONEY-UNIT-UNRESOLVED").map do |diagnostic|
            details = Resolver.read(diagnostic, :details) || {}
            field = Resolver.read(money_mapping, :request_field) || "amount"
            excerpt = Resolver.read(details, :excerpt).to_s
            currency = Resolver.read(money_mapping, :currency).to_s
            source = Resolver.read(details, :evidence_source).to_s
            minor = Resolver.read(details, :minor_excerpt).to_s
            major = Resolver.read(details, :major_excerpt).to_s

            Question.new(
              code: "MONEY-UNIT-UNRESOLVED",
              subject: "money.unit.#{field}",
              pointer: Resolver.read(diagnostic, :pointer),
              prompt: [
                money_subject_sentence(field, source, minor, major),
                currency.empty? || currency == "UNKNOWN" ? nil : "Declared currency: #{currency}.",
                money_evidence_sentence(excerpt, source, minor, major),
                "The platform contract passes Money<major,decimal>. Which unit does the provider field expect?"
              ].compact.join(" "),
              options: [
                ["major", "Whole currency units. The amount is sent unchanged (factor 1); choosing this for a minor-unit API would understate the transfer."],
                ["minor", "Minor units. The exact factor comes from the runtime currency and provider registry; amounts that cannot be represented exactly are rejected."],
                ["unresolved", "Keep the decision open. Strict compilation keeps refusing this integration and no scaling instruction is emitted."]
              ],
              default: "unresolved",
              assumption: unit_assumption(details)
            )
          end
        end

        # ISO 4217 does not settle every currency: payment APIs document a
        # handful of them with a different number of decimals, and the two
        # readings are a hundredfold apart on every transfer. The compiler has
        # no evidence to prefer one - the specification does not say, and the
        # name typed after --provider is not a fact about the API - so it asks,
        # offers no default and holds the release until the answer is recorded.
        def currency_exponent_questions
          diagnostics_with("MONEY-EXPONENT-CONTESTED-001").map do |diagnostic|
            details = Resolver.read(diagnostic, :details) || {}
            currency = Resolver.read(details, :currency).to_s
            candidates = Resolver.read(details, :candidates) || {}

            Question.new(
              code: "MONEY-EXPONENT-CONTESTED-001",
              subject: "money.exponent.#{currency}",
              pointer: Resolver.read(diagnostic, :pointer),
              prompt: currency_exponent_prompt(currency, candidates.keys.map(&:to_i)),
              options: candidates.map { |exponent, rationale| [exponent.to_s, rationale.to_s] } +
                [["unresolved", "Keep the decision open. #{currency} stays out of the emitted exponent table and " \
                  "the generated service refuses every #{currency} amount."]],
              default: "unresolved",
              blocking: true
            )
          end
        end

        def currency_exponent_prompt(currency, exponents)
          spread = exponents.max - exponents.min
          [
            "The minor-unit exponent of #{currency} is not settled by ISO 4217 alone: the payment APIs that " \
              "document #{currency} do not all count it the same way, and this specification does not say which " \
              "reading it follows.",
            spread.zero? ? nil : "The options are a factor of #{10**spread} apart on every #{currency} transfer.",
            "How many decimals does this API count #{currency} in?"
          ].compact.join(" ")
        end

        def money_subject_sentence(field, source, minor, major)
          return "The specification states both units for #{field}." unless minor.empty? || major.empty?
          return "The specification never states the currency unit of #{field}." if source.empty?

          "The specification states the currency unit of #{field}, but not on the field itself."
        end

        def money_evidence_sentence(excerpt, source, minor, major)
          unless minor.empty? || major.empty?
            return "Minor units: #{truncate(minor)} Major units: #{truncate(major)}"
          end
          return "There is no unit vocabulary anywhere the compiler looked." if excerpt.empty?
          return "Only evidence found: #{truncate(excerpt)}" if source.empty?

          "#{source.sub(/\A./, &:upcase)} says: #{truncate(excerpt)}"
        end

        # The unit is in the document, only not in the amount field's own
        # description: the enclosing schema, the operation, a tag or the API
        # summary states it. That is evidence the compiler read, so it acts on
        # it rather than holding the release over a sentence it already found -
        # and never quietly: the value is reported as DECISION-ASSUMED-001,
        # printed by the CLI, listed in the integration guide, and replaced by
        # one line on the amount_unit axis of decisions.lock.yml.
        #
        # Nothing is assumed from the field's own silence, and nothing from
        # evidence that names both units. There the compiler has no reading to
        # act on, so it asks, and MONEY-UNIT-UNRESOLVED holds the release.
        def unit_assumption(details)
          value = Resolver.read(details, :assumed_unit).to_s
          return nil unless %w[major minor].include?(value)

          Assumption.new(
            value: value,
            rationale: "the amount field states no unit, but #{Resolver.read(details, :evidence_source)} does: " \
              "#{truncate(Resolver.read(details, :excerpt).to_s, 120)}"
          )
        end

        # Which endpoint plays a contract role, when the evidence in the
        # specification cannot say. Two shapes reach here: several operations
        # tied inside the ambiguity margin (ROLE-AMBIGUOUS-001), and no operation
        # clearing the role threshold while candidates exist (ROLE-UNRESOLVED-001).
        #
        # Both are the same question - which of these endpoints does the platform
        # call - and both are asked instead of answered. A create bound to the
        # wrong operation moves real money through an endpoint nobody chose, so
        # this axis carries no assumption at all: unanswered means unbound.
        def role_questions
          %w[ROLE-AMBIGUOUS-001 ROLE-UNRESOLVED-001].flat_map do |code|
            diagnostics_with(code).filter_map do |diagnostic|
              details = Resolver.read(diagnostic, :details) || {}
              role = Resolver.read(details, :role).to_s
              candidates = Array(Resolver.read(details, :candidates)).reject { |candidate| Resolver.read(candidate, :operation).to_s.empty? }
              next nil if role.empty? || candidates.empty?

              Question.new(
                code: code,
                subject: "role.#{role}",
                pointer: Resolver.read(diagnostic, :pointer),
                prompt: role_prompt(code, role, candidates, Resolver.read(diagnostic, :message)),
                options: candidates.map { |candidate| role_option(role, candidate) } + [
                  ["unresolved", "Bind no operation to role=#{role}. #{ROLE_UNBOUND.fetch(role, "The generated service implements nothing for this role.")}"]
                ],
                default: "unresolved",
                blocking: Resolver.read(diagnostic, :severity).to_s == "error"
              )
            end
          end
        end

        # What the generated service does with the endpoint the answer names.
        ROLE_CONSEQUENCE = {
          "create" => "create_request builds the platform's payment against this endpoint and sends it there.",
          "status" => "fetch_status polls this endpoint and reads the payment's state out of its response.",
          "cancel" => "the cancellation procedure calls this endpoint.",
        }.freeze
        ROLE_UNBOUND = {
          "create" => "create_request is not generated and no money leaves the platform through this integration.",
          "status" => "fetch_status is not generated; the outcome is routed to manual review instead of polled.",
          "cancel" => "no cancellation is generated.",
        }.freeze

        # An unresolved role has several distinct reasons - nothing cleared the
        # threshold, or several readers describe different lifecycles - and the
        # classifier already wrote the precise one. Restating it here in weaker
        # words is how two readings of the same finding come to disagree, so the
        # prompt quotes it and only adds the scores.
        def role_prompt(code, role, candidates, message)
          scored = candidates.map { |candidate| "#{Resolver.read(candidate, :operation)} (#{Resolver.read(candidate, :score)})" }.join(", ")
          opening = if code == "ROLE-AMBIGUOUS-001"
                      "#{candidates.length} operations contest role=#{role} within the ambiguity margin: #{scored}."
                    else
                      "#{truncate(message, 300).delete_suffix(".")}. Closest candidates: #{scored}."
                    end
          "#{opening} Path order is not payment semantics, so the compiler binds nothing. " \
            "Which endpoint plays role=#{role} for this provider?"
        end

        def role_option(role, candidate)
          [
            Resolver.read(candidate, :operation).to_s,
            "#{Resolver.read(candidate, :method).to_s.upcase} #{Resolver.read(candidate, :path)} — #{ROLE_CONSEQUENCE.fetch(role, "the generated service binds this endpoint to role=#{role}.")}",
          ]
        end

        # A required create-request field the platform contract has no source
        # for. The specification cannot answer this: whether merchantAccount is
        # an account-level constant is a fact about the integration, so the
        # operator says so and the compiler records it next to the field.
        def field_source_questions
          diagnostics_with("FIELD-REQUIRED-UNMAPPED-001").filter_map do |diagnostic|
            details = Resolver.read(diagnostic, :details) || {}
            next nil if Resolver.read(details, :role).to_s == "status"

            field = Resolver.read(details, :provider_field).to_s
            next nil if field.empty?

            variable = Domain::SemanticFieldClassifier.configuration_variable(
              Domain::SemanticFieldClassifier.configuration_source(provider_name, field)
            )
            Question.new(
              code: "FIELD-REQUIRED-UNMAPPED-001",
              subject: "field.source.#{field}",
              pointer: Resolver.read(diagnostic, :pointer),
              prompt: "The provider requires #{field} in every create request and the platform operation " \
                "carries no field for it. Is it an account-level constant the integration is configured with?",
              options: configuration_options(variable, "The field is not sent"),
              default: "unresolved",
              assumption: account_constant_assumption(field, variable)
            )
          end
        end

        # The same axis for a required query, header or path parameter the
        # target contract binds nothing to. A parameter and a body field can
        # carry the same name in one operation, so the subject names the wire
        # location the parameter travels in: `field.source.query.locale` reads
        # as the location it appears in on the request, which is how the
        # specification names it too.
        def field_source_parameter_questions
          diagnostics_with("WIRE-PARAM-UNBOUND-001").filter_map do |diagnostic|
            details = Resolver.read(diagnostic, :details) || {}
            location = Resolver.read(details, :location).to_s
            name = Resolver.read(details, :name).to_s
            next nil if name.empty? || !PARAMETER_LOCATIONS.include?(location)

            variable = Domain::SemanticFieldClassifier.configuration_variable(
              Domain::SemanticFieldClassifier.configuration_source(provider_name, name)
            )
            Question.new(
              code: "WIRE-PARAM-UNBOUND-001",
              subject: "field.source.#{location}.#{name}",
              pointer: Resolver.read(diagnostic, :pointer),
              prompt: "#{Resolver.read(details, :operation_id)} requires #{location} parameter #{name} and the platform " \
                "contract binds nothing to it. Is it an account-level constant the integration is configured with?",
              options: configuration_options(variable, "The parameter is not sent"),
              default: "unresolved",
              assumption: account_constant_assumption(name, variable)
            )
          end
        end

        def configuration_options(variable, omission)
          [
            ["configuration", "Account-level constant. The generated service reads #{variable} at startup and " \
              "sends it unchanged; a missing variable fails the request as a configuration error before anything is sent."],
            ["unresolved", "Keep the decision open. #{omission}, the provider rejects the request " \
              "and the release stays blocked."]
          ]
        end

        # Whether a name is per-account or per-call is not in the document, but
        # it is not a coin toss either: every generator that has faced this
        # marks the same handful of names as set-once-per-account, so the
        # compiler reads the name and says what it read. The assumption is
        # reported as DECISION-ASSUMED-001, printed by the CLI, listed in the
        # integration guide, and overridden by any recorded answer. A name the
        # list does not know stays a blocking question.
        def account_constant_assumption(name, variable)
          token = Domain::SemanticFieldClassifier.account_constant(name)
          return nil if token.nil?

          Assumption.new(
            value: "configuration",
            rationale: "#{name} matches the account-constant token #{token}, which names the integration's own " \
              "account rather than the operation; the generated service reads it from #{variable}"
          )
        end

        def status_questions
          diagnostics_with("STATUS-UNMAPPED-001").filter_map do |diagnostic|
            details = Resolver.read(diagnostic, :details) || {}
            value = status_value(Resolver.read(details, :provider_status))
            next nil if value.nil?

            Question.new(
              code: "STATUS-UNMAPPED-001",
              subject: "status.#{value}",
              pointer: Resolver.read(diagnostic, :pointer) || status_pointer(value),
              prompt: [
                "Provider status #{value.inspect} has no Space Payments equivalent.",
                mapped_statuses_sentence,
                "Is #{value.inspect} already a final outcome, or is the operation still in progress?"
              ].compact.join(" "),
              options: PLATFORM_STATUS_OPTIONS,
              default: "in_progress",
              assumption: Analysis::StatusVocabulary.ambiguous?(value) ? nil : UNKNOWN_STATUS_ASSUMPTION
            )
          end
        end

        def webhook_questions
          callbacks = operations.select { |operation| Resolver.read(operation, :direction).to_s == "inbound" }
          return [] if callbacks.empty?

          callbacks.flat_map do |operation|
            id = Resolver.read(operation, :id).to_s
            pointer = operation_pointer(operation)
            header = signature_header(operation)
            next [] if header.nil? && Resolver.read(webhook_mapping, :signature_header).nil?

            header ||= Resolver.read(webhook_mapping, :signature_header).to_s
            evidence = signature_evidence(operation)
            algorithm = Resolver.read(webhook_mapping, :signature_algorithm).to_s.downcase
            encoding = Resolver.read(webhook_mapping, :signature_encoding).to_s.downcase
            material = Resolver.read(webhook_mapping, :signature_material).to_s
            questions = []
            if algorithm.match?(/\A(?:|unresolved|unknown)\z/)
              questions << Question.new(
                code: "SEC-WEBHOOK-001",
                subject: "webhook.signature_algorithm.#{id}",
                pointer: pointer,
                prompt: [
                  "Which algorithm verifies #{header}?",
                  evidence.empty? ? "The specification does not name a supported digest algorithm." : "Specification says: #{truncate(evidence)}",
                  "The generated endpoint rejects every callback until this is pinned."
                ].join(" "),
                options: [
                  ["hmac-sha256", "Verify an HMAC-SHA256 digest with #{env_prefix}_CALLBACK_SECRET."],
                  ["jws-rs256", "Verify compact JWS with RS256 using a public PEM or the documented JWKS endpoint."],
                  ["unresolved", "Keep the decision open and reject every callback."]
                ],
                default: "unresolved"
              )
            end
            if encoding == "unresolved" && !algorithm.match?(/\A(?:|unresolved|unknown|jws-rs256)\z/)
              questions << Question.new(
                code: "SEC-WEBHOOK-001",
                subject: "webhook.signature_encoding.#{id}",
                pointer: pointer,
                prompt: [
                  "How is the #{header} value encoded?",
                  evidence.empty? ? "The specification does not say." : "Specification says: #{truncate(evidence)}",
                  "The signature is always computed over the raw request bytes, never over re-serialized JSON."
                ].compact.join(" "),
                options: [
                  ["hex_lower", "Lowercase hexadecimal HMAC digest."],
                  ["hex_upper", "Uppercase hexadecimal HMAC digest."],
                  ["base64", "Standard Base64 HMAC digest."],
                  ["base64url", "URL-safe Base64 HMAC digest without padding."],
                  ["unresolved", "Keep the decision open. Verification stays disabled and process_callback refuses the payload."]
                ],
                default: signature_encoding_default(evidence),
                assumption: hmac_digest_assumption(algorithm, evidence)
              )
            end
            if material == "unresolved" && algorithm == "hmac-sha256"
              material_options = [
                ["raw_body", "The exact raw HTTP request-body bytes."]
              ]
              if Resolver.read(webhook_mapping, :signature_tolerance_seconds).is_a?(Integer)
                material_options << [
                  "timestamp.raw_body",
                  "The documented timestamp, a literal period, and the exact raw HTTP request-body bytes."
                ]
              end
              material_options << [
                "unresolved", "Keep the decision open. Verification stays disabled and process_callback refuses the payload."
              ]
              questions << Question.new(
                code: "SEC-WEBHOOK-001",
                subject: "webhook.signature_material.#{id}",
                pointer: pointer,
                prompt: [
                  "Which exact bytes are authenticated by #{header}?",
                  evidence.empty? ? "The specification does not identify the signed material." : "Specification says: #{truncate(evidence)}",
                  "Choose timestamp.raw_body only when the provider signs the documented timestamp followed by a period and the exact raw HTTP body."
                ].join(" "),
                options: material_options,
                default: "unresolved",
                assumption: hmac_material_assumption(algorithm, material_options)
              )
            end
            questions << unverified_callback_question(id, pointer, header)
            questions
          end
        end

        # The host platform decides what `process_callback` is handed. A
        # signature over raw bytes cannot be recomputed from a parsed JSON hash:
        # the bytes are gone. So when the platform delivers no raw body the
        # compiler is choosing between refusing an authenticated-by-contract
        # notification and trusting an unauthenticated one, and it refuses to
        # make that choice quietly.
        def unverified_callback_question(id, pointer, header)
          parsed = parsed_json_delivery?
          Question.new(
            code: "SEC-CALLBACK-ENVELOPE-001",
            subject: "webhook.unverified_callback.#{id}",
            pointer: pointer,
            prompt: [
              "What must happen when the platform delivers this callback as already-parsed JSON,",
              "with no raw request body for #{header} to be verified against?",
              "The raw bytes cannot be reconstructed by re-serializing the parsed object."
            ].join(" "),
            options: [
              ["reject", "Refuse the delivery with provider.callback_raw_body_missing. Nothing unverified moves money."],
              ["accept", "Process the parsed body; #{header} is verified whenever the raw bytes are supplied. " \
                "The platform must authenticate the sender before calling the service."]
            ],
            default: parsed ? "accept" : "reject",
            assumption: Assumption.new(
              value: parsed ? "accept" : "reject",
              rationale: if parsed
                           "the target profile #{profile_id} states that the platform hands process_callback " \
                             "the already-parsed JSON body; #{header} is verified whenever the raw bytes are " \
                             "supplied, and a parsed delivery is processed as the platform's authenticated call"
                         else
                           "#{header} authenticates the raw request bytes, so a callback delivered without them " \
                             "cannot be verified and is refused rather than trusted"
                         end
            )
          )
        end

        # The target profile's word on what `process_callback` is handed; a
        # compilation without a profile keeps the conservative default.
        def parsed_json_delivery?
          envelope = Resolver.read(Resolver.read(compilation, :profile), :callback_envelope)
          Resolver.read(envelope, :delivery).to_s == "parsed_json"
        end

        def profile_id
          Resolver.read(Resolver.read(compilation, :profile), :id).to_s
        end

        def direction_questions
          operations.filter_map do |operation|
            record = direction_record(operation)
            next nil unless record

            id = Resolver.read(operation, :id).to_s
            direction = Resolver.read(operation, :direction).to_s
            evidence = Resolver.read(record, :evidence) || {}
            signals = Array(Resolver.read(evidence, :signals) || Resolver.read(evidence, :evidence)).map(&:to_s)
            score = Resolver.read(evidence, :score)

            Question.new(
              code: Resolver.read(record, :decision).to_s == "inferred" ? "DIR-INBOUND-001" : "DIR-AMBIGUOUS-001",
              subject: "direction.#{id}",
              pointer: operation_pointer(operation),
              prompt: "#{Resolver.read(operation, :method).to_s.upcase} #{Resolver.read(operation, :path)} was classified as #{direction} " \
                      "from indirect evidence#{signals.empty? ? '' : " (#{signals.join(', ')}; score #{score})"}. " \
                      "Does the provider call the platform on this endpoint, or does the platform call the provider?",
              options: [
                ["inbound", "The provider calls the platform. The operation is lowered to process_callback with signature verification."],
                ["outbound", "The platform calls the provider. The operation is lowered to an authenticated HTTP request."]
              ],
              default: direction.empty? ? "outbound" : direction
            )
          end
        end

        # A direction is worth asking about when it was not declared by an
        # OpenAPI webhooks/callbacks container: either the compiler inferred it,
        # or the endpoint carries inbound evidence that stopped just short of
        # flipping the classification.
        def direction_record(operation)
          Array(Resolver.read(operation, :provenance)).find do |record|
            next false unless Resolver.read(record, :rule).to_s.start_with?("DIR-")

            evidence = Resolver.read(record, :evidence) || {}
            Resolver.read(record, :decision).to_s == "inferred" ||
              Resolver.read(evidence, :score).to_i >= AMBIGUOUS_DIRECTION_SCORE
          end
        end

        # -------------------------------------------------------------- helpers

        # Whether leaving this question open keeps the integration from being
        # cleared. Derived from the severity the analyzer gave the finding
        # instead of a hard-coded list, because the same code can be advisory in
        # one specification and fatal in another: SEC-WEBHOOK-001 is a warning
        # when a verifiable scheme survives and an error when none does.
        def blocking?(code)
          diagnostics_with(code).any? { |diagnostic| Resolver.read(diagnostic, :severity).to_s == "error" }
        end

        def diagnostics_with(code)
          Array(Resolver.read(compilation, :diagnostics)).select { |diagnostic| Resolver.read(diagnostic, :code).to_s == code }
        end

        def operations
          Array(Resolver.read(compilation, :operations))
        end

        def mappings
          Resolver.read(compilation, :mappings) || {}
        end

        def money_mapping
          Resolver.read(mappings, :money) || {}
        end

        def webhook_mapping
          Resolver.read(mappings, :webhook) || {}
        end

        def status_mapping
          Resolver.read(mappings, :statuses) || Resolver.read(mappings, :status) || {}
        end

        def schemas
          Resolver.read(Resolver.read(compilation, :hir), :schemas) || {}
        end

        def env_prefix
          provider_name.gsub(/[^A-Za-z0-9]+/, "_").gsub(/\A_+|_+\z/, "").upcase
        end

        def operation_pointer(operation)
          Resolver.read(Resolver.read(operation, :source), :pointer).to_s
        end

        def status_value(value)
          case value
          when Hash then (Resolver.read(value, :label) || Resolver.read(value, :number)).to_s
          when nil then nil
          else value.to_s
          end.then { |text| text.to_s.empty? ? nil : text }
        end

        def mapped_statuses_sentence
          mapped = status_mapping.reject { |_source, target| target.to_s == "unresolved" }
          return "No other provider status is mapped either." if mapped.empty?

          "Already mapped: #{mapped.map { |source, target| "#{source}→#{target}" }.join(', ')}."
        end

        # Best effort location of the enum that declares an unmapped status.
        # Returns nil rather than a fabricated pointer.
        def status_pointer(value)
          components = schemas
          return nil unless components.is_a?(Hash)

          components.keys.map(&:to_s).sort.each do |name|
            pointer = find_status_property(
              components[name] || components[name.to_sym],
              value,
              "#/components/schemas/#{Source::JsonPointer.escape(name)}"
            )
            return pointer if pointer
          end
          nil
        end

        def find_status_property(schema, value, pointer, depth = 0)
          return nil unless schema.is_a?(Hash) && depth < 8

          properties = schema["properties"] || schema[:properties]
          if properties.is_a?(Hash)
            properties.keys.map(&:to_s).sort.each do |name|
              child = properties[name] || properties[name.to_sym]
              child_pointer = "#{pointer}/properties/#{Source::JsonPointer.escape(name)}"
              if name.match?(/\A(?:status|state)\z/i) && child.is_a?(Hash)
                enum = Array(child["enum"] || child[:enum]).map(&:to_s)
                return child_pointer if enum.include?(value.to_s)
              end
              found = find_status_property(child, value, child_pointer, depth + 1)
              return found if found
            end
          end

          %w[allOf oneOf anyOf].each do |key|
            Array(schema[key] || schema[key.to_sym]).each_with_index do |part, index|
              found = find_status_property(part, value, "#{pointer}/#{key}/#{index}", depth + 1)
              return found if found
            end
          end
          nil
        end

        def signature_header(operation)
          parameter = Array(Resolver.read(operation, :parameters)).find do |item|
            next false unless item.is_a?(Hash)

            [item["name"], item["description"]].compact.join(" ").match?(/signature|подпис/i)
          end
          parameter && parameter["name"].to_s
        end

        def signature_evidence(operation)
          parameter = Array(Resolver.read(operation, :parameters)).find do |item|
            item.is_a?(Hash) && [item["name"], item["description"]].compact.join(" ").match?(/signature|подпис/i)
          end
          [parameter && parameter["description"], Resolver.read(operation, :summary)].compact.join(" ").strip
        end

        # A keyed digest header carries the digest as text, and hexadecimal is
        # the only encoding a specification that names HMAC-SHA256 and nothing
        # else can be read as. Assumed, not invented: the value is reported,
        # written into the integration guide, and overridable per operation.
        # Nothing is assumed for an algorithm the specification never named.
        def hmac_digest_assumption(algorithm, evidence)
          return nil unless algorithm == "hmac-sha256"
          return nil unless signature_encoding_default(evidence) == "unresolved"

          Assumption.new(
            value: "hex_lower",
            rationale: "the specification names HMAC-SHA256 but no digest encoding; " \
              "a hexadecimal digest is the conventional encoding of a keyed-hash signature header"
          )
        end

        # The raw request bytes are the only material an HMAC header can carry
        # when the specification documents no freshness window: a signature over
        # a timestamp prefix cannot be verified without the timestamp, and the
        # provider would have had to document it.
        def hmac_material_assumption(algorithm, material_options)
          return nil unless algorithm == "hmac-sha256"
          return nil if material_options.any? { |option| option.first == "timestamp.raw_body" }

          Assumption.new(
            value: "raw_body",
            rationale: "the specification names HMAC-SHA256 and documents no signed timestamp or freshness window, " \
              "so the signed material is the exact raw request body"
          )
        end

        def signature_encoding_default(evidence)
          text = evidence.to_s
          return "base64url" if text.match?(/base64url|url-?safe base ?64/i)
          return "base64" if text.match?(/base ?64/i)
          return "hex_upper" if text.match?(/upper[- ]?case hex/i)
          return "hex_lower" if text.match?(/lower[- ]?case hex/i)

          "unresolved"
        end

        def truncate(text, limit = 180)
          value = text.to_s.gsub(/\s+/, " ").strip
          value.length > limit ? "#{value[0, limit]}…" : value
        end

        def provider_name
          Resolver.read(compilation, :provider_name).to_s
        end
      end
    end
  end
end
