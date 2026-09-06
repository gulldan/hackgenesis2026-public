# frozen_string_literal: true

require "bigdecimal"
require "uri"
require_relative "line_writer"
require_relative "schema_examples"
require_relative "support"

module PayCompiler
  module Emission
    class RSpecRenderer
      Example = Struct.new(:group, :description, :origin, :body, :fact, keyword_init: true)

      CHECK_CONDITIONS = "#check_conditions"
      CREATE_REQUEST = "#create_request"
      FETCH_STATUS = "#fetch_status"
      PROCESS_CALLBACK = "#process_callback"
      SIGNATURE = "callback signature verification"
      MONEY = "money conversion"
      VOCABULARY = "provider status vocabulary"
      ORDERING = "callback ordering"

      GROUP_ORDER = [
        CHECK_CONDITIONS, CREATE_REQUEST, FETCH_STATUS, PROCESS_CALLBACK,
        SIGNATURE, MONEY, VOCABULARY, ORDERING
      ].freeze

      SAMPLE_AMOUNT = "19.99"
      UNDECLARED_STATUSES = [503, 504, 502, 500, 599].freeze
      UNMAPPED_PROVIDER_STATUS = "paycompiler_unmapped_status"
      FINAL_STATUSES = %w[approved rejected].freeze
      NON_FINAL_STATUS = "in_progress"
      HMAC_SHA256 = /\Ahmac[-_]?sha[-_]?256\z/
      LINE_BUDGET = 92
    end
  end
end

require_relative "rspec_renderer/fixture_builder"
require_relative "rspec_renderer/provenance_resolver"
require_relative "rspec_renderer/literal_support"
require_relative "rspec_renderer/switch_example_builder"
require_relative "rspec_renderer/callback_example_builder"
require_relative "rspec_renderer/money_example_builder"
require_relative "rspec_renderer/file_emitter"

module PayCompiler
  module Emission
    class RSpecRenderer
      def initialize(context)
        @context = context
        @fixtures = RSpecFixtureBuilder.new(context)
        @origins = RSpecProvenanceResolver.new(context)
        @literals = RSpecLiteralSupport.new(context)
        @switch_examples = RSpecSwitchExampleBuilder.new(
          context, fixtures: fixtures, origins: origins, literals: literals
        )
        @callback_examples = RSpecCallbackExampleBuilder.new(
          context, fixtures: fixtures, origins: origins, literals: literals
        )
        @money_examples = RSpecMoneyExampleBuilder.new(
          context, fixtures: fixtures, origins: origins, literals: literals
        )
      end

      def filename
        "#{context.provider_slug}_service_spec.rb"
      end

      def examples
        @examples ||= (
          switch_examples.guard_examples +
          switch_examples.create_examples +
          switch_examples.fetch_examples +
          callback_examples.callback_examples +
          callback_examples.signature_examples +
          money_examples.money_examples +
          callback_examples.status_examples +
          callback_examples.ordering_examples
        ).freeze
      end

      def operation_attributes
        fixtures.operation_attributes
      end

      def expected_request_payload
        fixtures.expected_request_payload
      end

      def render
        RSpecFileEmitter.new(
          context, examples: examples, fixtures: fixtures, literals: literals
        ).render
      end

      private

      attr_reader :context, :fixtures, :origins, :literals,
        :switch_examples, :callback_examples, :money_examples
    end
  end
end
