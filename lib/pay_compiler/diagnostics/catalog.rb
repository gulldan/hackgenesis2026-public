# frozen_string_literal: true

module PayCompiler
  module Diagnostics
    module Catalog
      ENTRIES = {
        "SPEC-EXAMPLE-001" => {
          title: "Example violates its schema",
          explanation: "An OpenAPI example is executable contract evidence. The compiler validates it with the same constraints used for generated guards and reports disagreements instead of silently trusting either side.",
          remediation: "Fix the example/schema mismatch or record an explicit decision before strict compilation. Generated error handling always keeps an unknown-code fallback."
        },
        "SPEC-PATTERN-001" => {
          title: "Schema pattern cannot be executed safely",
          explanation: "OpenAPI patterns use the ECMA-262 dialect, while the Ruby backend executes Ruby regular expressions. This pattern is invalid in Ruby or uses syntax whose meaning is ambiguous across the two dialects, so it cannot safely become a request guard.",
          remediation: "Rewrite the pattern using the portable JSON Schema subset. Escape literal hyphens or place them first or last in a character class. Compilation will not publish an integration while the constraint cannot be enforced."
        },
        "SPEC-NOREQ-001" => {
          title: "Response object has no required fields",
          explanation: "The provider may legally omit every property in this response according to the specification, so generated extraction must be fail-safe.",
          remediation: "Mark stable response fields as required upstream, or accept guarded extraction in the generated service."
        },
        "SPEC-OPID-001" => {
          title: "Operation has no operationId",
          explanation: "A stable generated name cannot be derived explicitly. PayCompiler creates a deterministic method/path based identifier and marks it inferred.",
          remediation: "Add operationId to the source specification."
        },
        "WIRE-MEDIA-TYPE-001" => {
          title: "Selected operation uses an unsupported wire media type",
          explanation: "The generated service serializes request bodies as JSON or application/x-www-form-urlencoded and parses provider responses as JSON. A selected operation that only declares multipart, XML, binary, or an unspecified representation - or a form-encoded response - would produce code that does not implement its contract.",
          remediation: "Declare application/json or a structured +json media type (request bodies may also be application/x-www-form-urlencoded), or add and verify an explicit transport implementation before generating this integration."
        },
        "WIRE-PARAM-UNBOUND-001" => {
          title: "Required wire parameter has no target binding",
          explanation: "The selected operation requires a path, query, header, or cookie value that neither the target payment contract nor the compiled authentication, idempotency, or request-signature plan supplies.",
          remediation: "Answer the field_source question in decisions.lock.yml: `field.source.<query|header|path>.<name>` with value `configuration` makes the generated service read the value from <PROVIDER>_<NAME> and send it in that wire location. Per-operation data with no target field stays blocked instead of issuing a request that the provider must reject or route incorrectly."
        },
        "WIRE-STATUS-RANGE-001" => {
          title: "Response status range has no exact runtime dispatch",
          explanation: "OpenAPI response keys such as 2XX match a class of HTTP statuses, while the generated runtime dispatches by exact status code. Treating the range as a literal key would send valid provider responses to the fallback branch.",
          remediation: "Declare the exact response status codes, or implement status-range dispatch throughout inference, lowering, runtime, and conformance before generating."
        },
        "WIRE-SERVER-SCOPE-001" => {
          title: "Selected operations have no common effective server",
          explanation: "OpenAPI operation and path-item server arrays override the root array, but the generated service has one provider base URL. The compiler expands declared server-variable defaults/enums and requires a common absolute HTTPS server whose scheme, host, and effective port form an unambiguous origin. Relative/default servers and malformed authorities do not prove a production destination.",
          remediation: "Expose one common absolute HTTPS server URL/template for every selected outbound operation, including bounded server-variable values, or add and verify operation-specific base URL support before generating."
        },
        "DIR-INBOUND-001" => {
          title: "Operation classified as inbound",
          explanation: "The operation is represented under paths but webhook/callback evidence says the provider calls the platform. It is lowered to process_callback rather than an outbound HTTP call.",
          remediation: "Confirm the direction in decisions.lock.yml when the evidence is ambiguous."
        },
        "MONEY-UNIT-001" => {
          title: "Money unit conversion inferred",
          explanation: "The provider and platform contracts use different representations or scales. The unit was read off the amount field itself: its own description, or a structural constraint such as a fractional pattern or a step smaller than one unit. The compiler inserts an explicit typed scale instruction and folds validation thresholds back to platform units.",
          remediation: "Confirm currency, unit and rounding policy if the source does not state them explicitly."
        },
        "MONEY-UNIT-UNRESOLVED" => {
          title: "Money unit is unresolved",
          explanation: "The amount field does not state whether it carries major or minor units, and integer and decimal amounts are unsafe to transform without that. The compiler also reads the enclosing schema, the operation, its tags, vendor extensions and the API description; when one of those states a unit, the reading is recorded as an assumption on the amount_unit axis instead of blocking, and reported as DECISION-ASSUMED-001. Evidence naming both units, and the stronger case where no operation declares an amount at all, resolve nothing: the lowered program then contains no money conversion and the generated integration moves no money.",
          remediation: "Add a unit description or record the amount_unit decision. Strict compilation refuses to guess, and any recorded answer replaces an assumption."
        },
        "MONEY-CURRENCY-INVALID" => {
          title: "Provider currency declaration is invalid",
          explanation: "Currency enum and const values are case-sensitive provider wire contracts. Silently uppercasing, dropping or accepting an unregistered value would either change that contract or turn a restrictive declaration into an unrestricted one.",
          remediation: "Declare exact registered uppercase currency codes, or add the provider-specific currency and reviewed minor-unit exponent before compiling."
        },
        "ERROR-CODE-001" => {
          title: "Provider error code read by keyword",
          explanation: "The declared error vocabulary names failures the specification never maps onto platform actions. Each code is read by keyword - amount limit, rate limit, insufficient funds, authorization, conflict, internal, validation - onto the action it most plausibly names. The amount limit is the one reading the platform contract fixes; the rest are best-effort and only a fallback behind the per-operation HTTP tables.",
          remediation: "Check the error table in INTEGRATION.md against the provider's documentation and correct a code that names something else in the generated ERROR_MAP. A rejection callback hands the provider's own code to the platform unchanged, so the table never hides the original reason."
        },
        "IDEMP-001" => {
          title: "Idempotency is optional or missing",
          explanation: "A retryable money-changing request needs a stable idempotency key. A random key per retry defeats idempotency.",
          remediation: "The generated integration derives a stable key from the platform operation id; confirm that the provider accepts it."
        },
        "SEC-WEBHOOK-001" => {
          title: "Webhook signature requires raw body",
          explanation: "HMAC/JWS verification generally covers the original request bytes. Re-serialized JSON is not equivalent and can invalidate or weaken verification.",
          remediation: "Pass the raw body and signature headers to process_callback and configure the callback secret/public key via ENV."
        },
        "SEC-CALLBACK-ENVELOPE-001" => {
          title: "Callback delivered without the bytes its signature covers",
          explanation: "The platform hands process_callback an already-parsed body. A signature over raw bytes cannot be recomputed from it, so the service either refuses the delivery or processes it unverified.",
          remediation: "Have the platform pass the raw body and headers, or record webhook.unverified_callback.<operation> deliberately."
        },
        "TYPE-DISCRIM-001" => {
          title: "Discriminated union reconstructed",
          explanation: "The schema exposes a tag enum and conditionally described sibling fields but omits oneOf/discriminator. The inferred union remains visible and auditable.",
          remediation: "Prefer an explicit oneOf plus discriminator in the provider specification."
        },
        "STATUS-UNMAPPED-001" => {
          title: "Provider status is not mapped",
          explanation: "Provider and platform status vocabularies are distinct nominal types, and the shared dictionary of provider status words - case, separators and camelCase folded away - does not recognise this one. The compiler does not invent a reading for it: it asks. Refund, chargeback, reversal, `authorized`, `booked`, `blocked` and `closed` are deliberately absent from the dictionary, because each names a different lifecycle or a hold whose ending the specification does not state, and guessing them would decide whether a merchant was paid.",
          remediation: "Answer the status_mapping axis in decisions.lock.yml. Left unanswered the compiler assumes `in_progress` and says so as DECISION-ASSUMED-001: polling continues, no money is released, and a recorded answer replaces the assumption. One answer settles every spelling of the same status."
        },
        "STATUS-VOCAB-OPEN-001" => {
          title: "Consumed provider status has an open vocabulary",
          explanation: "The generated integration branches on this status/state field, but its schema does not bound the possible provider values with an enum, const, or another finite constraint. Reported as an error when the document shows nothing to read: an empty status map would reject undocumented states only after a live payment reaches the adapter. Reported as information when the vocabulary could be read from the document anyway - an `x-enum*` extension, an `example`/`examples`, or a `Possible values: …` list in the description. That reading is evidence, not a contract, so the values are mapped like any other status while the generated unknown-status branch stays in place.",
          remediation: "Declare the complete provider status vocabulary on the consumed field. For an event-only callback, declare a closed event enum/const whose suffixes map explicitly to provider statuses. Where the values were recovered, check `recovered_vocabulary` in the diagnostic details against the provider's documentation."
        },
        "STATUS-PATH-MISSING-001" => {
          title: "Consumed provider status is missing from a success response",
          explanation: "The lowered response contract consumes one status/state path, but at least one declared successful response does not contain it. The generated integration cannot safely mix extracted status with an implicit default.",
          remediation: "Declare the same status/state path on every successful response, or omit status from every create response so HTTP success conservatively yields in_progress. Status polling responses must always declare a status path."
        },
        "CREATE-PROVIDER-ID-MISSING-001" => {
          title: "Create response has no provider operation id",
          explanation: "Provider::BaseService#create_request must return the provider operation id that later polling, reconciliation, and callbacks correlate. No identifier can be invented safely when successful response schemas do not expose one common path.",
          remediation: "Declare the provider operation id at the same path in every successful and idempotent-success create response."
        },
        "CREATE-PLATFORM-ID-MISSING-001" => {
          title: "Idempotent create replay has no platform operation id",
          explanation: "A create response compiled as idempotent_success can return an existing provider operation. Without one common echoed platform identifier, the adapter cannot prove that this provider operation belongs to the create request being replayed.",
          remediation: "Echo the original external or platform operation id at the same path in the ordinary create response and the idempotent replay response."
        },
        "MIR-RESPONSE-ID-TYPE-001" => {
          title: "Response identifier has an unsupported JSON type",
          explanation: "Provider and platform correlation identifiers must preserve their declared JSON scalar type. Only string identifiers, and integers explicitly declared by the response schema, are accepted.",
          remediation: "Declare the identifier as type string or integer consistently across every successful response; do not use boolean, number, object, array, or mixed identifier types."
        },
        "STATUS-ASYM-001" => {
          title: "Webhook events and statuses are asymmetric",
          explanation: "The status vocabulary contains states for which no corresponding event is declared, or vice versa. Polling and callbacks may observe different transitions.",
          remediation: "Confirm whether missing events are intentional and keep fetch_status enabled as reconciliation."
        },
        "FLOW-MULTISTEP-001" => {
          title: "Multi-step money flow requires an explicit target decision",
          explanation: "The provider requires a follow-up confirm/capture/commit operation after creation, but the four-method target contract does not say where that step belongs.",
          remediation: "Declare an executable create-to-follow-up relation in the provider specification or target profile, including the response identifier and required request fields."
        },
        "CORR-001" => {
          title: "Callback correlation key inferred",
          explanation: "The platform id is optional in callbacks, so correlation must use the provider operation id captured from create_request.",
          remediation: "Persist provider_operation_id and make callback handling idempotent."
        },
        "TEST-DERIVED-001" => {
          title: "Generated example derived from a MIR node",
          explanation: "The generated suite covers lowered switch targets, guards, money conversions, status mappings and signature checks. Combinations made unreachable by another guard are asserted as explicit failures.",
          remediation: "None. Add a lowering rule if a behaviour deserves an example and does not have a MIR node."
        },
        "SPEC-CONSTRAINT-001" => {
          title: "Schema constraint compiled into a precondition",
          explanation: "maxLength, pattern, enum and minimum from the provider request schema are lowered into check_conditions so the platform rejects an invalid payout before it reaches the provider. Numeric thresholds are translated through the money unit conversion first.",
          remediation: "None. Tighten or relax the constraint in the source specification."
        },
        "STATUS-MAP-001" => {
          title: "Provider status mapped to the platform vocabulary",
          explanation: "Provider and platform status vocabularies are distinct nominal types; this pair was resolved explicitly and the conversion is recorded in the mapping table.",
          remediation: "None. Unresolved pairs are reported as STATUS-UNMAPPED-001 instead."
        },
        "STATUS-MONOTONIC-001" => {
          title: "Final status must not be reverted",
          explanation: "A callback that arrives late or out of order must not move an approved or rejected operation back to a non-final state. Provider delivery is at-least-once and unordered.",
          remediation: "Keep the monotonicity guard in process_callback; it is generated from the target profile status classification."
        },
        "OPENAPI-WEBHOOK" => {
          title: "Inbound operation declared as an OpenAPI webhook",
          explanation: "The specification uses the OpenAPI 3.1 top-level webhooks section or a 3.0 callbacks object, which states the direction explicitly rather than leaving it to be inferred from a path.",
          remediation: "None. This is the unambiguous way to declare an inbound notification."
        },
        "SPEC-NOAMOUNT-001" => {
          title: "Successful response declares no amount field",
          explanation: "The provider response carries no locatable amount, so the generated service cannot convert a returned amount back into platform units for this operation.",
          remediation: "Confirm the response field name, or accept that the amount is reconciled by fetch_status instead."
        },
        "DECISION-REQUIRED-001" => {
          title: "An open decision has no recorded answer",
          explanation: "The specification does not determine this value and decisions.lock.yml does not record a human answer. The compiler asks once rather than guessing; until the answer exists the integration is incomplete by construction.",
          remediation: "Run `paycompiler resolve --lock decisions.lock.yml`, or add the answer by hand. The diagnostic details carry the question id, its options and the conservative default."
        },
        "DECISION-STALE-001" => {
          title: "Recorded answer was given for another specification",
          explanation: "The answer records the specification digest it was given for and that digest no longer matches. A decision about money, status finality or signature verification is only valid for the contract it was read against, so the answer is reported instead of applied.",
          remediation: "Re-run resolve to confirm or change the answer; the previous value is kept in the lock for review."
        },
        "DECISION-ORPHAN-001" => {
          title: "Recorded answer matches no current question",
          explanation: "The lock contains an answer whose question the compiler no longer asks, usually because the provider removed the ambiguity. It is inert, not harmful.",
          remediation: "Delete the entry from decisions.lock.yml once the removal is intentional."
        },
        "DECISION-APPLIED-001" => {
          title: "Decision applied from the lock",
          explanation: "A value the specification does not state was taken from decisions.lock.yml. Recording it here keeps the generated integration reproducible: the same specification plus the same lock always produces the same artifacts.",
          remediation: "None. Change the answer in the lock if the provider contract changes."
        },
        "DECISION-LOCK-PROVIDER-001" => {
          title: "Decision lock belongs to another provider",
          explanation: "A lock is part of the compiler input and is valid only for the provider whose decisions it records. Applying it to another provider could silently select unrelated money, status or authentication semantics.",
          remediation: "Use that provider's lock file, or run resolve to create one for this provider."
        },
        "DECISION-LOCK-DIGEST-001" => {
          title: "Decision lock does not match the specification",
          explanation: "The lock records the SHA-256 of the specification reviewed by a human. The current bytes have another digest, so none of those decisions can be trusted for this build.",
          remediation: "Review the changed specification and re-run resolve. Do not edit the recorded digest without reviewing the semantic change."
        },
        "DECISION-UNSUPPORTED-001" => {
          title: "Recorded decision has no lowering",
          explanation: "The answer is syntactically valid, but the selected target behaviour cannot yet be represented by the compiler's intermediate representation. Recording an answer must never pretend that unimplemented behaviour exists.",
          remediation: "Implement and verify the corresponding lowering before publishing the integration, or leave the decision unresolved."
        },
        "COMPILE-SAFETY-001" => {
          title: "Payment safety audit rejected the integration",
          explanation: "At least one safety rule found a live path that could duplicate, misprice, misauthenticate or incorrectly transition a payment. Reports remain inspectable, but generated artifacts are not publishable.",
          remediation: "Fix every failing safety rule and compile again. Warnings are listed separately for explicit review."
        },
        "COMPILE-SAFETY-REVIEW-001" => {
          title: "Strict compilation requires safety review",
          explanation: "No safety rule failed, but at least one rule still has residual risk requiring a human decision. Strict mode does not convert that uncertainty into an executable integration.",
          remediation: "Resolve or eliminate every warning, then compile in strict mode again."
        },
        "DIR-AMBIGUOUS-001" => {
          title: "Operation direction is ambiguous",
          explanation: "The endpoint carries inbound evidence that stayed below the classification threshold, so it was lowered as an outbound call while still looking like a callback. Direction decides whether the platform signs a request or verifies one.",
          remediation: "Confirm the direction in decisions.lock.yml, or declare the endpoint under an OpenAPI webhooks/callbacks container."
        },
        "PAY-IDEMP-001" => {
          title: "Idempotency on money-moving requests",
          explanation: "A retried create without a stable key is a second payment. The rule checks that the provider accepts an idempotency key, that it is mandatory, and that the lowered program derives it from the platform operation id rather than from a random source.",
          remediation: "Make the key mandatory in the provider contract and keep the deterministic derivation. Treat a timeout as an unknown outcome and reconcile through the status endpoint before retrying."
        },
        "PAY-FINAL-001" => {
          title: "Final state rollback",
          explanation: "Providers re-deliver notifications and do not guarantee order. Without a terminal-state latch, a late non-final callback reopens an operation the platform has already approved or rejected.",
          remediation: "Load the operation's current status before applying a transition and drop any message whose mapped status is non-final once the operation is final."
        },
        "PAY-SIGN-001" => {
          title: "Unsigned callback acceptance",
          explanation: "A payout webhook is an unauthenticated public endpoint that approves payments. Verification must carry the crypto effect, run before any body field is read, and be fail-closed.",
          remediation: "Verify the raw request bytes with the algorithm the provider documents, before parsing. A boolean result nobody inspects is equivalent to no verification."
        },
        "PAY-REPLAY-001" => {
          title: "Callback replay protection",
          explanation: "A valid signature proves authorship, not freshness. Without a signed timestamp with an enforced window, or a stored notification id, a captured notification stays valid forever.",
          remediation: "Enforce the provider's acceptance window on the signed timestamp, or deduplicate on a unique notification id, and compare digests in constant time."
        },
        "PAY-MONEY-001" => {
          title: "Money unit conversion",
          explanation: "The conversion must be explicit, free of binary floating point, must declare its rounding wherever precision is lost, and must be invertible so provider amounts can be reconciled. A runtime exponent must have its source bound by the target profile.",
          remediation: "Record currency, unit and rounding explicitly, bind any runtime exponent, and lower an inverse conversion for amounts returned by the provider."
        },
        "PAY-EVENT-001" => {
          title: "Event and status agreement in callbacks",
          explanation: "A notification carrying both an event and a status carries two descriptions of one fact, and nothing forces them to agree. Whichever field the handler reads decides whether the merchant is paid.",
          remediation: "Treat the status as authoritative and reject a notification whose event disagrees with it. Keep fetch_status as the reconciliation path for states that have no event."
        },
        "PAY-RETRY-001" => {
          title: "Retry classification and backoff",
          explanation: "Retrying a 422 is pointless; blindly retrying a 500 is unsafe because the payment may already exist. A server failure must remain an unknown outcome until the original request is reconciled.",
          remediation: "Give transport, rate-limit and validation failures distinct actions, and honour the published Retry-After or X-RateLimit-Reset instead of guessing an interval."
        },
        "PAY-ERRMAP-001" => {
          title: "Provider error vocabulary coverage",
          explanation: "An error code enum is a wish, not a contract: providers ship new codes without a version bump, and their own examples routinely return codes the enum never declared.",
          remediation: "Keep an unknown-code fallback that degrades to a generic provider error, and map operationally meaningful codes explicitly."
        },
        "DRIFT-SURFACE-001" => {
          title: "Provider operation surface changed",
          explanation: "An operation was added, removed, moved to a different route, or now plays a different part in the flow.",
          remediation: "Re-map the affected contract method before upgrading, or pin the previous provider version."
        },
        "DRIFT-STATUS-001" => {
          title: "Provider status vocabulary changed",
          explanation: "Provider and platform status vocabularies are distinct nominal types. A new provider status with no platform meaning compiles to unresolved and stops the operation instead of guessing.",
          remediation: "Decide whether the new status is non-final, a success or a failure and record it in decisions.lock.yml before upgrading. Keep retired mappings for in-flight operations."
        },
        "DRIFT-CONTRACT-001" => {
          title: "Request contract tightened",
          explanation: "A field or parameter became mandatory, or a new mandatory one appeared. Requests the platform builds today are rejected after the upgrade.",
          remediation: "Source the value and guard it in check_conditions so a missing value fails before the money moves. A key that becomes mandatory is a hardening change when the integration already sends it."
        },
        "DRIFT-LIMIT-001" => {
          title: "Numeric limit changed",
          explanation: "A threshold or constraint moved. Money limits are compared in platform units, so a change reads as '1000 RUB -> 2500 RUB' rather than as the provider's minor-unit integers.",
          remediation: "Re-compile so the guard rejects out-of-range operations in platform units, and decide what happens to operations queued between the old and the new limit."
        },
        "DRIFT-MONEY-001" => {
          title: "Money representation changed",
          explanation: "Scale, representation or currency changed, so the number the provider expects is no longer the same number for the same amount.",
          remediation: "Re-compile: a stale build under- or over-pays by the ratio of the two scales."
        },
        "DRIFT-AUTH-001" => {
          title: "Authentication scheme changed",
          explanation: "The credential's type, location or header changed.",
          remediation: "Provision the new secret as an environment variable and re-compile before the old scheme is switched off; the two are rarely accepted at the same time."
        },
        "DRIFT-SIGN-001" => {
          title: "Callback contract changed",
          explanation: "The callback surface, its signature scheme, or its correlation key changed.",
          remediation: "Support both schemes, switch the provider over, then retire the old one. A single-step switch drops every notification in the gap."
        },
        "DRIFT-ENUM-001" => {
          title: "Value vocabulary changed",
          explanation: "An enum gained or lost values. Removals break requests; additions must be tolerated by the unknown-value fallback wherever the field appears in a response.",
          remediation: "Stop sending removed values, and keep the fallback for added ones."
        },
        "CONF-STATE-001" => {
          title: "Provider state machine order inferred",
          explanation: "The specification declares a status enum but not the order of transitions. The conformance provider orders non-final states by a naming lexicon and appends the mapped success state.",
          remediation: "Confirm the emitted STATE_SEQUENCE in conformance/mock_provider.rb, or declare the transition order in decisions.lock.yml."
        },
        "CONF-ERROR-001" => {
          title: "Provider error envelope shape inferred",
          explanation: "The code, message and status positions inside the error body are located by property name, because the specification does not mark which field carries the machine-readable code. Declared examples win over synthesized ones so an error vocabulary is never invented.",
          remediation: "Add an example to every non-2xx response, or confirm the error paths in the generated conformance provider."
        },
        "CONF-REPLAY-001" => {
          title: "Idempotent replay code inferred",
          explanation: "A 409 response whose body is the created resource is treated as a successful replay rather than an error, so a retried create_request is not double-charged. Without an idempotency header the provider cannot detect the replay at all.",
          remediation: "Confirm that the provider replays on the declared idempotency header, and keep the key derived from the platform operation id."
        },
        "CONF-CALLBACK-001" => {
          title: "Callback signing scheme is not exercised end to end",
          explanation: "The conformance provider can only sign notifications when the specification resolves the algorithm to HMAC-SHA256. For JWS or unresolved schemes the webhook is delivered unsigned and process_callback is not driven, so the signature path stays unverified.",
          remediation: "Supply the signing scheme and key material for the provider, or accept that the callback branch is covered by unit tests only."
        },
        "MONEY-FORMAT-001" => {
          title: "Encoded amount cannot satisfy the provider's declared format",
          explanation: "The compiled money representation produces a value the provider's own pattern or type rejects, for example a decimal-string scale emitting \"150.0\" against a two-decimal pattern. The conformance run surfaces this as a real HTTP 422 from the provider.",
          remediation: "Fold the amount field's pattern and format into the money representation, or record an explicit formatting decision before strict compilation."
        },
        "MONEY-FORMAT-UNRESOLVED" => {
          title: "Decimal amount has no fixed width",
          explanation: "The provider carries the amount as a decimal string but its contract does not state how many decimal places that string has: the pattern gives a range rather than a width, and there is no multipleOf. A representation without a width is half an answer, because \"150.0\" and \"150.00\" are the same number and different strings, and the provider validates the string.",
          remediation: "Pin the width in the source pattern rather than a range, or declare multipleOf. Until then release is blocked and the encoder refuses to invent a width from the currency exponent."
        },
        "MONEY-EXPONENT-CONTESTED-001" => {
          title: "Currency exponent the industry does not agree on",
          explanation: "The specification names a currency whose minor-unit exponent ISO 4217 does not settle on its own: payment APIs document it with a different number of decimals, and the readings are a hundredfold apart on every transfer. Nothing in the document says which one this API follows, and the name typed after --provider is not evidence about the API. So the compiler binds no exponent: the currency stays out of the emitted table and the generated service refuses amounts in it.",
          remediation: "Answer the `currency_exponent` question in decisions.lock.yml against the provider's own published currency table. The answer is hashed against the specification and re-asked when its bytes change."
        },
        "MONEY-EXPONENT-UNRESOLVED" => {
          title: "Money object declares no compile-time exponent",
          explanation: "The provider carries money as a value/currency/exponent object, so the scale is chosen at runtime. The exponent property declares no const, normative default or single admissible value, so the compiler must bind it to the operation currency instead of guessing.",
          remediation: "Bind the exponent to the required runtime currency through the reviewed registry, or have the provider declare a normative default. Examples are not runtime contracts; the generated service raises rather than sending an amount whose scale nobody chose."
        },
        "FIELD-UNMAPPED-001" => {
          title: "Provider request field has no resolved platform source",
          explanation: "Lowering could not name a platform value for this request field and left a placeholder in the request object. An unresolved decision is not a field: emitting it as a rule with an invented source path produces code that silently sends nothing while claiming to send something.",
          remediation: "Record the source in decisions.lock.yml, or confirm that the provider treats the field as optional. The generated service documents the omission above FIELD_MAPPINGS."
        },
        "ROLE-ASSIGNED-001" => {
          title: "Contract role bound to an operation",
          explanation: "A role of the four-method target contract was awarded to the operation whose accumulated evidence — HTTP method, path shape, operationId and tag lexicon, request money and recipient fields, response resource shape, success code and the presence of a paired reader — outweighed every other candidate in the document. The score, the individual signals and the runners-up are recorded so the choice can be re-derived instead of trusted.",
          remediation: "Compare the runners-up in the diagnostic details against the specification. If the wrong operation won, the missing evidence is usually an absent operationId, an untyped request body or a response that declares no identifier."
        },
        "ROLE-UNRESOLVED-001" => {
          title: "No single operation can be justified for a contract role",
          explanation: "No operation was bound because every candidate stayed below the role threshold, or because a create-less specification exposes strong status readers for several independent resources and gives no lifecycle anchor for choosing one. A payment specification can legitimately lack a creation or one global status poll. Guessing here would point create_request or fetch_status at an endpoint that does something else with real money.",
          remediation: "Confirm that the specification really has no such operation. Where candidates exist but none clears the threshold, the diagnostic names them and the `contract_role` question in decisions.lock.yml binds the one you intend. If evidence is missing, add the amount and recipient fields to the request body, a 201 or 202 success code, or an identifier and status in the response. If several resource readers are valid, split the source specification by lifecycle or explicitly select the intended target contract. Otherwise accept the generated not_implemented result for that procedure."
        },
        "ROLE-AMBIGUOUS-001" => {
          title: "Two operations contest the same contract role",
          explanation: "The winner and the runner-up scored within a narrow margin. A thin lead is retained for review; an exact tie blocks release because document order is not payment semantics. Both operations look equally like the one that moves money.",
          remediation: "Answer the `contract_role` question in decisions.lock.yml: it lists every contesting operation with its method and path, and the recorded answer binds that endpoint and demotes the losers before lowering. The compiler assumes nothing on this axis - picking the wrong money-moving endpoint is exactly what must never be guessed - so an unanswered tie keeps blocking the release. Making the intended operation unambiguous in the provider specification also works; path order never does, since a specification update can silently change it."
        },
        "MONEY-OBJECT-001" => {
          title: "Money object recognised",
          explanation: "The provider carries the amount as an object with its own currency, and optionally its own exponent. The compiler records the provider's field names, the amount's internal encoding and the exponent and currency sources on the lowered instruction, so the backend builds the object without re-reading the schema.",
          remediation: "Confirm the recognised field roles and the amount encoding if the provider's wording is ambiguous; nothing is required when they match the provider's documentation."
        },
        "MONEY-OBJECT-UNRESOLVED" => {
          title: "Money object amount states no unit",
          explanation: "The object was recognised by its value and currency roles, but the amount member declares neither major/minor vocabulary nor a fixed decimal width, so the compiler cannot say what number to write into it.",
          remediation: "Add a unit description, a fixed pattern or multipleOf to the amount member, or record an explicit decision. Strict compilation refuses to guess from an example."
        },
        "MIR-MONEY-001" => {
          title: "Money instruction does not fully determine the wire encoding",
          explanation: "A lowered money conversion must state everything the backend needs: the width of a decimal string, and the exponent source of a scaled money object. A gap here means the generated service would have to invent a value at run time.",
          remediation: "Resolve the underlying MONEY-FORMAT-UNRESOLVED or MONEY-EXPONENT-UNRESOLVED finding; the generated service raises rather than sending an amount it cannot justify."
        },
        "CONFORMANCE-SEEDED-001" => {
          title: "Conformance run drove a seeded resource",
          explanation: "No operation was bound to role=create, so the generated run could not create the resource it exercises. It seeded one directly into the mock's store, rendered from the same response schema fetch_status reads back, and drove every scenario the integration does implement from there. The run is evidence about fetch_status, process_callback and the status mapping only; it says nothing about create_request.",
          remediation: "Nothing to fix if the specification genuinely has no creation, such as a capture and refund API or a webhook-only API. If it should have one, read ROLE-UNRESOLVED-001 for the candidate that fell short."
        },
        "CONFORMANCE-NOSCENARIO-001" => {
          title: "Conformance run had nothing to exercise",
          explanation: "Neither a create nor anything a seeded resource could be observed through was bound: either the provider maps no status onto the platform vocabulary, or there is no status route to read a seeded resource back and no callback to deliver one. The run prints the reason and reports zero checks rather than inventing a scenario.",
          remediation: "Check ROLE-UNRESOLVED-001 and STATUS-UNMAPPED-001 first; a missing status vocabulary is usually an undeclared response enum."
        },
        "FIELD-REQUIRED-UNMAPPED-001" => {
          title: "Required provider request field has no platform source",
          explanation: "Stronger than FIELD-UNMAPPED-001: the provider declares this request field required, and no compiled field mapping targets it. The generated request therefore cannot be accepted by the provider at all, and every check behind it fails for this one reason.",
          remediation: "Answer the field_source question in decisions.lock.yml: `configuration` makes the generated service read the value from <PROVIDER>_<FIELD> as an account-level constant. Per-operation data with no platform field stays blocked."
        },
        "FIELD-COMPOSITION-001" => {
          title: "Request field composition cannot be resolved safely",
          explanation: "The create request uses a cyclic schema composition, so the compiler cannot prove that it discovered every provider field and requirement.",
          remediation: "Break the top-level allOf/oneOf/anyOf cycle or replace it with a finite request envelope before generating an integration."
        },
        "AUTH-SCHEME-001" => {
          title: "Authorization scheme recognized",
          explanation: "The compiler resolved a security scheme of the selected requirement to a concrete credential: where it travels, what shape it has and what the deployment must provision. A requirement is a conjunction, so one operation can produce several of these.",
          remediation: "None. Check the variable names in INTEGRATION.md against what the provider issued."
        },
        "AUTH-ALTERNATIVE-001" => {
          title: "Security requirement chosen among alternatives",
          explanation: "OpenAPI security is a list of alternatives and only one of them is ever sent, so the compiler must pick one. The order is total and stated: fewest schemes it cannot lower, then how the credential travels (a header before a cookie before a query string, because proxies log query strings), then fewest credentials to provision, then declaration order.",
          remediation: "If the provider expects a different alternative, record the choice in decisions.lock.yml; the rejected alternatives are listed in the diagnostic details and in INTEGRATION.md."
        },
        "AUTH-OIDC-001" => {
          title: "OpenID Connect requires a manual step",
          explanation: "An openIdConnect scheme names a discovery document instead of a token endpoint. This compiler does not fetch it, so the grant cannot be lowered and the token has to be obtained out of band.",
          remediation: "Fetch the discovery document, obtain a token with the flow it advertises, and provision it as the access token variable. Prefer a clientCredentials alternative if the provider offers one."
        },
        "AUTH-UNSUPPORTED-001" => {
          title: "Security scheme has no lowering",
          explanation: "The scheme is a mechanism this compiler cannot produce a credential for: a proprietary HTTP authentication scheme, or http digest. Sending nothing is stated rather than silently assumed.",
          remediation: "Implement the scheme by hand in a subclass of the generated service, or point the integration at an alternative requirement the compiler can lower."
        },
        "AUTH-UNDECLARED-001" => {
          title: "Security requirement names an undeclared scheme",
          explanation: "The requirement references a scheme that appears in no securitySchemes declaration. Nothing can be provisioned for it, so the generated service sends no credential and the provider will answer 401.",
          remediation: "Fix the specification, or record which declared scheme was meant. The diagnostic is an error when the undeclared scheme is in the requirement the integration was compiled against, and a warning when it is only in a rejected alternative."
        },
        "AUTH-OAUTH-CLIENT-001" => {
          title: "OAuth token endpoint authentication is unresolved",
          explanation: "A client-credentials grant must state or unambiguously imply how the client secret reaches the token endpoint. Guessing between HTTP Basic and request-body credentials can either leak the secret or make every token request fail.",
          remediation: "Declare client_secret_basic or client_secret_post in the provider contract, and remove conflicting token request/security declarations."
        },
        "AUTH-OAUTH-SCOPE-001" => {
          title: "Required OAuth scope is not advertised",
          explanation: "The operation's Security Requirement Object asks for a scope the selected clientCredentials flow does not publish. Requesting extra advertised scopes instead would violate least privilege and still would not satisfy this operation.",
          remediation: "Correct the operation's required scopes or the flow's advertised scope map, then compile again."
        },
        "AUTH-WIRE-COLLISION-001" => {
          title: "Credentials collide on the wire",
          explanation: "Two schemes in one conjunctive security requirement write the same HTTP field. One value would overwrite the other, so the request cannot satisfy the requirement as declared.",
          remediation: "Give the credentials distinct header, cookie, or query names, or use a valid alternative security requirement."
        },
        "AUTH-SIGNATURE-CONFLICT-001" => {
          title: "Outbound request signatures are incompatible",
          explanation: "The generated service has one compiled request-signing contract, but outbound operations declare different signature headers or algorithms. Reusing either contract for the other operation would send an invalid or misleading credential.",
          remediation: "Make the provider operations use one signing contract, or add operation-specific signing plans before publishing the integration."
        },
        "AUTH-INBOUND-UNSUPPORTED-001" => {
          title: "Inbound authentication has no complete callback lowering",
          explanation: "An inbound OpenAPI Security Requirement Object is a conjunction: every named scheme must pass, and the array of them is a disjunction the sender chooses from. The generated callback verifies HTTP basic, HTTP bearer and apiKey header credentials against configuration in constant time, plus at most one signature header, all in one conjunction. What it still cannot execute is a credential it would have to obtain or negotiate rather than compare: OAuth2 and OpenID Connect need token introspection the handler cannot perform on an inbound request, mutual TLS lives below the callback envelope the platform hands over, HTTP digest needs a challenge the handler never issued, and an apiKey in a query string or cookie is not the header the runtime reads. A requirement naming a scheme the document does not declare is equally unusable. Two alternatives that lower to different credential sets are refused as well: enforcing both would turn the specification's OR into an AND and reject deliveries the provider is entitled to send.",
          remediation: "Restate the inbound requirement using basic, bearer or apiKey header credentials plus at most one signature scheme, or implement the named scheme end to end - inference, lowering, runtime verification and conformance - before generating. Nothing is dropped silently: half of an AND requirement is not authentication."
        },
        "SEC-WEBHOOK-FRESHNESS-UNSUPPORTED-001" => {
          title: "JWS freshness requirement has no runtime enforcement",
          explanation: "The generated RS256 JWS verifier validates the signature over the request body, but it does not extract and validate a signed timestamp. Carrying a tolerance value into MIR would falsely claim replay freshness enforcement.",
          remediation: "Define the exact protected timestamp claim and acceptance-window semantics and implement them in the JWS verifier, or remove the unsupported freshness claim and rely on durable delivery deduplication."
        },
        "SPEC-SHAPE-001" => {
          title: "Specification node has the wrong shape",
          explanation: "OpenAPI states that properties, a media type map and a response are objects, but nothing enforces it and the compiler is handed whatever the file contains. A node of an unexpected shape cannot be analysed: the compiler reports it here, reads it as the empty value of the shape it expected, and continues with every other branch. Whatever this node declared, a field, a status value or a constraint, is absent from the generated integration.",
          remediation: "Correct the node at the pointer to the shape named in the details. Until then, treat the generated integration as not covering that part of the contract."
        },
        "SPEC-SYNTAX-002" => {
          title: "Input is neither JSON nor YAML",
          explanation: "The document opens like JSON, is not valid JSON, and is not valid YAML either. Both readings are reported, because naming only the second sends the reader looking for a YAML mistake in a file that was meant to be JSON.",
          remediation: "Fix the syntax error the reading that matches your intent reports; the details carry both messages."
        },
        "SPEC-SOURCEMAP-001" => {
          title: "JSON input carries no source spans",
          explanation: "Line and column spans come from the YAML syntax tree for both formats, because a JSON document is usually also a YAML one. This one is not: libyaml implements YAML 1.1 and refuses, for instance, the surrogate pair JSON uses for an astral character. The document is read as JSON and only the spans are lost: diagnostics and provenance still carry pointers, but no line numbers, and the report shows no source excerpts.",
          remediation: "None required. Re-serialise the specification as YAML if line-level evidence matters."
        },
        "DECISION-ASSUMED-001" => {
          title: "Decision taken as a stated assumption",
          explanation: "The specification does not settle this value, but one reading follows from what it does say, and refusing to read it would block an integration over a detail nobody disputes. The compiler takes that reading, applies it, and reports it here with the evidence behind it. An assumption is never silent: it appears in diagnostics.json, in the Assumptions section of INTEGRATION.md, and in the compiler's own output. Nothing that changes how much money moves is ever assumed.",
          remediation: "Confirm or override the value on the axis named in the details: run `paycompiler resolve` and record the subject in decisions.lock.yml. A recorded answer always wins over an assumption."
        },
        "CALLBACK-EVENT-AGREEMENT-001" => {
          title: "Callback event and status vocabularies have no declared relation",
          explanation: "The notification carries a closed event vocabulary and a closed status vocabulary, two descriptions of one fact that nothing forces to agree. Asserting agreement needs the table to assert: every declared event naming a state the status field also carries. Where the document declares no such relation, the compiled callback reads the declared status alone and never consults the event.",
          remediation: "Declare the event-to-status relation in the specification: name each event after the state it announces, or publish the table explicitly. Until then the integration is not cleared for release, and fetch_status stays the reconciliation path."
        },
        "CALLBACK-EVENT-VOCABULARY-001" => {
          title: "Callback event field declares no vocabulary",
          explanation: "The notification carries an event field with no enum or const beside a status field that does declare its values. The provider announces one state vocabulary, not two, so there is no second description to disagree with and no event-to-status table is needed.",
          remediation: "None required. Declare a closed event enum if the event is meant to carry state the status field does not."
        },
        "CONTRACT-ROLE-UNBOUND-001" => {
          title: "Analyzed contract role has no request in the compiled program",
          explanation: "Analysis proposes a contract role from specification evidence; lowering decides whether the program can honour it. A role the program never issues a request for is dropped from the program's operation table, and the endpoint the provider documents is not one the generated service ever calls: a capture the specification does not sequence after creation, or a status endpoint whose success responses carry no state field.",
          remediation: "For a follow-up, state in the create operation's summary that the call must follow creation, or drive the endpoint from your own code. For a status endpoint, declare the same status path on every successful response. Artifacts are written either way; the gap is what blocks release."
        },
        "ROLE-STATUS-UNRELATED-001" => {
          title: "No status endpoint reads the resource creation makes",
          explanation: "A status endpoint exists to read back the resource create_request made. Relatedness is scored, but on a vendor document of several hundred operations the only single-resource read in the file can win the role by being unopposed rather than by reading the right resource, and the integration then compiles a status vocabulary belonging to some other product, polls it, and drops every real payment state into the unknown-status branch while looking perfectly well formed. A tag shared with the create is not accepted as evidence on its own: vendors routinely tag a whole document with one product name, and a signal every operation carries separates nothing.",
          remediation: "Declare a read of the created resource, the same collection path with the identifier appended, or confirm the status operation explicitly in decisions.lock.yml. Until then the compiled program has no fetch_status: the integration is written, creation still works, and an unknown outcome is routed to manual review instead of to a poll of the wrong resource."
        },
        "MIR-PASS-001" => {
          title: "Optimization pipeline broke MIR verification",
          explanation: "A pass produced a program the verifier rejects. Optimization may never change observable behaviour, so the pipeline result is discarded and the unoptimized MIR is used instead.",
          remediation: "Fix the pass, never the verifier. The accompanying MIR-* diagnostics name the instruction that broke."
        },
        "MIR-OPT-001" => {
          title: "Redundant runtime check eliminated",
          explanation: "A constraint was already proven on every path reaching this point, so re-checking it can only cost latency. The proof origin is recorded because deleting a guard is the one optimization that removes an effect.",
          remediation: "None. If the removal looks wrong, the contract guarantee in the target profile is wrong."
        },
        "MIR-TYPE-002" => {
          title: "Implicit payment type conversion",
          explanation: "Money, Id and Status are nominal types. Only a declared conversion opcode may change a currency, a scale/representation, an id domain or a status vocabulary; anything else is a silent coercion of money or state.",
          remediation: "Lower an explicit conversion instruction instead of retyping the value."
        },
        "MIR-TERM-001" => {
          title: "Procedure does not end in a valid terminator",
          explanation: "Every procedure must end in a known terminator whose operands are all defined; a dangling terminator reference is the classic symptom of a pass that deleted an instruction someone still reads.",
          remediation: "Fix the lowering rule or the pass that removed the definition."
        },
        "MIR-COVERAGE-002" => {
          title: "Switch has no fallback arm",
          explanation: "A provider can return a status the specification never declared. Without a fallback arm the generated integration has undefined behaviour on exactly the inputs nobody tested.",
          remediation: "Keep the fallback arm in every lowered switch."
        },
        "MIR-TYPE-001" => {
          title: "MIR type verification failed",
          explanation: "A lowered procedure connected incompatible payment types or used an undefined value.",
          remediation: "Fix the lowering rule; never bypass the verifier in code generation."
        }
      }.freeze

      module_function

      def fetch(code)
        ENTRIES[code.to_s.tr("_", "-").upcase]
      end
    end
  end
end
