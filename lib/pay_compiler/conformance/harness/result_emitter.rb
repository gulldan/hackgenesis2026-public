# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Harness
      class ResultEmitter
        def initialize(output)
          @output = output
        end

        def emit
          output.block(<<~'RUBY')
            # Return value of every contract method. The target profile fixes
            # #failed? as the sole failure predicate; hash results are not part
            # of the Provider::BaseService ABI.
            Result = Data.define(:ok, :status, :message, :data) do
              def self.succeeded(payload = nil)
                attributes = payload.is_a?(Hash) ? payload : {}
                new(ok: true, status: attributes[:status] || attributes["status"], message: nil, data: attributes)
              end

              def self.failed(status, message, details = {})
                attributes = details.is_a?(Hash) ? details : {}
                new(ok: false, status: status.to_s, message: message.to_s, data: attributes)
              end

              def ok?
                ok
              end

              def failed?
                !ok
              end

              def [](key)
                case key.to_s
                when "ok" then ok
                when "status" then status
                when "message" then message
                when "data" then data
                else
                  [key, key.to_s, key.to_s.to_sym].each do |candidate|
                    return data[candidate] if data.key?(candidate)
                  end
                  nil
                end
              end

              def to_s
                ok ? "ok status=#{status.inspect} data=#{data.inspect}" : "failure status=#{status.inspect} message=#{message.inspect}"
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
