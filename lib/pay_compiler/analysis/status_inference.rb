# frozen_string_literal: true

module PayCompiler
  module Analysis
    class StatusInference
      STATUS_NAMES = %w[status state].freeze
      EVENT_NAMES = %w[event event_type type].freeze

      def initialize(document:, operations:, provider_name:, diagnostics:, flow: nil, operation_errors: {})
        @document = document
        @operations = operations
        @provider_name = provider_name
        @diagnostics = diagnostics
        @flow = flow || { steps: [] }
        @operation_errors = operation_errors
        @view = DocumentView.new(document, diagnostics: diagnostics)
      end

      # Every spelling the provider declares keeps its own row in the map,
      # because the generated service compares the bytes that arrive on the
      # wire. Only the *question* is de-duplicated: `SUCCESSFUL` and
      # `successful` are one decision for an operator, and one answer settles
      # both rows (see Resolution#apply_status).
      def call
        mapping = {}
        reported = {}
        collect_status_values.each do |value|
          target = StatusVocabulary.classify(status_word(value))
          source_value = provider_value(value).to_s
          mapping[source_value] = target || "unresolved"
          next if target

          canonical = StatusVocabulary.canonical(status_word(value))
          next if reported[canonical]

          reported[canonical] = true
          diagnostics.add(
            "STATUS-UNMAPPED-001", :error,
            "Provider status #{value.inspect} has no safe Space Payments mapping",
            details: { provider_status: value, vocabulary: provider_name }
          )
        end
        mapping.freeze
      end

      def event_values
        values = []
        operations.select { |operation| callback_operation?(operation) }.each do |operation|
          collect_primary_named_values(
            operation.request_schema, EVENT_NAMES, values, request_pointer(operation), allow_description: false
          )
        end
        values.uniq
      end

      # A notification that carries both an `event` and a `status` carries two
      # descriptions of one fact, and nothing in the document forces them to
      # agree. Reading both is only safe where the provider declares the table
      # to check them against: a closed event vocabulary in which every declared
      # event names a state the status field also carries. That table is what
      # lets the handler reject `event: payout.failed` arriving beside
      # `status: completed` instead of believing whichever field it read first.
      #
      # Two shapes reach here with no table to read. The event field may declare
      # no vocabulary at all - a free-form `event_type: string` beside a closed
      # status enum. Then the provider announces one state vocabulary, not two,
      # and there is nothing to reconcile. Or both vocabularies are closed and
      # unrelated: Adyen names transfer events after the record's lifecycle
      # (`balancePlatform.transfer.created`) while its status field names what
      # happened to the money (`booked`, `chargeback`, `refundReversed`), and no
      # declared relation joins them.
      #
      # In both shapes the declared status stays the single description the
      # compiled callback reads, and the event is not read at all. The
      # alternative is to invent the missing rows by spelling, which would
      # decide on a guess whether a merchant was paid.
      def settle_callback_event_contract(webhook, statuses:)
        return webhook unless webhook[:supported] && webhook[:event_key] && webhook[:status_key]

        events = Array(webhook[:events]).map(&:to_s).reject(&:empty?).uniq
        unmapped = events.reject { |event| statuses.key?(event_state(event)) }
        return webhook if !events.empty? && unmapped.empty?

        report_unreadable_event_contract(webhook, events, unmapped, statuses)
        webhook.merge(event_key: nil).freeze
      end

      private

      attr_reader :document, :operations, :provider_name, :diagnostics, :view, :flow, :operation_errors

      # Lowering pairs an event with a status by the last segment of the event
      # name, so the same reading decides here whether a table exists at all.
      def event_state(event)
        event.to_s.split(/[.:]/).last.to_s
      end

      def report_unreadable_event_contract(webhook, events, unmapped, statuses)
        callback = operations.find { |operation| operation.id.to_s == webhook[:operation_id].to_s }
        details = {
          operation_id: webhook[:operation_id].to_s,
          event_path: webhook[:event_key].to_s,
          status_path: webhook[:status_key].to_s,
          consequence: "process_callback decides on #{webhook[:status_key]} alone and never reads the event"
        }
        if events.empty?
          return diagnostics.add(
            "CALLBACK-EVENT-VOCABULARY-001", :info,
            "Callback field #{webhook[:event_key].inspect} declares no event vocabulary, so " \
              "#{webhook[:status_key].inspect} is the only state this notification declares",
            pointer: callback&.source&.pointer,
            details: details
          )
        end

        diagnostics.add(
          "CALLBACK-EVENT-AGREEMENT-001", :error,
          "Callback events and #{webhook[:status_key].inspect} describe one fact twice with no declared " \
            "relation: #{unmapped.length} of #{events.length} declared events name no provider status",
          pointer: callback&.source&.pointer,
          details: details.merge(
            declared_events: events.sort,
            events_naming_no_status: unmapped.sort,
            provider_statuses: statuses.keys.map(&:to_s).sort
          )
        )
      end

      def collect_status_values
        values = []
        operations.each do |operation|
          if callback_operation?(operation)
            explicit_status = collect_primary_named_values(
              operation.request_schema, STATUS_NAMES, values, request_pointer(operation)
            )
            unless explicit_status
              events = []
              collect_primary_named_values(
                operation.request_schema, EVENT_NAMES, events, request_pointer(operation), allow_description: false
              )
              values.concat(events.map { |event| event.to_s.split(/[.:]/).last })
            end
          end
          next unless status_response_operation?(operation)

          collect_response_status_values(operation, values)
        end
        values.uniq
      end

      # ResponsePathResolver chooses one status path for the operation and the
      # backend then uses that path for every successful response. Status
      # inference must read the same field: collecting a convenient enum from
      # another nested `status` would type a value the generated service never
      # consumes.
      def collect_response_status_values(operation, output)
        responses = successful_responses(operation).filter_map do |response, pointer|
          schema, schema_pointer = view.body_schema(response, pointer: pointer)
          next unless schema

          [schema, schema_pointer, named_candidates(schema, STATUS_NAMES, schema_pointer)]
        end
        authoritative_path = responses.filter_map do |_schema, _pointer, candidates|
          primary_path(candidates, STATUS_NAMES)
        end.first
        return unless authoritative_path

        responses.each do |_schema, _pointer, candidates|
          candidates.each do |candidate|
            output.concat(candidate.fetch(:values)) if candidate.fetch(:path) == authoritative_path
          end
        end
      end

      def status_response_operation?(operation)
        return true if %i[create status].include?(operation.role)

        flow.fetch(:steps, []).any? { |step| step.fetch(:operation_id) == operation.id }
      end

      def callback_operation?(operation)
        operation.inbound? && operation.role == :callback
      end

      def request_pointer(operation)
        "#{operation.source&.pointer}/requestBody"
      end

      # The response map is a node like any other: an operation whose
      # `responses` came through as a list has no status codes to iterate.
      def successful_responses(operation)
        base = "#{operation.source&.pointer}/responses"
        responses = view.object(operation.responses, pointer: base, what: "responses")
        responses.select { |status, _response| successful_response?(operation, status) }
                 .sort_by { |status, _response| status.to_s }
                 .map { |status, response| [response, "#{base}/#{view.escape(status)}"] }
      end

      def successful_response?(operation, status)
        status_code = status.to_s
        return true if status_code.match?(/\A2\d\d\z/)

        operation_actions = operation_errors[operation.id] || operation_errors[operation.id.to_sym] || {}
        (operation_actions[status_code] || operation_actions[status_code.to_sym]) == "idempotent_success"
      end

      # A provider response often contains several unrelated objects with a
      # field named `status` (for example PayPal's top-level authorization and
      # nested seller-protection status). Apply the same stable name/depth/path
      # ranking as response lowering instead of merging unrelated state
      # machines into one unsafe conversion table.
      def collect_primary_named_values(schema, names, output, pointer, allow_description: true)
        candidates = named_candidates(schema, names, pointer, allow_description: allow_description)
        path = primary_path(candidates, names)
        return false unless path

        candidates.each { |candidate| output.concat(candidate.fetch(:values)) if candidate.fetch(:path) == path }
        true
      end

      def named_candidates(schema, names, pointer, allow_description: true)
        candidates = []
        collect_named_candidates(schema, names, candidates, [], pointer, [], allow_description: allow_description)
        candidates
      end

      def primary_path(candidates, names)
        candidate = candidates.min_by do |item|
          path = item.fetch(:path)
          [names.index(path.last) || names.length, path.length, path.join(".")]
        end
        candidate&.fetch(:path)
      end

      def collect_named_candidates(schema, names, output, seen, pointer, path, allow_description:)
        resolved = view.schema(view.resolve_or_self(schema), pointer: pointer)
        identity = view.identity_of(schema, resolved)
        return if seen.include?(identity)

        next_seen = seen + [identity]
        properties = view.object(resolved["properties"], pointer: "#{pointer}/properties", what: "properties")
        preferred_here = false
        properties.each do |name, child|
          child_pointer = "#{pointer}/properties/#{view.escape(name)}"
          child_path = path + [name.to_s]
          view.schema(child, pointer: child_pointer)
          if names.include?(name.to_s)
            values = declared_values(child, child_pointer, allow_description: allow_description)
            output << { path: child_path, values: values }
          end
          preferred_here ||= name.to_s == names.first
        end

        # Ranking prefers the first name before depth. Once that name exists at
        # this object level, no descendant can beat it; walking those children
        # only collects candidates the backend will never read. Compositions
        # stay visible because they may contribute more values at this same
        # authoritative path.
        unless preferred_here
          properties.each do |name, child|
            child_pointer = "#{pointer}/properties/#{view.escape(name)}"
            child_path = path + [name.to_s]
            collect_named_candidates(
              child, names, output, next_seen, child_pointer, child_path, allow_description: allow_description
            )
          end
        end
        %w[allOf oneOf anyOf].each do |keyword|
          parts = view.list(resolved[keyword], pointer: "#{pointer}/#{keyword}", what: keyword)
          parts.each_with_index do |part, index|
            collect_named_candidates(
              part, names, output, next_seen, "#{pointer}/#{keyword}/#{index}", path,
              allow_description: allow_description
            )
          end
        end
      end

      def declared_values(schema, pointer, allow_description:, seen: [])
        resolved = view.schema(view.resolve_or_self(schema), pointer: pointer)
        identity = view.identity_of(schema, resolved)
        return [] if seen.include?(identity)

        values = view.list(resolved["enum"], pointer: "#{pointer}/enum", what: "enum").dup
        values << resolved["const"] if resolved.key?("const")
        if allow_description && values.empty?
          description = view.text(resolved["description"], pointer: pointer, what: "description")
          values.concat(parse_numbered_values(description))
          # Nothing declares the vocabulary, so read the one the document shows
          # anyway - an `x-enum*` extension, an example, or a "Possible values:"
          # list. What comes back is evidence, not a contract: it is mapped like
          # any other status and the unknown-status branch still stands behind
          # it. STATUS-VOCAB-OPEN-001 says which field this happened on.
          values.concat(StatusVocabulary.recover(resolved)) if values.empty?
        end
        next_seen = seen + [identity]
        %w[allOf oneOf anyOf].each do |keyword|
          parts = view.list(resolved[keyword], pointer: "#{pointer}/#{keyword}", what: keyword)
          parts.each_with_index do |part, index|
            values.concat(
              declared_values(
                part, "#{pointer}/#{keyword}/#{index}",
                allow_description: allow_description, seen: next_seen
              )
            )
          end
        end
        values.uniq
      end

      def parse_numbered_values(description)
        description.to_s.scan(/(?:\A|[,.;]\s*)(-?\d+)\s*=\s*([a-z][a-z _-]*)/i).map do |number, label|
          { number: number, label: label.strip }
        end
      end

      # A numbered value carries its own label; an event name carries the state
      # in its last segment (`payment.completed`).
      def status_word(value)
        return (value[:label] || value["label"]).to_s if value.is_a?(Hash)

        value.to_s.split(".").last.to_s
      end

      def provider_value(value)
        value.is_a?(Hash) ? (value[:number] || value["number"]) : value
      end
    end
  end
end
