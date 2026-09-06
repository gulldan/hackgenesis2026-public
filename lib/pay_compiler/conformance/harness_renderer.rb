# frozen_string_literal: true

require "bigdecimal"
require_relative "../emission/line_writer"
require_relative "../emission/support"
require_relative "emitter_output"
require_relative "mock_server_renderer"
require_relative "harness/base_service_emitter"
require_relative "harness/configuration_emitter"
require_relative "harness/errors_emitter"
require_relative "harness/header_emitter"
require_relative "harness/http_client_emitter"
require_relative "harness/operation_double_emitter"
require_relative "harness/result_emitter"
require_relative "harness/sample_constants_emitter"
require_relative "harness/sample_data"

module PayCompiler
  module Conformance
    # Renders `conformance/platform_contract.rb`: the pieces of the Space
    # Payments platform that the generated service inherits but that do not
    # exist outside it. The generated service must load against this file
    # without a single edit, so every name here is taken from the target
    # profile contract and from what the emitted Ruby actually calls.
    class HarnessRenderer
      def initialize(context)
        @context = context
        @output = EmitterOutput.new(Emission::LineWriter.new)
        @data = Harness::SampleData.new(context: context, registry: SpecTools.registry(context))
      end

      def render
        Harness::HeaderEmitter.new(context: context, output: output).emit
        output << "module Provider"
        Harness::ErrorsEmitter.new(output).emit
        Harness::ResultEmitter.new(output).emit
        Harness::HttpClientEmitter.new(output).emit
        Harness::BaseServiceEmitter.new(output, helpers: context.callback_transition_helpers).emit
        Harness::SampleConstantsEmitter.new(context: context, data: data, output: output).emit
        Harness::OperationDoubleEmitter.new(output).emit
        Harness::ConfigurationEmitter.new(context: context, data: data, output: output).emit
        output << "end"
        output.to_s
      end

      private

      attr_reader :context, :data, :output
    end
  end
end
