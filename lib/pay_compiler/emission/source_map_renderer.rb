# frozen_string_literal: true

require_relative "support"

module PayCompiler
  module Emission
    class SourceMapRenderer
      VERSION = 1

      def initialize(context, mappings)
        @context = context
        @mappings = mappings
      end

      def render
        Support.json(
          "version" => VERSION,
          "provider" => context.provider_name,
          "generated_file" => context.service_filename,
          "source_file" => context.source_path,
          "spec_digest" => context.spec_digest,
          "mappings" => mappings.sort_by { |mapping| [mapping.dig("generated", "start_line"), mapping["symbol"]] }
        )
      end

      private

      attr_reader :context, :mappings
    end
  end
end
