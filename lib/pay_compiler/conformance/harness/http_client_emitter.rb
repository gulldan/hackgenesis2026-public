# frozen_string_literal: true

module PayCompiler
  module Conformance
    module Harness
      class HttpClientEmitter
        def initialize(output)
          @output = output
        end

        def emit
          output.block(<<~'RUBY')
            # Minimal JSON HTTP client with the platform's calling convention:
            #   client.post(url, json: {...}, headers: {...})
            #   client.get(url, headers: {...})
            # Both return a response exposing #status (Integer) and #body (Hash).
            class HttpClient
              Response = Data.define(:status, :body, :raw_body, :headers) do
                def success?
                  status.between?(200, 299)
                end
              end

              def initialize(open_timeout: 5, read_timeout: 15)
                @open_timeout = open_timeout
                @read_timeout = read_timeout
              end

              def get(url, headers: {})
                perform(Net::HTTP::Get, url, nil, headers)
              end

              def post(url, json: nil, headers: {})
                perform(Net::HTTP::Post, url, json, headers)
              end

              def put(url, json: nil, headers: {})
                perform(Net::HTTP::Put, url, json, headers)
              end

              def patch(url, json: nil, headers: {})
                perform(Net::HTTP::Patch, url, json, headers)
              end

              def delete(url, headers: {})
                perform(Net::HTTP::Delete, url, nil, headers)
              end

              # Strict variants translate the two retryable provider conditions
              # into the platform's exception vocabulary.
              def get!(url, headers: {})
                ensure_ok!(get(url, headers: headers))
              end

              def post!(url, json: nil, headers: {})
                ensure_ok!(post(url, json: json, headers: headers))
              end

              private

              def perform(request_class, url, json, headers)
                uri = URI.parse(url.to_s)
                request = request_class.new(uri)
                headers.each { |name, value| request[name.to_s] = value.to_s unless value.nil? }
                unless json.nil?
                  request["Content-Type"] = "application/json"
                  request.body = json.is_a?(String) ? json : JSON.generate(json)
                end

                raw = Net::HTTP.start(
                  uri.host, uri.port,
                  use_ssl: uri.scheme == "https",
                  open_timeout: @open_timeout,
                  read_timeout: @read_timeout
                ) { |http| http.request(request) }

                Response.new(
                  status: raw.code.to_i,
                  body: parse(raw.body),
                  raw_body: raw.body.to_s,
                  headers: raw.to_hash.each_with_object({}) { |(name, values), output| output[name] = Array(values).first }
                )
              rescue IOError, SystemCallError, Timeout::Error => error
                raise TransportError, "#{error.class}: #{error.message}"
              end

              def parse(body)
                return {} if body.nil? || body.empty?

                parsed = JSON.parse(body)
                parsed.is_a?(Hash) || parsed.is_a?(Array) ? parsed : { "value" => parsed }
              rescue JSON::ParserError
                {}
              end

              def ensure_ok!(response)
                raise RateLimitError, "provider throttled the request" if response.status == 429
                raise UnauthorizedError, "provider rejected the credentials" if [401, 403].include?(response.status)

                response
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
