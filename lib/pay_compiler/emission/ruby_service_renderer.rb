# frozen_string_literal: true

require_relative "line_writer"
require_relative "ruby_service/callback_emitter"
require_relative "ruby_service/contracts_emitter"
require_relative "ruby_service/definitions_emitter"
require_relative "ruby_service/http_emitter"
require_relative "ruby_service/payload_emitter"
require_relative "ruby_service/response_emitter"
require_relative "ruby_service/result_emitter"

module PayCompiler
  module Emission
    RenderedRuby = Struct.new(:content, :mappings, keyword_init: true)

    class RubyServiceRenderer
      PUBLIC_EMITTERS = [
        RubyService::DefinitionsEmitter,
        RubyService::ContractsEmitter
      ].freeze
      PRIVATE_EMITTERS = [
        RubyService::PayloadEmitter,
        RubyService::ResponseEmitter,
        RubyService::HttpEmitter,
        RubyService::CallbackEmitter,
        RubyService::ResultEmitter
      ].freeze

      def initialize(context)
        @context = context
        @writer = LineWriter.new
      end

      def render
        emit(PUBLIC_EMITTERS)
        writer << "  private"
        writer << ""
        emit(PRIVATE_EMITTERS)
        writer << "end"

        RenderedRuby.new(content: writer.to_s, mappings: writer.mappings.freeze).freeze
      end

      private

      attr_reader :context, :writer

      def emit(emitter_classes)
        emitter_classes.each do |emitter_class|
          emitter_class.new(context: context, writer: writer).emit
        end
      end
    end
  end
end
