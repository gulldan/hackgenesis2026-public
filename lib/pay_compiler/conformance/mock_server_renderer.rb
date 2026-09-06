# frozen_string_literal: true

require_relative "../emission/line_writer"
require_relative "emitter_output"
require_relative "spec_tools"
require_relative "verification_status"
require_relative "mock_server/cli_emitter"
require_relative "mock_server/constants_emitter"
require_relative "mock_server/fixture_derivation"
require_relative "mock_server/paths_emitter"
require_relative "mock_server/routes_emitter"
require_relative "mock_server/server_emitter"
require_relative "mock_server/store_emitter"
require_relative "mock_server/validator_emitter"

module PayCompiler
  module Conformance
    class MockServerRenderer
      FILENAME = "mock_provider.rb"

      def initialize(context)
        @context = context
      end

      def render
        output = EmitterOutput.new(Emission::LineWriter.new)
        data = MockServer::FixtureDerivation.new(context)

        emit_header(output)
        output << "module #{module_name}"
        MockServer::ConstantsEmitter.new(context: context, data: data, output: output).emit
        MockServer::RoutesEmitter.new(routes: data.routes, output: output).emit
        MockServer::PathsEmitter.new(output).emit
        MockServer::ValidatorEmitter.new(output).emit
        MockServer::StoreEmitter.new(output).emit
        MockServer::ServerEmitter.new(output).emit
        MockServer::CliEmitter.new(output: output, filename: FILENAME).emit
        output << "end"
        output << ""
        output << "exit(#{module_name}::CLI.run(ARGV)) if File.expand_path($PROGRAM_NAME) == File.expand_path(__FILE__)"
        output.to_s
      end

      private

      attr_reader :context

      def module_name
        "#{context.provider_class}Mock"
      end

      def emit_header(output)
        output << "# frozen_string_literal: true"
        output << ""
        output << "# Generated deterministically by PayCompiler. Do not edit by hand."
        output << "#"
        output << "# Validating mock of the #{context.provider_name} API, compiled from the same"
        output << "# specification as the integration under test. Every route, header, status"
        output << "# code and constraint below is evidence from that specification."
        output << "# This is a generated self-consistency fixture, not an independent provider"
        output << "# oracle. Independent provider certification: #{VerificationStatus::INDEPENDENT_PROVIDER_CERTIFICATION}."
        output << "#"
        output << "#   ruby #{FILENAME} --port 9292"
        output << "#   ruby #{FILENAME} --help"
        output << "require \"digest\""
        output << "require \"json\""
        output << "require \"net/http\""
        output << "require \"openssl\""
        output << "require \"optparse\""
        output << "require \"socket\""
        output << "require \"uri\""
        output << ""
      end
    end
  end
end
