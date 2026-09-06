# frozen_string_literal: true

module PayCompiler
  module Conformance
    module MockServer
      class RoutesEmitter
        def initialize(routes:, output:)
          @routes = routes
          @output = output
        end

        def emit
          output << "  ROUTES = ["
          routes.each { |route| emit_route(route) }
          output << "  ].freeze"
          output << ""
        end

        private

        attr_reader :routes, :output

        def emit_route(route)
          output << "    {"
          output << "      \"operation_id\" => #{output.ruby(route["operation_id"])},"
          output << "      \"role\" => #{output.ruby(route["role"])},"
          output << "      \"method\" => #{output.ruby(route["method"])},"
          output << "      \"path\" => #{output.ruby(route["path"])},"
          output << "      \"pattern\" => Regexp.new(#{output.ruby(route["pattern"])}),"
          output << "      \"params\" => #{route["params"].inspect},"
          output << "      \"authenticated\" => #{route["authenticated"]},"
          output << "      \"success_code\" => #{route["success_code"]},"
          output << "      \"success_headers\" => #{output.literal(route["success_headers"], 3)},"
          output << "      \"status_path\" => #{output.ruby_or_nil(route["status_path"])},"
          output << "      \"identifier_path\" => #{output.ruby_or_nil(route["identifier_path"])},"
          output << "      \"platform_id_path\" => #{output.ruby_or_nil(route["platform_id_path"])},"
          output << "      \"amount_path\" => #{output.ruby_or_nil(route["amount_path"])},"
          output << "      \"currency_path\" => #{output.ruby_or_nil(route["currency_path"])},"
          output << "      \"request_media_type\" => #{output.ruby_or_nil(route["request_media_type"])},"
          output << "      \"request_schema\" => #{output.literal(route["request_schema"], 3)},"
          output << "      \"success_body\" => #{output.literal(route["success_body"], 3)}"
          output << "    },"
        end
      end
    end
  end
end
