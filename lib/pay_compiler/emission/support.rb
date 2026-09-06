# frozen_string_literal: true

require "bigdecimal"
require "json"
require_relative "credential_source_redactor"

module PayCompiler
  module Emission
    # Small conversion helpers shared by the emitters. They intentionally accept
    # hashes and regular Ruby objects so the backend does not depend on the IR's
    # concrete implementation.
    module Support
      module_function

      SCALAR_CLASSES = [NilClass, TrueClass, FalseClass, Integer, Float].freeze

      def read(value, *keys, default: nil)
        return default if value.nil?

        keys.each do |key|
          if value.is_a?(Hash)
            return value[key] if value.key?(key)

            string_key = key.to_s
            return value[string_key] if value.key?(string_key)

            symbol_key = string_key.to_sym
            return value[symbol_key] if value.key?(symbol_key)
          elsif value.respond_to?(key)
            callable = Object.instance_method(:method).bind_call(value, key)
            return value.public_send(key) if callable.arity.zero?
          end
        rescue NameError
          next
        end

        default
      end

      # A platform source path as the field mappings spell it: the leading
      # `operation` holder dropped, separators normalized to dots.
      def normalize_source_path(value)
        value.to_s.sub(/\Aoperation\.?/, "").tr("/", ".").gsub(/\A\.+|\.+\z/, "")
      end

      def plain(value, seen = {})
        return value.dup if value.is_a?(String)
        return value if SCALAR_CLASSES.any? { |klass| value.is_a?(klass) }
        return value.to_s("F") if value.is_a?(BigDecimal)
        return value.to_s if value.is_a?(Symbol)

        object_id = value.object_id
        return "[recursive]" if seen[object_id]

        seen[object_id] = true
        result = case value
                 when Array
                   value.map { |item| plain(item, seen) }
                 when Hash
                   value.each_with_object({}) do |(key, item), output|
                     output[key.to_s] = plain(item, seen)
                   end
                 else
                   if value.respond_to?(:to_h)
                     plain(value.to_h, seen)
                   elsif value.respond_to?(:iso8601)
                     value.iso8601
                   else
                     value.to_s
                   end
                 end
        seen.delete(object_id)
        result
      end

      def canonical(value)
        case value
        when Hash
          value.keys.map(&:to_s).sort.each_with_object({}) do |key, output|
            original_key = value.key?(key) ? key : value.keys.find { |candidate| candidate.to_s == key }
            output[key] = canonical(value[original_key])
          end
        when Array
          value.map { |item| canonical(item) }
        else
          value
        end
      end

      def json(value)
        JSON.pretty_generate(canonical(plain(value))) << "\n"
      end

      # The marker a redacted value is replaced by. It is a constant rather
      # than an empty string on purpose: a reader of fixtures.json has to be
      # able to tell "the compiler removed this" from "the provider documents
      # an empty value here", and a diff of two artifacts has to stay stable.
      REDACTED = "[REDACTED]"

      # Words that name a credential outright: whatever the field holds, the
      # value *is* the secret.
      CREDENTIAL_NOUNS = %w[
        secret secrets password passwords passwd pwd passphrase credential credentials
        apikey privatekey authorization proxyauthorization cookie setcookie cvv cvc cvn pin otp
      ].freeze

      # Words that name a credential only when nothing else says otherwise. A
      # `token` and a `key` are equally at home naming a bearer credential and
      # naming a surrogate identifier the provider issues and echoes back.
      #
      # `signature` is deliberately absent: a signature is what a credential
      # produces, not the credential, and publishing one leaks no key.
      AMBIGUOUS_NOUNS = %w[token key].freeze

      PERSONAL_DATA_NOUNS = %w[
        pan cardpan cardnumber paymentcardnumber primaryaccountnumber cardholder cardholdername
        holdername accountname accountholder firstname lastname fullname givenname familyname
        email phone mobile address billingaddress shippingaddress residentialaddress postaladdress
        street postcode postalcode zipcode birthdate dateofbirth dob accountnumber bankaccountnumber iban
      ].freeze

      PRIVATE_SCHEMA_FORMATS = %w[
        email idn-email phone tel iban pan card-number credit-card
      ].freeze

      ADDRESS_CONTEXTS = %w[
        address billingaddress shippingaddress residentialaddress postaladdress
      ].freeze

      CARD_CONTEXTS = %w[
        card cards carddata carddetails paymentcard creditcard
      ].freeze

      PERSON_CONTEXTS = %w[
        cardholder holder accountholder owner customer payer payee beneficiary recipient contact person
      ].freeze

      PERSON_VALUE_NOUNS = %w[
        name firstname lastname fullname givenname familyname email phone mobile birthdate dateofbirth dob
      ].freeze

      ACCOUNT_CONTEXTS = %w[
        account bankaccount bankdetails bankingdetails
      ].freeze

      REFERENCE_VALUE_NOUNS = %w[
        id identifier reference token
      ].freeze

      PAN_DIGIT_RANGE = (13..19)
      PAN_CANDIDATE = /(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)/
      AUTHORIZATION_VALUE = /(\b(?:Authorization|Proxy-Authorization)\s*[:=]\s*)(?:Basic|Bearer|DPoP)\s+[^\s,;]+/i
      NAMED_CREDENTIAL_VALUE = /(\b(?:api[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret|password|passwd|private[_-]?key)\s*[:=]\s*)[^\s,;]+/i
      LIVE_SECRET_VALUE = /\b(?:sk|rk)_(?:live|prod)_[A-Za-z0-9_-]{8,}\b/i
      URI_USERINFO = %r{(\bhttps?://)[^/\s:@]+:[^/\s@]+@}i
      PRIVATE_KEY_BLOCK = /-----BEGIN [^-\r\n]*PRIVATE KEY-----.*?-----END [^-\r\n]*PRIVATE KEY-----/m

      # ...so the qualifier in front decides. A resource qualifier makes the
      # name a reference to something the provider issued rather than a
      # credential: `card_token` is what the merchant stores instead of a PAN,
      # and `idempotency_key` is a request identifier the platform generates.
      # Both belong in a fixture; neither is a secret.
      REFERENCE_QUALIFIERS = %w[
        card payment payout charge refund source instrument account customer merchant
        order transaction transfer trans device external partner public confirmation
        idempotency idempotence correlation request trace routing sort bank branch
      ].freeze

      # Suffixes that name the shape of a value rather than the value. They are
      # stripped before the head noun is read, so `secret_value` is still a
      # secret and `cvc_result_raw` is still a result.
      TRANSPARENT_SUFFIXES = %w[value values data string text raw hex b64 base64 encoded].freeze

      # Whether a field of this name holds a credential.
      #
      # A name denotes what its head noun says, and the qualifier in front
      # narrows it, so the rule reads both. `password` and `api_secret` are
      # credentials by their head alone. `access_token` and `private_key` have
      # an ambiguous head and no qualifier that says otherwise, so they are
      # credentials too. `card_token`, `public_key` and `idempotency_key` name
      # a reference to something the provider or the platform issued, and a
      # reference belongs in a fixture: redacting it would break the generated
      # conformance run without protecting anything. `cvc_result` is a result.
      #
      # An unrecognised qualifier leaves an ambiguous head as it started - a
      # credential - because a leaked secret costs more than a redacted
      # identifier. Every list above is a vocabulary, meant to be extended.
      def sensitive_name?(name)
        words = snake_case(name).split("_").reject(&:empty?)
        words = words[0..-2] while words.length > 1 && TRANSPARENT_SUFFIXES.include?(words.last)
        return false if words.empty?

        head = words.last
        return true if CREDENTIAL_NOUNS.include?(head)
        return false unless AMBIGUOUS_NOUNS.include?(head)

        qualifiers = words[0..-2]
        return true if qualifiers.empty?

        qualifiers.none? { |word| REFERENCE_QUALIFIERS.include?(word) }
      end

      def personal_data_name?(name)
        words = snake_case(name).split("_").reject(&:empty?)
        compact = words.join
        PERSONAL_DATA_NOUNS.include?(compact) ||
          words.last == "address" ||
          (words.include?("card") && (words.include?("number") || words.include?("holder"))) ||
          (words.include?("account") && words.include?("number"))
      end

      # Field names such as `number`, `holder` and `line1` are ambiguous by
      # themselves, but not below a `card` or `billing_address` object. Keep
      # the whole path so an innocuous leaf cannot hide payment data merely by
      # nesting it one level deeper.
      def personal_data_path?(path)
        names = Array(path).map { |part| snake_case(part) }.reject(&:empty?)
        return false if names.empty?
        return true if personal_data_name?(names.last)

        leaf_words = names.last.split("_")
        leaf = leaf_words.join
        ancestors = names[0...-1].map { |name| name.delete("_") }
        return true if (ancestors & ADDRESS_CONTEXTS).any? && !schema_descriptor_name?(leaf)
        return true if (ancestors & CARD_CONTEXTS).any? && %w[number pan holder holdername name cardholder].include?(leaf)
        return true if (ancestors & PERSON_CONTEXTS).any? && (leaf_words & PERSON_VALUE_NOUNS).any?
        return true if (ancestors & ACCOUNT_CONTEXTS).any? && %w[number iban holder holdername name].include?(leaf)

        false
      end

      def personal_data_schema?(schema)
        return false unless schema.is_a?(Hash)

        format = read(schema, :format).to_s.downcase
        PRIVATE_SCHEMA_FORMATS.include?(format) ||
          read(schema, :"x-pii", default: false) == true ||
          read(schema, :"x-personal-data", default: false) == true ||
          read(schema, :"x-pci", default: false) == true
      end

      # A valid Luhn sequence of PAN length is treated as card data unless the
      # field explicitly says it is a surrogate id/reference/token. This
      # catches provider schemas that use a generic name such as `number`
      # without rewriting long provider identifiers by accident.
      def pan_candidate?(value, path = [])
        return false unless value.is_a?(String) || value.is_a?(Integer)
        return false if reference_value_path?(path)

        text = value.to_s
        return false unless text.match?(/\A\d(?:[ -]?\d)*\z/)

        digits = text.delete(" -")
        PAN_DIGIT_RANGE.cover?(digits.length) && luhn_valid?(digits)
      end

      def sanitize_text(value, path = [])
        text = value.to_s.gsub(PRIVATE_KEY_BLOCK, REDACTED)
          .gsub(AUTHORIZATION_VALUE, "\\1#{REDACTED}")
          .gsub(NAMED_CREDENTIAL_VALUE, "\\1#{REDACTED}")
          .gsub(LIVE_SECRET_VALUE, REDACTED)
          .gsub(URI_USERINFO, "\\1#{REDACTED}@")
        text.gsub(PAN_CANDIDATE) do |candidate|
          pan_candidate?(candidate, path) ? synthesize_pan_shape(candidate) : candidate
        end
      end

      # A `key: value` assignment in the specification's own text. The line is
      # matched, not parsed: `api_secret: sk_live_x` and `"api_secret":
      # "sk_live_x",` are the same assignment in two syntaxes, and everything
      # around the value - indentation, list dash, quoting, trailing comma - is
      # kept so a redacted excerpt still reads as the file it came from.
      SOURCE_ASSIGNMENT = /\A(\s*(?:-\s+)?"?)([A-Za-z0-9_.\-]+)("?\s*:\s*)(\S.*?)(,?\s*)\z/
      SOURCE_KEY = /\A\s*(?:-\s+)?"?([A-Za-z0-9_.\-]+)"?\s*:/
      SOURCE_ITEM = /\A(\s*-\s+)(\S.*?)(,?\s*)\z/
      JSON_PAIR = /"([A-Za-z0-9_.\-]{1,64})"(\s*:\s*)"((?:[^"\\]|\\.)*)"/

      # The members that carry a value rather than describe one. A secret in a
      # specification is always one of these: the `type` of `api_secret` is not
      # a secret, its `example` is. `x-example` is where an OpenAPI 3.0 vendor
      # puts the example a parameter object has no member for.
      VALUE_MEMBERS = %w[example examples default const value enum x-example].freeze

      # The specification's own text, with every credential value replaced.
      #
      # The report quotes the specification as evidence, so a value that must
      # not reach a fixture must not reach an excerpt either - and the key that
      # names a credential is often not on the line that carries it:
      #
      #   api_secret:
      #     type: string
      #     example: sk_live_abcdef
      #
      # Nesting is therefore read from the indentation, which YAML and
      # pretty-printed JSON state the same way, and inside a credential the
      # members that carry a value are redacted while the ones that describe
      # its shape are left alone, so the excerpt still shows what it is for.
      def redact_source_lines(lines)
        lines = CredentialSourceRedactor.call(Array(lines).join("\n")).split("\n", -1)
        private_schema_lines = private_schema_line_indexes(lines)
        stack = []
        lines.map.with_index do |line, index|
          indent = line[/\A[ \t]*/].length
          inline_private_schema = inline_private_schema?(line)
          assignment = SOURCE_ASSIGNMENT.match(line)
          if inline_private_schema &&
              (line.scan(JSON_PAIR).length > 1 || (assignment && !private_schema_indicator?(assignment[2], assignment[4])))
            next redact_source_value(line)
          end

          # A sequence entry belongs to the key at its own indentation: YAML
          # lets `- item` sit level with the `enum:` that owns it.
          entry = SOURCE_ITEM.match?(line)
          stack.pop while stack.any? && (entry ? stack.last[:indent] > indent : stack.last[:indent] >= indent)
          key = line[SOURCE_KEY, 1]
          path = stack.filter_map { |frame| frame[:key] }
          current_path = key ? path + [key] : path
          under_secret = stack.any? { |frame| frame[:secret] }
          under_value = stack.any? { |frame| frame[:value] }
          if key
            stack.push(
              indent: indent,
              key: key,
              secret: under_secret || sensitive_name?(key) || personal_data_path?(current_path),
              value: under_value || VALUE_MEMBERS.include?(key)
            )
          end

          protected_schema = under_secret || private_schema_lines[index]
          if protected_schema && (under_value || VALUE_MEMBERS.include?(key.to_s))
            redact_source_value(line)
          else
            redact_source_line(
              line,
              private_schema: private_schema_lines[index],
              path: current_path
            )
          end
        end
      end

      def private_schema_line_indexes(lines)
        parents = {}
        scope_ends = {}
        stack = []
        lines.each_with_index do |line, index|
          next if line.strip.empty?

          indent = line[/\A[ \t]*/].length
          while stack.any? && stack.last[:indent] >= indent
            frame = stack.pop
            scope_ends[frame[:index]] ||= index
          end
          parents[index] = stack.last&.fetch(:index)
          stack << { indent: indent, index: index } if line[SOURCE_KEY, 1]
        end
        stack.each { |frame| scope_ends[frame[:index]] = lines.length }

        boundaries = Array.new(lines.length + 1, 0)
        lines.each_with_index do |line, index|
          assignment = SOURCE_ASSIGNMENT.match(line)
          next unless assignment && private_schema_indicator?(assignment[2], assignment[4])

          parent_index = parents[index]
          start_index = parent_index || 0
          end_index = parent_index ? scope_ends.fetch(parent_index, lines.length) : lines.length
          boundaries[start_index] += 1
          boundaries[end_index] -= 1
        end

        active = 0
        Array.new(lines.length) do |index|
          active += boundaries[index]
          active.positive?
        end
      end

      def source_scalar(value)
        value.to_s.strip.delete_suffix(",").strip.sub(/\A([\"'])(.*)\1\z/, '\\2')
      end

      def private_schema_indicator?(key, value)
        name = key.to_s.downcase
        scalar = source_scalar(value).downcase
        return ["password", *PRIVATE_SCHEMA_FORMATS].include?(scalar) if name == "format"

        %w[x-pii x-personal-data x-pci].include?(name) && scalar == "true"
      end

      def inline_private_schema?(line)
        text = line.to_s
        protected_format = ["password", *PRIVATE_SCHEMA_FORMATS].any? do |format|
          text.match?(/(?:\"format\"|\bformat)\s*:\s*(?:\"#{Regexp.escape(format)}\"|'#{Regexp.escape(format)}'|#{Regexp.escape(format)}\b)/i)
        end
        protected_format || text.match?(/(?:\"x-(?:pii|personal-data|pci)\"|\bx-(?:pii|personal-data|pci))\s*:\s*(?:true\b)/i)
      end

      # One line, redacted when the key on the line itself names a credential.
      def redact_source_line(line, private_schema: false, path: [])
        json = sanitize_json_source_line(line)
        return json if json

        text = redact_json_pairs(line.to_s, private_schema: private_schema)
        match = SOURCE_ASSIGNMENT.match(text)
        return sanitize_text(text) unless match

        protected_value = sensitive_name?(match[2]) || personal_data_path?(path) ||
          pan_candidate?(source_scalar(match[4]), path)
        return sanitize_text(text) unless protected_value

        redact_source_value(text)
      end

      def redact_json_pairs(line, private_schema: false)
        line.gsub(JSON_PAIR) do
          key = Regexp.last_match(1)
          protected_value = sensitive_name?(key) || personal_data_name?(key) ||
            (private_schema && VALUE_MEMBERS.include?(key))
          protected_value ? "\"#{key}\"#{Regexp.last_match(2)}\"#{REDACTED}\"" : Regexp.last_match(0)
        end
      end

      # Replaces whatever scalar the line carries, keeping its surroundings. A
      # line that only opens a block carries no value to replace: its contents
      # are separate lines and are redacted as such.
      STRUCTURAL_LINE = /\A\s*[{}\[\],]*\s*\z/

      def redact_source_value(line)
        match = SOURCE_ASSIGNMENT.match(line)
        if match.nil? && !SOURCE_ITEM.match?(line)
          # A continuation line of a block scalar: the whole line is the value.
          # A line that only opens a nested member carries none.
          return line if STRUCTURAL_LINE.match?(line) || SOURCE_KEY.match?(line)

          return "#{line[/\A\s*/]}\"#{REDACTED}\""
        end

        if match
          return line if block_opener?(match[4])

          "#{match[1]}#{match[2]}#{match[3]}\"#{REDACTED}\"#{match[5]}"
        else
          item = SOURCE_ITEM.match(line)
          block_opener?(item[2]) ? line : "#{item[1]}\"#{REDACTED}\"#{item[3]}"
        end
      end

      def block_opener?(value)
        text = value.to_s.strip
        text.empty? || text.start_with?("|", ">", "&", "*") || text.end_with?("{", "[")
      end

      def redact_sensitive(value, path = [])
        case value
        when Hash
          value.each_with_object({}) do |(key, item), output|
            item_path = path + [key]
            output[key] = if sensitive_name?(key)
                            REDACTED
                          elsif private_value?(item, item_path)
                            synthetic_private_value(item_path, item)
                          else
                            redact_sensitive(item, item_path)
                          end
          end
        when Array
          value.map { |item| redact_sensitive(item, path) }
        when String
          sanitize_text(value, path)
        else
          value
        end
      end

      def sanitize_example(value, path = [])
        case value
        when Hash
          value.each_with_object({}) do |(key, item), output|
            item_path = path + [key]
            output[key] = if sensitive_name?(key)
                            REDACTED
                          elsif private_value?(item, item_path)
                            synthetic_private_value(item_path, item)
                          else
                            sanitize_example(item, item_path)
                          end
          end
        when Array
          value.map { |item| sanitize_example(item, path) }
        when String
          sanitize_text(value, path)
        else
          value
        end
      end

      def synthetic_private_value(name, value)
        path = Array(name)
        return value.map { |item| synthetic_private_value(path, item) } if value.is_a?(Array)
        return sanitize_example(value, path) if value.is_a?(Hash)
        return 0 if value.is_a?(Numeric)
        return value unless value.is_a?(String)

        words = snake_case(path.last).split("_")
        return "user@example.invalid" if words.include?("email")
        return "Test" if (words & %w[name holder firstname lastname fullname givenname familyname]).any?
        return "Test address" if personal_data_path?(path) && address_path?(path)
        return synthesize_pan_shape(value) if pan_candidate?(value, path)

        synthesize_string_shape(value)
      end

      def private_value?(value, path)
        personal_data_path?(path) || pan_candidate?(value, path)
      end

      def address_path?(path)
        Array(path).map { |part| snake_case(part).delete("_") }.any? do |name|
          ADDRESS_CONTEXTS.include?(name)
        end
      end

      def reference_value_path?(path)
        words = snake_case(Array(path).last).split("_")
        (words & REFERENCE_VALUE_NOUNS).any?
      end

      def schema_descriptor_name?(name)
        %w[
          type format description required properties items example examples default const enum title
          nullable readonly writeonly deprecated discriminator xml externaldocs
        ].include?(name)
      end

      def luhn_valid?(digits)
        sum = digits.reverse.each_char.with_index.sum do |character, index|
          digit = character.ord - 48
          next digit if index.even?

          doubled = digit * 2
          doubled > 9 ? doubled - 9 : doubled
        end
        (sum % 10).zero?
      end

      def sanitize_json_source_line(line)
        text = line.to_s
        return nil if text.bytesize > 1_048_576

        stripped = text.strip
        return nil unless (stripped.start_with?("{") && stripped.end_with?("}")) ||
          (stripped.start_with?("[") && stripped.end_with?("]"))

        parsed = JSON.parse(stripped)
        sanitized = sanitize_example(parsed)
        return nil if sanitized == parsed

        "#{text[/\A\s*/]}#{JSON.generate(sanitized)}#{text[/\s*\z/]}"
      rescue JSON::ParserError, JSON::GeneratorError
        nil
      end

      def synthesize_string_shape(value)
        first_digit_kept = false
        value.each_char.map do |character|
          if character.match?(/\d/)
            unless first_digit_kept
              first_digit_kept = true
              next character
            end
            "0"
          elsif character.match?(/[A-Za-z]/)
            character == character.upcase ? "X" : "x"
          else
            character
          end
        end.join
      end

      def synthesize_pan_shape(value)
        synthetic = synthesize_string_shape(value)
        return synthetic unless synthetic == value

        synthetic.sub(/\d/, "9")
      end

      def snake_case(value)
        value.to_s
          .gsub(/([A-Z]+)([A-Z][a-z])/, '\\1_\\2')
          .gsub(/([a-z\d])([A-Z])/, '\\1_\\2')
          .downcase
          .gsub(/[^a-z0-9]+/, "_")
          .gsub(/\A_+|_+\z/, "")
      end

      def class_name(value)
        snake_case(value).split("_").map!(&:capitalize).join
      end

      def markdown(value)
        value.to_s.gsub("|", "\\|").gsub(/\r?\n/, " ").strip
      end

      def ruby_string(value)
        value.to_s.inspect
      end

      def decimal_string(value, default: "1")
        decimal = BigDecimal(value.to_s)
        decimal.to_s("F")
      rescue ArgumentError, TypeError
        default
      end

      def numeric_status(value)
        value.to_s[/\A\d{3}\z/]&.to_i
      end
    end
  end
end
