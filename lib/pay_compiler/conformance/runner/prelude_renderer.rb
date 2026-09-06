# frozen_string_literal: true

require_relative "../verification_status"

module PayCompiler
  module Conformance
    module Runner
      class PreludeRenderer
        def initialize(document)
          @document = document
        end

        def render
          emit_header
          emit_loader
          emit_constants
          emit_report
          emit_sink
        end

        private

        attr_reader :document

        def context
          document.context
        end

        def writer
          document.writer
        end

        def emit(text, indent: 0)
          document.emit(text, indent: indent)
        end

        def ruby(value)
          document.ruby(value)
        end

        def emit_header
          writer << "#!/usr/bin/env ruby"
          writer << "# frozen_string_literal: true"
          writer << ""
          writer << "# Generated deterministically by PayCompiler. Do not edit by hand."
          writer << "#"
          writer << "# Generated self-consistency regression for the #{context.provider_name} integration."
          writer << "# It boots the generated provider mock on a free port, loads the platform"
          if document.create_operation
            writer << "# contract and the generated service unchanged, and drives the full"
            writer << "# lifecycle over real HTTP plus the negative paths that matter for money."
          else
            writer << "# contract and the generated service unchanged. This specification binds no"
            writer << "# create operation, so the resource under test is seeded into the provider"
            writer << "# and every scenario the integration does implement is driven from there."
          end
          writer << "# The service, mock, and assertions share one compilation context; this is"
          writer << "# not an independent provider oracle or live-provider certification."
          writer << "# Independent provider certification: #{VerificationStatus::INDEPENDENT_PROVIDER_CERTIFICATION}."
          writer << "#"
          writer << "#   ruby conformance/run.rb"
          writer << "require \"bigdecimal\""
          writer << "require \"json\""
          writer << "require \"openssl\""
          writer << "require \"socket\""
          writer << "require \"uri\""
          writer << ""
        end

        def emit_loader
          emit(<<~RUBY)
            # The conformance files may sit beside the service or one directory below
            # it, depending on how the artifacts were laid out.
            SEARCH_PATHS = [__dir__, File.expand_path("..", __dir__), File.join(File.expand_path("..", __dir__), "conformance")].uniq.freeze

            def load_artifact(basename)
              path = SEARCH_PATHS.map { |directory| File.join(directory, basename) }.find { |candidate| File.file?(candidate) }
              raise "conformance artifact not found: \#{basename} (looked in \#{SEARCH_PATHS.join(', ')})" unless path

              require path
              path
            end

            load_artifact("platform_contract.rb")
            load_artifact("mock_provider.rb")
            load_artifact(#{ruby(context.service_filename)})

          RUBY
        end

        def emit_constants
          writer << "API_KEY = #{ruby(SpecTools.default_api_key(context))}"
          writer << "CALLBACK_SECRET = #{ruby(SpecTools.default_callback_secret(context))}"
          writer << "PROVIDER_HEADERS = #{document.provider_headers}.freeze"
          writer << "INVALID_REQUEST = #{SpecTools.literal(document.invalid_request || {}, 0)}.freeze"
          if document.seeded_scenarios?
            writer << "# Identifiers for the resource this run seeds and for one the provider"
            writer << "# never issued; both wear the provider's own identifier prefix."
            writer << "SEEDED_OPERATION_ID = \"\#{#{document.mock_module}::ID_PREFIX}seed0001\""
            writer << "UNKNOWN_OPERATION_ID = \"\#{#{document.mock_module}::ID_PREFIX}absent0001\""
          end
          writer << ""
        end

        def emit_report
          emit(<<~'RUBY')
            # A check returns true when it holds, or any other value that is printed
            # as the reason it did not.
            class Report
              attr_reader :checks, :failures

              def initialize(out: $stdout)
                @out = out
                @checks = 0
                @failures = 0
              end

              def check(description)
                @checks += 1
                outcome = yield
                if outcome == true
                  @out.puts("  ok   #{description}")
                else
                  @failures += 1
                  @out.puts("  FAIL #{description}")
                  @out.puts("       #{outcome}") unless outcome == false || outcome.nil?
                end
              rescue StandardError => error
                @failures += 1
                @out.puts("  FAIL #{description}")
                @out.puts("       #{error.class}: #{error.message}")
              end

              # A statement about the run rather than an assertion about the
              # integration. It asserts nothing, so it must not move the counts.
              def note(text)
                @out.puts("  note #{text}")
              end

              def summary
                @out.puts
                @out.puts("#{@checks} checks, #{@failures} failures")
                @failures.zero?
              end
            end

          RUBY
        end

        def emit_sink
          emit(<<~'RUBY')
            # Minimal HTTP endpoint standing in for the platform's webhook route. It
            # keeps the exact bytes and headers, because signature verification is
            # only meaningful over the original body.
            class WebhookSink
              Delivery = Struct.new(:headers, :raw_body, keyword_init: true) do
                def header(name)
                  headers.find { |key, _value| key.to_s.casecmp?(name.to_s) }&.last
                end
              end

              def initialize(host: "127.0.0.1", path: "/callbacks")
                @host = host
                @path = path
                @listener = TCPServer.new(host, 0)
                @deliveries = Queue.new
                @thread = Thread.new { accept_loop }
                @thread.report_on_exception = false
              end

              def url
                "http://#{@host}:#{@listener.addr[1]}#{@path}"
              end

              def take(timeout = 2)
                @deliveries.pop(timeout: timeout)
              end

              def stop
                begin
                  @listener.close
                rescue IOError
                  nil
                end
                @thread.kill
                nil
              end

              private

              def accept_loop
                loop { handle(@listener.accept) }
              rescue IOError, Errno::EBADF, Errno::EINVAL
                nil
              end

              def handle(socket)
                return if socket.gets.nil?

                headers = {}
                while (line = socket.gets)
                  stripped = line.chomp
                  break if stripped.empty?

                  name, value = stripped.split(":", 2)
                  headers[name.to_s.strip] = value.to_s.strip
                end
                length = headers.find { |key, _value| key.casecmp?("content-length") }&.last.to_i
                body = length.positive? ? socket.read(length).to_s : ""
                @deliveries << Delivery.new(headers: headers, raw_body: body)
                payload = "{\"received\":true}"
                socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{payload.bytesize}\r\nConnection: close\r\n\r\n#{payload}")
              ensure
                begin
                  socket.close
                rescue IOError
                  nil
                end
              end
            end

          RUBY
        end
      end
    end
  end
end
