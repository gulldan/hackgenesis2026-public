# frozen_string_literal: true

module PayCompiler
  module Conformance
    module MockServer
      class ServerEmitter
        def initialize(output)
          @output = output
        end

        def emit
          output.block(<<~'RUBY')
            # Bare TCPServer so the demo needs no rack, webrick or bundler.
            class Server
              attr_reader :host, :port

              def initialize(host: "127.0.0.1", port: 9292, api_key: nil, callback_secret: nil, notify_url: nil, auto_advance: 0.0, log: nil)
                @host = host
                @listener = TCPServer.new(host, port)
                @port = @listener.addr[1]
                @api_key = (api_key || (AUTH_ENV && ENV[AUTH_ENV]) || DEFAULT_API_KEY).to_s
                @callback_secret = (callback_secret || ENV[CALLBACK_SECRET_ENV] || DEFAULT_CALLBACK_SECRET).to_s
                @callback_signing_key = OpenSSL::PKey::RSA.generate(2048) if SIGNATURE_ALGORITHM == "jws-rs256"
                @notify_url = notify_url
                @auto_advance = auto_advance.to_f
                @log = log
                @store = Store.new
                @running = false
              end

              def base_url
                "http://#{host}:#{port}"
              end

              def callback_public_key
                @callback_signing_key&.public_key&.to_pem
              end

              def start
                @thread = Thread.new { run }
                self
              end

              def run
                @running = true
                start_timer
                while @running
                  begin
                    connection = @listener.accept
                  rescue IOError, Errno::EBADF, Errno::EINVAL
                    break
                  end
                  worker = Thread.new(connection) { |socket| serve(socket) }
                  worker.report_on_exception = false
                end
                0
              end

              def stop
                @running = false
                @timer&.kill
                begin
                  @listener.close
                rescue IOError
                  nil
                end
                @thread&.join(2)
                nil
              end

              private

              def start_timer
                return unless @auto_advance.positive?

                @timer = Thread.new do
                  Thread.current.report_on_exception = false
                  loop do
                    sleep(@auto_advance)
                    @store.pending.each do |id|
                      record = @store.advance(id)
                      deliver(record, @notify_url) if record && @notify_url
                    end
                  end
                end
              end

              def serve(socket)
                request_line = socket.gets
                return if request_line.nil?

                method, target, = request_line.split(" ", 3)
                headers = read_headers(socket)
                body = read_body(socket, headers)
                status, payload, extra = dispatch(method.to_s.upcase, target.to_s, headers, body)
                @log&.puts("#{method} request -> #{status}")
                respond(socket, status, payload, extra)
              rescue StandardError => error
                respond(socket, 500, { "error" => "internal mock error (#{error.class})" }, {})
              ensure
                begin
                  socket.close
                rescue IOError
                  nil
                end
              end

              def read_headers(socket)
                headers = {}
                while (line = socket.gets)
                  stripped = line.chomp
                  break if stripped.empty?

                  name, value = stripped.split(":", 2)
                  headers[name.to_s.strip.downcase] = value.to_s.strip
                end
                headers
              end

              def read_body(socket, headers)
                length = headers["content-length"].to_i
                length.positive? ? socket.read(length).to_s : ""
              end

              def dispatch(method, target, headers, body)
                path = target.split("?", 2).first.to_s
                return control(body) if path == CONTROL_PATH
                return seed(body) if path == SEED_PATH
                return [200, { "records" => @store.to_a }, {}] if path == RECORDS_PATH

                route = ROUTES.find { |candidate| candidate["method"] == method && candidate["pattern"].match?(path) }
                return error(NOT_FOUND_CODE, "no operation is declared for #{method} #{path}") unless route

                return error(UNAUTHORIZED_CODE, "credentials are missing or invalid") if route["authenticated"] && !authorized?(headers)

                parameters = capture(route, path)
                parsed, failure = parse_request(route, body)
                return failure if failure

                case route["role"]
                when "create" then create(route, parsed, headers)
                when "follow_up" then follow_up(route, parameters)
                when "status" then lookup(route, parameters)
                when "cancel" then cancel(route, parameters)
                else [route["success_code"], Paths.deep_dup(route["success_body"]), {}]
                end
              end

              def parse_request(route, body)
                schema = route["request_schema"]
                return [{}, nil] if schema.nil? || schema.empty?

                form = route["request_media_type"] == FormBody::MEDIA_TYPE
                parsed = if form
                           FormBody.parse(body, schema)
                         else
                           body.to_s.empty? ? {} : JSON.parse(body)
                         end
                unless parsed.is_a?(Hash)
                  return [nil, error(VALIDATION_CODE, "request body must be a #{form ? 'form-encoded' : 'JSON'} object")]
                end

                errors = Validator.call(schema, parsed)
                return [nil, validation_failure(errors)] unless errors.empty?

                [parsed, nil]
              rescue JSON::ParserError
                [nil, error(VALIDATION_CODE, "request body is not valid JSON")]
              end

              def create(route, request, headers)
                key = IDEMPOTENCY_HEADER ? headers[IDEMPOTENCY_HEADER.downcase] : nil
                if IDEMPOTENCY_REQUIRED && key.to_s.empty?
                  return validation_failure([[IDEMPOTENCY_HEADER, "header is required for this operation"]])
                end

                outcome, record = @store.create(request, key)
                return [REPLAY_CODE || route["success_code"], resource(route, record), {}] if outcome == :replayed

                [route["success_code"], resource(route, record), headers_for(route, record)]
              end

              def lookup(route, parameters)
                record = @store.find(parameters.values.first)
                return error(NOT_FOUND_CODE, "resource was not found") unless record

                [route["success_code"], resource(route, record), {}]
              end

              def follow_up(route, parameters)
                identifier = parameters.fetch(route.fetch("params").first)
                record = @store.find(identifier)
                return error(NOT_FOUND_CODE, "resource was not found") unless record
                return error(CONFLICT_CODE, "cannot advance a resource in state #{record.state}") if FINAL_STATES.include?(record.state)

                advanced = @store.advance(record.id)
                [route["success_code"], resource(route, advanced), {}]
              end

              def cancel(route, parameters)
                record = @store.find(parameters.values.first)
                return error(NOT_FOUND_CODE, "resource was not found") unless record
                return error(CONFLICT_CODE, "cannot cancel a resource in state #{record.state}") if FINAL_STATES.include?(record.state)

                @store.transition(record.id, CANCEL_STATE) if CANCEL_STATE
                [route["success_code"], resource(route, @store.find(record.id)), {}]
              end

              def resource(route, record)
                body = Paths.deep_dup(route["success_body"])
                return body unless body.is_a?(Hash)

                Paths.write(body, route["status_path"], record.state)
                Paths.write(body, route["identifier_path"], record.id)
                response_values = record.response_values || {}
                amount = response_values["amount"]
                amount = Paths.read(record.request, REQUEST_AMOUNT_PATH) if amount.nil?
                Paths.write(body, route["amount_path"], amount) unless amount.nil?
                reference = response_values["platform_id"]
                reference = Paths.read(record.request, REQUEST_REFERENCE_PATH) if reference.nil?
                Paths.write(body, route["platform_id_path"], reference) unless reference.nil?
                currency = response_values["currency"]
                currency = Paths.read(record.request, REQUEST_CURRENCY_PATH) if currency.nil?
                Paths.write(body, route["currency_path"], currency) unless currency.nil?
                body
              end

              def headers_for(route, record)
                route["success_headers"].each_with_object({}) do |(name, template), output|
                  output[name] = template.to_s.gsub(/\{[^}]+\}/, record.id.to_s)
                end
              end

              def capture(route, path)
                match = route["pattern"].match(path)
                return {} unless match

                route["params"].each_with_index.each_with_object({}) do |(name, index), output|
                  output[name] = match[index + 1].to_s
                end
              end

              def authorized?(headers)
                return true unless AUTH_HEADER

                expected = AUTH_SCHEME ? "#{AUTH_SCHEME} #{@api_key}" : @api_key
                secure_compare(expected, headers[AUTH_HEADER.downcase].to_s)
              end

              def secure_compare(expected, actual)
                return false unless expected.bytesize == actual.bytesize

                expected.bytes.zip(actual.bytes).reduce(0) { |difference, (left, right)| difference | (left ^ right) }.zero?
              end

              def control(body)
                payload = body.to_s.empty? ? {} : JSON.parse(body)
                identifier = payload["id"] || payload["payout_id"] || payload["provider_operation_id"]
                record = @store.find(identifier.to_s)
                return [NOT_FOUND_CODE, { "error" => "resource was not found" }, {}] unless record

                state = payload["status"] || payload["state"]
                record = if state.nil?
                           @store.advance(record.id)
                         elsif ALL_STATES.include?(state)
                           @store.transition(record.id, state)
                         else
                           return [VALIDATION_CODE, { "error" => "unknown provider state", "known" => ALL_STATES }, {}]
                         end

                destination = payload["notify"] || payload["callback_url"] || @notify_url
                [200, { "id" => record.id, "state" => record.state, "delivery" => deliver(record, destination) }, {}]
              rescue JSON::ParserError
                [VALIDATION_CODE, { "error" => "control body is not valid JSON" }, {}]
              end

              # Control endpoint beside __advance: it creates a resource directly
              # in the store, so a conformance run can reach fetch_status and the
              # callback path even when the specification declares nothing that
              # creates a payment. The resource is rendered through the very
              # response schema the integration reads it back from, which is why
              # a seeded record cannot be shaped differently from a created one.
              def seed(body)
                payload = body.to_s.empty? ? {} : JSON.parse(body)
                state = payload["state"] || payload["status"] || INITIAL_STATE
                unless ALL_STATES.empty? || ALL_STATES.include?(state)
                  return [VALIDATION_CODE, { "error" => "unknown provider state", "known" => ALL_STATES }, {}]
                end

                response_values = {
                  "amount" => payload["amount"],
                  "currency" => payload["currency"],
                  "platform_id" => payload["platform_operation_id"]
                }.compact
                record = @store.seed(payload["id"] || payload["provider_operation_id"], state, response_values)
                route = seed_route
                [200, { "id" => record.id, "state" => record.state, "resource" => route ? resource(route, record) : {} }, {}]
              rescue JSON::ParserError
                [VALIDATION_CODE, { "error" => "seed body is not valid JSON" }, {}]
              end

              # The route whose success schema describes the seeded resource:
              # the one the integration will poll, failing that the one that
              # would have produced it.
              def seed_route
                ROUTES.find { |route| route["role"] == "status" } ||
                  ROUTES.find { |route| route["role"] == "create" } ||
                  ROUTES.find { |route| route["success_body"].is_a?(Hash) && !route["success_body"].empty? }
              end

              def deliver(record, destination)
                return nil if destination.to_s.empty? || !CALLBACK_SUPPORTED

                raw_body = JSON.generate(callback_body(record))
                headers = { "Content-Type" => "application/json" }.merge(inbound_auth_headers)
                signature = sign(raw_body)
                headers[SIGNATURE_HEADER] = signature if signature
                uri = URI.parse(destination.to_s)
                request = Net::HTTP::Post.new(uri)
                headers.each { |name, value| request[name] = value }
                request.body = raw_body
                response = Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == "https", open_timeout: 5, read_timeout: 5) do |http|
                  http.request(request)
                end
                { "destination_sha256" => Digest::SHA256.hexdigest(destination.to_s), "code" => response.code.to_i, "signed" => !signature.nil? }
              rescue StandardError => error
                { "destination_sha256" => Digest::SHA256.hexdigest(destination.to_s), "error" => error.class.name }
              end

              def callback_body(record)
                body = Paths.deep_dup(CALLBACK_TEMPLATE)
                Paths.write(body, CALLBACK_STATUS_PATH, record.state)
                Paths.write(body, CALLBACK_ID_PATH, record.id)
                event = CALLBACK_EVENT_STATUS_MAP.find { |_candidate, status| status == record.state }&.first || CALLBACK_EVENTS.first
                Paths.write(body, CALLBACK_EVENT_PATH, event) if event
                reference = Paths.read(record.request, REQUEST_REFERENCE_PATH)
                Paths.write(body, CALLBACK_REFERENCE_PATH, reference) unless reference.nil?
                amount = Paths.read(record.request, REQUEST_AMOUNT_PATH)
                Paths.write(body, CALLBACK_AMOUNT_PATH, amount) unless amount.nil?
                body
              end

              # The credentials the specification declares on the inbound
              # operation, sent exactly as the provider would send them.
              def inbound_auth_headers
                CALLBACK_INBOUND_AUTH.to_h do |credential|
                  values = credential.fetch("values")
                  value = case credential.fetch("scheme")
                          when "basic" then "Basic #{["#{values.fetch("username")}:#{values.fetch("password")}"].pack("m0")}"
                          when "bearer" then "Bearer #{values.fetch("token")}"
                          else values.fetch("key")
                          end
                  [credential.fetch("header"), value]
                end
              end

              def sign(raw_body)
                return nil unless SIGNATURE_HEADER

                case SIGNATURE_ALGORITHM
                when "hmac-sha256"
                  if SIGNATURE_TOLERANCE_SECONDS
                    timestamp = Time.now.to_i.to_s
                    digest = OpenSSL::HMAC.digest("SHA256", @callback_secret, "#{timestamp}.#{raw_body}")
                    "t=#{timestamp},v1=#{encode_hmac(digest)}"
                  else
                    encode_hmac(OpenSSL::HMAC.digest("SHA256", @callback_secret, raw_body))
                  end
                when "jws-rs256"
                  protected_segment = base64url(JSON.generate("alg" => "RS256", "kid" => "conformance"))
                  payload_segment = base64url(raw_body)
                  signing_input = "#{protected_segment}.#{payload_segment}"
                  signature = @callback_signing_key.sign(OpenSSL::Digest.new("SHA256"), signing_input)
                  "#{signing_input}.#{base64url(signature)}"
                end
              end

              def encode_hmac(digest)
                case SIGNATURE_ENCODING
                when "hex_upper" then digest.unpack1("H*").upcase
                when "base64" then [digest].pack("m0")
                when "base64url" then base64url(digest)
                else digest.unpack1("H*")
                end
              end

              def base64url(value)
                [value.to_s].pack("m0").tr("+/", "-_").delete("=")
              end

              def validation_failure(errors)
                error(VALIDATION_CODE, errors.map { |pointer, message| "#{pointer} #{message}" }.join("; "))
              end

              def error(code, detail)
                body = Paths.deep_dup(ERROR_BODIES[code.to_s])
                body = {} unless body.is_a?(Hash)
                if ERROR_CODE_PATH && Paths.read(body, ERROR_CODE_PATH).nil?
                  Paths.write(body, ERROR_CODE_PATH, ERROR_CODES[code.to_s] || "error")
                end
                Paths.write(body, ERROR_MESSAGE_PATH, detail) if ERROR_MESSAGE_PATH
                Paths.write(body, ERROR_STATUS_PATH, code) if ERROR_STATUS_PATH
                body = { "code" => ERROR_CODES[code.to_s] || "error", "message" => detail } if body.empty?
                [code, body, {}]
              end

              def respond(socket, code, body, extra)
                payload = body.nil? ? "" : JSON.generate(body)
                lines = ["HTTP/1.1 #{code} #{REASONS.fetch(code, 'Status')}"]
                lines << "Content-Type: application/json"
                lines << "Content-Length: #{payload.bytesize}"
                lines << "Connection: close"
                extra.each { |name, value| lines << "#{name}: #{value}" }
                socket.write("#{lines.join("\r\n")}\r\n\r\n#{payload}")
              rescue IOError, Errno::EPIPE, Errno::ECONNRESET
                nil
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
