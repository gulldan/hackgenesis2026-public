# frozen_string_literal: true

require_relative "../emission/line_writer"
require_relative "../emission/schema_examples"
require_relative "../emission/support"
require_relative "mock_server_renderer"
require_relative "runner/document"
require_relative "runner/prelude_renderer"
require_relative "runner/lifecycle_checks"
require_relative "runner/seeded_checks"
require_relative "runner/scenario_renderer"

module PayCompiler
  module Conformance
    class RunnerRenderer
      def initialize(context)
        @document = Runner::Document.new(context)
        @prelude = Runner::PreludeRenderer.new(@document)
        @lifecycle_checks = Runner::LifecycleChecks.new(@document)
        @seeded_checks = Runner::SeededChecks.new(@document, lifecycle_checks: @lifecycle_checks)
        @scenario = Runner::ScenarioRenderer.new(
          @document,
          lifecycle_checks: @lifecycle_checks,
          seeded_checks: @seeded_checks
        )
      end

      def render
        prelude.render
        scenario.render
        document.writer.to_s
      end

      private

      attr_reader :document, :prelude, :scenario
    end
  end
end
