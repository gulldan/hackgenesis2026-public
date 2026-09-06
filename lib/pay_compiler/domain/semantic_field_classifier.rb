# frozen_string_literal: true

module PayCompiler
  module Domain
    class SemanticFieldClassifier
      AMOUNT = "operation.amount"
      IDENTIFIER = "operation.id"
      CURRENCY = "operation.currency"
      RECIPIENT = "operation.payout_requisite"
      UNRESOLVED = "unresolved"
      # A request field the operator declared an account-level constant. The
      # rest of the source names the environment variable the generated
      # service reads it from.
      CONFIGURATION = "$configuration."
      # http_request arguments that carry request parameters, and the wire
      # location a `field.source.<location>.<name>` decision records them in.
      CONFIGURATION_PARAMETER_ARGUMENTS = {
        path_parameters: "path", query_parameters: "query", headers: "header"
      }.freeze

      AMOUNT_NAMES = %w[
        amount amount_value gross_amount money money_value net_amount order_amount
        payment_amount payout_amount requested_amount settlement_amount sum total_amount
        transaction_amount transfer_amount value
      ].freeze
      # Names that identify the integration's own account rather than the
      # operation being performed. The list is the intersection of three
      # existing conventions for the same idea: Speakeasy's
      # `x-speakeasy-globals` and Stainless's client options mark the
      # parameters a generated client takes once per account instead of per
      # call, and ActiveMerchant gateways take :login, :password and
      # :merchant_id as gateway options rather than as purchase arguments.
      #
      # Every entry names a party or an endpoint of the integration, never
      # anything about the money moving: description, reference, order_id,
      # return_url and shopping_cart differ per call and are deliberately
      # absent, and so is the bare token `account`, which providers use for
      # the counterparty's bank account.
      ACCOUNT_CONSTANT_NAMES = %w[
        account_code account_id
        business_id business_unit_id
        environment
        merchant_account merchant_account_id merchant_code merchant_id merchant_identifier
        mode
        org_id organisation_id organization_id
        partner_id
        portal_id
        profile_id
        shop_id site_id store_id
        submerchant_account submerchant_id
        tenant tenant_id
        terminal_id
      ].freeze
      # Prefixes that qualify a name without changing what it names:
      # "X-Merchant-Id" is a merchant_id, "subMerchantId" a merchant_id of a
      # sub-account, and both are configured once per account all the same.
      ACCOUNT_CONSTANT_PREFIXES = %w[x sub].freeze
      RECIPIENT_TOKENS = %w[beneficiary destination instrument recipient requisite].freeze
      COMPATIBLE_TYPES = {
        AMOUNT => %w[integer number object string],
        IDENTIFIER => %w[integer string],
        CURRENCY => %w[string],
        RECIPIENT => %w[integer object string]
      }.freeze

      class << self
        # "$configuration.ADYEN_MERCHANT_ACCOUNT" for provider adyen and field
        # merchantAccount: the same prefix every other variable of the service uses.
        def configuration_source(provider_name, field)
          prefix = provider_name.to_s.gsub(/[^A-Za-z0-9]+/, "_").gsub(/\A_+|_+\z/, "").upcase
          name = field.to_s.gsub(/([a-z\d])([A-Z])/) { "#{Regexp.last_match(1)}_#{Regexp.last_match(2)}" }
            .gsub(/[^A-Za-z0-9]+/, "_").gsub(/\A_+|_+\z/, "").upcase
          "#{CONFIGURATION}#{prefix}_#{name}"
        end

        def configuration_variable(source)
          source.to_s.delete_prefix(CONFIGURATION) if source.to_s.start_with?(CONFIGURATION)
        end

        # The account-constant token +name+ matched, or nil. Case and format
        # insensitive: merchantAccount, merchant_account, MERCHANT-ACCOUNT and
        # X-Merchant-Account all match `merchant_account`, and the token that
        # matched is returned so the caller can say why it assumed anything.
        #
        # ponytail: a name list, not an understanding of the provider. It reads
        # nothing but the identifier - a field named `mode` that means capture
        # mode is matched wrongly - which is why every match becomes a reported
        # assumption an operator can overrule, never a silent mapping.
        def account_constant(name)
          tokens = tokenize(name).drop_while { |token| ACCOUNT_CONSTANT_PREFIXES.include?(token) }
          matched = tokens.join("_")
          matched if ACCOUNT_CONSTANT_NAMES.include?(matched)
        end

        def call(name, schema: nil)
          tokens = tokenize(name)
          source = classify_tokens(tokens, schema)
          compatible?(source, schema) ? source : UNRESOLVED
        end

        private

        def classify_tokens(tokens, schema)
          return UNRESOLVED if tokens.empty?
          return CURRENCY if currency?(tokens)
          return AMOUNT if amount?(tokens, schema)
          return IDENTIFIER if identifier?(tokens)
          return RECIPIENT if tokens.any? { |token| RECIPIENT_TOKENS.include?(token) }

          UNRESOLVED
        end

        def tokenize(name)
          name.to_s
            .gsub(/([[:lower:]\d])([[:upper:]])/, "\\1_\\2")
            .gsub(/([[:upper:]])([[:upper:]][[:lower:]])/, "\\1_\\2")
            .downcase
            .scan(/[[:alnum:]]+/)
        end

        def currency?(tokens)
          tokens.last == "currency" || tokens.last(2) == %w[currency code]
        end

        def amount?(tokens, schema)
          name = tokens.join("_")
          return false unless AMOUNT_NAMES.include?(name)
          return true unless name == "value"

          numeric?(schema) || monetary_description?(schema) || money_object?(schema)
        end

        def numeric?(schema)
          (Array(schema.is_a?(Hash) ? schema["type"] : nil).map(&:to_s) & %w[integer number]).any?
        end

        def monetary_description?(schema)
          description = schema.is_a?(Hash) ? schema["description"] : nil
          description.is_a?(String) && description.match?(/\b(?:amount|monetary|money|payment|payout|transaction)\b/i)
        end

        def money_object?(schema)
          properties = schema.is_a?(Hash) ? schema["properties"] : nil
          properties.is_a?(Hash) && properties.keys.any? { |name| tokenize(name).last == "currency" }
        end

        def identifier?(tokens)
          tokens.last == "reference" ||
            tokens.last(2) == %w[external id] ||
            tokens.last(2) == %w[order id]
        end

        def compatible?(source, schema)
          return true if source == UNRESOLVED || !schema.is_a?(Hash)

          types = Array(schema["type"]).compact.map(&:to_s) - ["null"]
          return true if types.empty?

          (types - COMPATIBLE_TYPES.fetch(source)).empty?
        end
      end
    end
  end
end
