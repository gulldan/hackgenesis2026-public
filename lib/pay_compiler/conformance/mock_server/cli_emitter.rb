# frozen_string_literal: true

module PayCompiler
  module Conformance
    module MockServer
      class CliEmitter
        def initialize(output:, filename:)
          @output = output
          @filename = filename
        end

        def emit
          output.block(<<~RUBY)
            module CLI
              module_function

              def run(argv, out: $stdout)
                out.sync = true if out.respond_to?(:sync=)
                options = { host: "127.0.0.1", port: 9292, auto_advance: 0.0, notify: nil }
                parser = OptionParser.new do |flags|
                  flags.banner = "Usage: ruby #{filename} [options]"
                  flags.on("--port PORT", Integer, "TCP port; 0 picks a free one (default: 9292)") { |value| options[:port] = value }
                  flags.on("--host HOST", "Bind address (default: 127.0.0.1)") { |value| options[:host] = value }
                  flags.on("--auto-advance SECONDS", Float, "Advance every open record on a timer (default: off)") { |value| options[:auto_advance] = value }
                  flags.on("--notify URL", "Default webhook destination for state changes") { |value| options[:notify] = value }
                  flags.on("-h", "--help", "Show this usage") do
                    out.puts(flags)
                    out.puts
                    out.puts("Control endpoint: POST \#{CONTROL_PATH} with {\\"id\\": ..., \\"status\\": ..., \\"notify\\": ...}")
                    out.puts("Seed endpoint: POST \#{SEED_PATH} with {\\"id\\": ..., \\"state\\": ...}")
                    out.puts("Records endpoint: GET \#{RECORDS_PATH}")
                    return 0
                  end
                end
                parser.parse(argv)

                server = Server.new(
                  host: options[:host], port: options[:port],
                  notify_url: options[:notify], auto_advance: options[:auto_advance], log: out
                )
                routes = ROUTES.map { |route| "\#{route['method']} \#{route['path']}" }.join(", ")
                out.puts("\#{PROVIDER_NAME} mock listening on \#{server.base_url}")
                out.puts("  routes: \#{routes}")
                out.puts("  states: \#{STATE_SEQUENCE.join(' -> ')} (failure: \#{FAILURE_STATE}, cancel: \#{CANCEL_STATE})")
                out.puts("  auth: \#{AUTH_HEADER} taken from $\#{AUTH_ENV}") if AUTH_HEADER
                out.puts("  webhook signing secret taken from $\#{CALLBACK_SECRET_ENV}") if CALLBACK_SUPPORTED
                out.puts("  control: POST \#{CONTROL_PATH}, seed: POST \#{SEED_PATH}, records: GET \#{RECORDS_PATH}")
                trap("INT") { server.stop }
                server.run
              rescue OptionParser::ParseError => error
                out.puts("error: \#{error.message}")
                2
              end
            end
          RUBY
        end

        private

        attr_reader :output, :filename
      end
    end
  end
end
