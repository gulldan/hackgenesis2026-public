# frozen_string_literal: true

module PayCompiler
  module Emission
    module HtmlReport
      class FragmentRenderer
        def initialize(document)
          @document = document
        end

        def render(fragment)
          document.line("<div class=\"frag scroll\">")
          fragment[:rows].each do |row|
            if row[:number]
              document.line("<div class=\"fl\"><span class=\"no\">#{document.h(row[:number])}</span><span class=\"tx\">#{document.h(row[:text])}</span></div>")
            else
              document.line("<div class=\"fl elide\"><span class=\"no\">·</span><span class=\"tx\">#{document.h(row[:text])}</span></div>")
            end
          end
          document.line("</div>")
        end

        private

        attr_reader :document
      end
    end
  end
end
