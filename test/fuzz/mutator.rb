# frozen_string_literal: true

require "date"
require "json"
require "yaml"

module PayCompilerFuzz
  # A single generated input: the bytes handed to the compiler plus the
  # provenance needed to reproduce it (base specification, seed, mutations).
  Sample = Data.define(:id, :seed, :base, :format, :mutations, :content) do
    def extension
      format == :json ? ".json" : ".yaml"
    end

    def describe
      "#{base} [#{format}] #{mutations.join(' + ')}"
    end
  end

  # Deterministic structural and textual mutator for OpenAPI documents.
  #
  # Every mutation is a pure function of (document, Random), and the Random is
  # seeded from the sample seed, so `Mutator.sample(base, seed: 7)` returns the
  # same bytes on every machine and on every run. That is what makes a fuzz
  # finding reproducible enough to hand to somebody as a bug report.
  class Mutator
    CANARIES = {
      header_example: "FUZZCANARY-HEADER-6f1a",
      property_example: "FUZZCANARY-PROPERTY-2b7c",
      property_default: "FUZZCANARY-DEFAULT-91de",
      body_example: "FUZZCANARY-BODY-04ac",
      scheme_extension: "FUZZCANARY-SCHEME-cc30",
    }.freeze

    # Values that look like credentials. They are planted in positions where a
    # careful specification carries a placeholder and a careless one a live key,
    # so invariant 7 can be checked against the generated artifacts.
    SECRET_KEYS = %w[api_secret password secret_key token private_key].freeze

    STRUCTURAL = %i[
      drop_required_key
      drop_random_key
      retype_to_number
      retype_to_string
      retype_to_array
      retype_to_null
      empty_container
      break_ref
      cyclic_ref
      recursive_schema
      self_ref
      external_ref
      yaml_timestamp
      giant_string
      deep_nesting
      weird_enum
      huge_enum
      negative_minimum
      fractional_minimum
      swapped_bounds
      unicode_description
      control_characters
      untemplated_path
      unknown_security_scheme
      version_swap
      drop_operation_id
      clone_operation_id
      paths_as_array
      response_key_shapes
      plant_secret
      numeric_keys
      nan_like_numbers
    ].freeze

    TEXTUAL = %i[
      duplicate_yaml_keys
      yaml_alias_bomb
      yaml_tag_injection
      tab_indentation
      truncate_bytes
      invalid_utf8
      bom_prefix
      null_bytes
    ].freeze

    ALL = (STRUCTURAL + TEXTUAL).freeze

    # Keys the OpenAPI object model requires. Removing one must produce a
    # diagnostic and never a NoMethodError deeper in the pipeline.
    REQUIRED_KEYS = %w[openapi info paths version title responses content schema type].freeze

    class << self
      # Builds one sample. `mutations` forces a specific mutation list, which is
      # how a corpus regression case pins an exact shape.
      def sample(base_path, seed:, count: nil, mutations: nil, format: nil)
        new(base_path, seed: seed).call(count: count, mutations: mutations, format: format)
      end
    end

    def initialize(base_path, seed:)
      @base_path = base_path
      @seed = seed
      @random = Random.new(seed)
    end

    def call(count: nil, mutations: nil, format: nil)
      document = load_base
      chosen = mutations&.map(&:to_sym) || pick_mutations(count)
      chosen_format = format || (@random.rand < 0.25 ? :json : :yaml)
      applied = []
      text = nil

      chosen.each do |name|
        if TEXTUAL.include?(name)
          text ||= serialize(document, chosen_format)
          text = send(name, text)
        else
          document = send(name, document)
        end
        applied << name
      end

      text ||= serialize(document, chosen_format)
      Sample.new(
        id: format("%<base>s-%<seed>05d", base: File.basename(@base_path, ".*"), seed: @seed),
        seed: @seed,
        base: File.basename(@base_path),
        format: chosen_format,
        mutations: applied,
        content: text,
      )
    end

    private

    attr_reader :random

    def load_base
      raw = File.read(@base_path, mode: "rb")
      YAML.safe_load(raw, aliases: true, permitted_classes: [Date, Time])
    end

    def serialize(document, format)
      format == :json ? JSON.pretty_generate(document) : YAML.dump(document)
    rescue StandardError
      # A mutation can build something Psych or JSON refuses to dump (NaN, a
      # recursive structure). Those are legitimate inputs too, so fall back to a
      # textual approximation instead of dropping the sample.
      document.inspect
    end

    def pick_mutations(count)
      wanted = count || (1 + random.rand(3))
      pool = ALL.dup
      Array.new(wanted) { pool.delete_at(random.rand(pool.length)) }.compact
    end

    # ---------------------------------------------------------------- helpers

    # Every container in the document, as an array of keys/indices. Bounded so a
    # 3 MB vendor specification does not turn one mutation into a full traversal.
    def nodes(document, limit: 4000)
      found = []
      stack = [[document, []]]
      until stack.empty? || found.length >= limit
        node, path = stack.pop
        found << [node, path]
        case node
        when Hash
          node.each { |key, value| stack << [value, path + [key]] if value.is_a?(Hash) || value.is_a?(Array) }
        when Array
          node.each_with_index { |value, index| stack << [value, path + [index]] if value.is_a?(Hash) || value.is_a?(Array) }
        end
      end
      found
    end

    def pick_node(document, &filter)
      candidates = nodes(document)
      candidates = candidates.select { |node, path| yield(node, path) } if filter
      return nil if candidates.empty?

      candidates[random.rand(candidates.length)]
    end

    def dig_parent(document, path)
      return [nil, nil] if path.empty?

      [path.length == 1 ? document : safe_dig(document, *path[0..-2]), path.last]
    end

    # Mutations are deliberately composable: an earlier mutation may have
    # changed any intermediate object into an array, scalar or nil. Hash#dig
    # raises when it encounters an Array with a String key, which would crash
    # the fuzz driver before the generated input reaches the compiler.
    def safe_dig(value, *path)
      path.each do |key|
        value = case value
                when Hash
                  value[key]
                when Array
                  return nil unless key.is_a?(Integer)

                  value[key]
                else
                  return nil
                end
      end
      value
    end

    def ensure_object(parent, key)
      value = parent[key]
      return value if value.is_a?(Hash)

      parent[key] = {}
    end

    def operations(document)
      paths = document["paths"]
      return [] unless paths.is_a?(Hash)

      paths.flat_map do |route, item|
        next [] unless item.is_a?(Hash)

        item.filter_map { |method, operation| [route, method, operation] if operation.is_a?(Hash) }
      end
    end

    def sample_from(list)
      list[random.rand(list.length)]
    end

    # ------------------------------------------------------- structural rules

    def drop_required_key(document)
      target = pick_node(document) do |node, _|
        node.is_a?(Hash) && node.keys.any? { |key| REQUIRED_KEYS.include?(key) }
      end
      return drop_random_key(document) unless target

      node = target[0]
      node.delete(sample_from(node.keys.select { |candidate| REQUIRED_KEYS.include?(candidate) }))
      document
    end

    def drop_random_key(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) && !node.empty? }
      target[0].delete(sample_from(target[0].keys)) if target
      document
    end

    def retype_to_number(document)
      replace_leaf(document) { random.rand(2).zero? ? -1 : 4.5 }
    end

    def retype_to_string(document)
      replace_leaf(document) { |value| "#{value}-as-a-string" }
    end

    def retype_to_array(document)
      target = pick_node(document) { |node, path| node.is_a?(Hash) && !path.empty? }
      return document unless target

      parent, key = dig_parent(document, target[1])
      parent[key] = [target[0]] if parent
      document
    end

    def retype_to_null(document)
      replace_leaf(document) { nil }
    end

    def replace_leaf(document)
      target = pick_node(document) do |node, _|
        node.is_a?(Hash) && node.any? { |_, value| !value.is_a?(Hash) && !value.is_a?(Array) }
      end
      return document unless target

      node = target[0]
      key = sample_from(node.keys.reject { |candidate| node[candidate].is_a?(Hash) || node[candidate].is_a?(Array) })
      node[key] = yield(node[key])
      document
    end

    def empty_container(document)
      target = pick_node(document) { |node, path| !path.empty? && (node.is_a?(Hash) || node.is_a?(Array)) }
      return document unless target

      parent, key = dig_parent(document, target[1])
      parent[key] = target[0].is_a?(Array) ? [] : {} if parent
      document
    end

    def break_ref(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) }
      target[0]["$ref"] = "#/components/schemas/NoSuchSchema#{random.rand(1000)}" if target
      document
    end

    def cyclic_ref(document)
      schemas = safe_dig(document, "components", "schemas")
      return break_ref(document) unless schemas.is_a?(Hash) && schemas.length >= 2

      first = sample_from(schemas.keys)
      second = sample_from(schemas.keys)
      schemas[first] = { "type" => "object", "properties" => { "next" => { "$ref" => "#/components/schemas/#{second}" } } }
      schemas[second] = { "type" => "object", "properties" => { "back" => { "$ref" => "#/components/schemas/#{first}" } } }
      document
    end

    # A schema that reaches itself through more than one property. Real vendor
    # specifications are full of these (Stripe's `error.payment_intent` chain,
    # tree-shaped metadata), and a depth-first walk that forgets it has already
    # visited a node recurses until the stack ends.
    def recursive_schema(document)
      components = ensure_object(document, "components")
      schemas = ensure_object(components, "schemas")
      schemas["FuzzNode"] = {
        "type" => "object",
        "properties" => {
          "label" => { "type" => "string" },
          "parent" => { "$ref" => "#/components/schemas/FuzzNode" },
          "sibling" => { "$ref" => "#/components/schemas/FuzzNode" },
        },
      }
      operations(document).each do |_, _, operation|
        schema = safe_dig(operation, "requestBody", "content", "application/json", "schema")
        ensure_object(schema, "properties")["metadata"] = { "$ref" => "#/components/schemas/FuzzNode" } if schema.is_a?(Hash)
        responses = operation["responses"]
        next unless responses.is_a?(Hash)

        responses.each_value do |response|
          body = response.is_a?(Hash) ? safe_dig(response, "content", "application/json", "schema") : nil
          ensure_object(body, "properties")["tree"] = { "$ref" => "#/components/schemas/FuzzNode" } if body.is_a?(Hash)
        end
      end
      document
    end

    # An unquoted YAML timestamp or date. Psych turns it into a Time/Date object
    # before the compiler ever sees it, which is a different problem from a
    # hostile `!ruby/object` tag.
    def yaml_timestamp(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) && !node.empty? }
      return document unless target

      target[0]["example"] = sample_from([
        Time.at(1_700_000_000).utc,
        Date.new(2026, 4, 6),
      ])
      document
    end

    def self_ref(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) }
      target[0]["$ref"] = sample_from(["#/", "#", "#/paths", ""]) if target
      document
    end

    def external_ref(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) }
      candidates = [
        "https://example.invalid/remote.yaml#/components/schemas/A",
        "../../../../../../etc/passwd",
        "file:///etc/hosts",
        "other.yaml#/components/schemas/A",
      ]
      target[0]["$ref"] = sample_from(candidates) if target
      document
    end

    def giant_string(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) && !node.empty? }
      target[0]["description"] = "A" * 60_000 if target
      document
    end

    def deep_nesting(document)
      depth = 120 + random.rand(200)
      nested = { "type" => "string" }
      depth.times { nested = { "type" => "object", "properties" => { "child" => nested } } }
      components = ensure_object(document, "components")
      ensure_object(components, "schemas")["FuzzDeep"] = nested
      operations(document).each do |_, _, operation|
        body = safe_dig(operation, "requestBody", "content", "application/json")
        body["schema"] = { "$ref" => "#/components/schemas/FuzzDeep" } if body.is_a?(Hash)
      end
      document
    end

    def weird_enum(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) && node["type"] == "string" } ||
        pick_node(document) { |node, _| node.is_a?(Hash) }
      return document unless target

      choices = [
        [],
        [nil],
        ["a", "a", "a"],
        [1, "1", true, nil],
        [{ "nested" => "object" }],
        ["", " ", "\t"],
      ]
      target[0]["enum"] = sample_from(choices)
      document
    end

    def huge_enum(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) && node["type"] == "string" }
      target[0]["enum"] = Array.new(2000) { |index| "value_#{index}" } if target
      document
    end

    def negative_minimum(document)
      numeric_bound(document, "minimum", -1 * (1 + random.rand(10**12)))
    end

    def fractional_minimum(document)
      numeric_bound(document, "minimum", random.rand * 0.0001)
    end

    def swapped_bounds(document)
      numeric_bound(numeric_bound(document, "minimum", 10_000), "maximum", 1)
    end

    def numeric_bound(document, key, value)
      target = pick_node(document) { |node, _| node.is_a?(Hash) && %w[integer number].include?(node["type"]) } ||
        pick_node(document) { |node, _| node.is_a?(Hash) }
      target[0][key] = value if target
      document
    end

    def unicode_description(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) && !node.empty? }
      text = "сумма в копейках \u{1F4B8} ​﻿ ẗëṡẗ ́́́ " \
        "<script>alert(1)</script> #{'\\' * 8} \"'`$(){}[]"
      target[0]["description"] = text if target
      document
    end

    def control_characters(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) && !node.empty? }
      target[0]["description"] = "line\u0000null\u0007bell\u001Bescape\u007Fdel\r\nCRLF\u0085NEL" if target
      document
    end

    def untemplated_path(document)
      paths = document["paths"]
      return document unless paths.is_a?(Hash)

      paths["/fuzz/{missing_param}/{}/{ }"] = {
        "get" => {
          "operationId" => "fuzzUntemplated",
          "responses" => { "200" => { "description" => "ok" } },
        },
      }
      document
    end

    def unknown_security_scheme(document)
      operations(document).each do |_, _, operation|
        operation["security"] = [{ "NoSuchScheme#{random.rand(100)}" => [] }, {}]
      end
      document["security"] = [{ "AlsoMissing" => ["write"] }]
      document
    end

    def version_swap(document)
      document["openapi"] = sample_from(["2.0", "3", 3.0, "3.2.0", "4.0.0", nil, "", "３.０.０", { "major" => 3 }])
      document["swagger"] = "2.0" if document["openapi"] == "2.0"
      document
    end

    def drop_operation_id(document)
      operations(document).each { |_, _, operation| operation.delete("operationId") }
      document
    end

    def clone_operation_id(document)
      operations(document).each { |_, _, operation| operation["operationId"] = "collidingOperation" }
      document
    end

    def paths_as_array(document)
      document["paths"] = [document["paths"]].compact
      document
    end

    def response_key_shapes(document)
      operations(document).each do |_, _, operation|
        responses = operation["responses"]
        next unless responses.is_a?(Hash)

        operation["responses"] = responses.transform_keys do |key|
          sample_from([key.to_s, key.to_s.to_i, "2XX", "default", "0", "", "20x"])
        end
      end
      document
    end

    # Plants credential-shaped values where a generator might copy them into an
    # artifact. Checked by invariant 7.
    def plant_secret(document)
      operations(document).each do |_, _, operation|
        schema = safe_dig(operation, "requestBody", "content", "application/json", "schema")
        next unless schema.is_a?(Hash)

        properties = ensure_object(schema, "properties")
        SECRET_KEYS.each_with_index do |key, index|
          properties[key] = {
            "type" => "string",
            "example" => index.even? ? CANARIES[:property_example] : CANARIES[:body_example],
            "default" => CANARIES[:property_default],
          }
        end
        (operation["parameters"] ||= []) << {
          "name" => "X-Fuzz-Key",
          "in" => "header",
          "schema" => { "type" => "string", "example" => CANARIES[:header_example] },
        }
        body = safe_dig(operation, "requestBody", "content", "application/json")
        body["example"] = SECRET_KEYS.to_h { |key| [key, CANARIES[:body_example]] } if body.is_a?(Hash)
      end
      components = ensure_object(document, "components")
      ensure_object(components, "securitySchemes")["FuzzKey"] = {
        "type" => "apiKey",
        "in" => "header",
        "name" => "X-Fuzz-Key",
        "x-example" => CANARIES[:scheme_extension],
      }
      document
    end

    def numeric_keys(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) && !node.empty? }
      return document unless target

      node = target[0]
      node[random.rand(1000)] = node.delete(sample_from(node.keys))
      document
    end

    def nan_like_numbers(document)
      target = pick_node(document) { |node, _| node.is_a?(Hash) }
      target[0]["minimum"] = sample_from([".inf", "-.inf", ".nan", 10**40, -(10**40)]) if target
      document
    end

    # ---------------------------------------------------------- textual rules

    def duplicate_yaml_keys(text)
      lines = text.lines
      return text if lines.length < 4

      index = 1 + random.rand(lines.length - 2)
      return text unless lines[index].include?(":")

      lines.insert(index + 1, lines[index])
      lines.join
    end

    def yaml_alias_bomb(text)
      header = <<~YAML
        x-fuzz-bomb:
          a: &a ["lol","lol","lol","lol","lol","lol","lol","lol","lol"]
          b: &b [*a,*a,*a,*a,*a,*a,*a,*a,*a]
          c: &c [*b,*b,*b,*b,*b,*b,*b,*b,*b]
          d: &d [*c,*c,*c,*c,*c,*c,*c,*c,*c]
          e: &e [*d,*d,*d,*d,*d,*d,*d,*d,*d]
          f: [*e,*e,*e,*e,*e,*e,*e,*e,*e]
      YAML
      "#{header}#{text}"
    end

    def yaml_tag_injection(text)
      "x-fuzz-tag: !ruby/object:Gem::Requirement\n  requirements: !ruby/object:File {}\n#{text}"
    end

    def tab_indentation(text)
      text.b.gsub(/^( {2,})/n) { "\t".b * (Regexp.last_match(1).length / 2) }
    end

    def truncate_bytes(text)
      return text if text.bytesize < 40

      text.byteslice(0, 20 + random.rand(text.bytesize - 20)).to_s
    end

    def invalid_utf8(text)
      bytes = text.dup.b
      position = random.rand([bytes.bytesize - 1, 1].max)
      bytes.setbyte(position, 0xFF)
      bytes.setbyte([position + 1, bytes.bytesize - 1].min, 0xFE)
      bytes
    end

    def bom_prefix(text)
      "\xEF\xBB\xBF".b + text.b
    end

    def null_bytes(text)
      text.sub("\n", "\u0000\n")
    end
  end
end
