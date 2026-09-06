# frozen_string_literal: true

module PayCompiler
  module MediaTypes
    module_function

    FORM = "application/x-www-form-urlencoded"

    def json?(media_type)
      normalized = normalize(media_type)
      normalized == "application/json" ||
        normalized == "application/*+json" ||
        normalized.match?(%r{\A[^/\s]+/[^/\s]+\+json\z})
    end

    def form?(media_type)
      normalize(media_type) == FORM
    end

    # Request bodies the generated service serializes itself. Responses stay
    # JSON-only: nothing here parses a form-encoded or XML reply.
    def request_supported?(media_type)
      json?(media_type) || form?(media_type)
    end

    def preferred(content)
      return unless content.is_a?(Hash) && !content.empty?

      content.keys.min_by do |key|
        normalized = normalize(key)
        [rank(normalized), normalized, key.to_s]
      end
    end

    def preferred_json(content)
      selected = preferred(content)
      selected if json?(selected)
    end

    def normalize(media_type)
      media_type.to_s.split(";", 2).first.to_s.strip.downcase
    end

    def rank(normalized)
      return 0 if normalized == "application/json"
      return 1 if normalized == "application/*+json"
      return 2 if json?(normalized)
      return 3 if form?(normalized)

      4
    end
    private_class_method :rank
  end
end
