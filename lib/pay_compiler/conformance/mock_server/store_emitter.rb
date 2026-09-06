# frozen_string_literal: true

module PayCompiler
  module Conformance
    module MockServer
      class StoreEmitter
        def initialize(output)
          @output = output
        end

        def emit
          output.block(<<~'RUBY')
            Record = Struct.new(:id, :state, :request, :idempotency_key, :response_values, keyword_init: true)

            # In-memory ledger with the provider's state machine and idempotency
            # index. Identifiers are sequential so runs stay reproducible.
            class Store
              def initialize
                @mutex = Mutex.new
                @records = {}
                @by_key = {}
                @sequence = 0
              end

              def create(request, idempotency_key)
                @mutex.synchronize do
                  existing = idempotency_key && @by_key[idempotency_key]
                  next [:replayed, @records.fetch(existing)] if existing

                  @sequence += 1
                  record = Record.new(
                    id: format("%s%04d", ID_PREFIX, @sequence),
                    state: INITIAL_STATE,
                    request: request,
                    idempotency_key: idempotency_key
                  )
                  @records[record.id] = record
                  @by_key[idempotency_key] = record.id if idempotency_key
                  [:created, record]
                end
              end

              # Puts a resource into the ledger without going through the create
              # route. A specification that declares no create operation still
              # has a status route, a callback and a state machine; seeding is
              # what lets those be exercised at all. The caller names the
              # resource because it has to ask for it back by that name.
              def seed(id, state, response_values = {})
                @mutex.synchronize do
                  @sequence += 1
                  identifier = id.to_s.empty? ? format("%s%04d", ID_PREFIX, @sequence) : id.to_s
                  record = Record.new(
                    id: identifier,
                    state: state,
                    request: {},
                    idempotency_key: nil,
                    response_values: response_values
                  )
                  @records[identifier] = record
                  record
                end
              end

              def find(id)
                @mutex.synchronize { @records[id.to_s] }
              end

              def transition(id, state)
                @mutex.synchronize do
                  record = @records[id.to_s]
                  next nil unless record

                  record.state = state
                  record
                end
              end

              def advance(id)
                record = find(id)
                return nil unless record

                index = STATE_SEQUENCE.index(record.state)
                return record if index.nil? || index >= STATE_SEQUENCE.length - 1

                transition(id, STATE_SEQUENCE[index + 1])
              end

              def pending
                @mutex.synchronize { @records.values.reject { |record| FINAL_STATES.include?(record.state) }.map(&:id) }
              end

              def to_a
                @mutex.synchronize { @records.values.map { |record| { "id" => record.id, "state" => record.state } } }
              end
            end

          RUBY
        end

        private

        attr_reader :output
      end
    end
  end
end
