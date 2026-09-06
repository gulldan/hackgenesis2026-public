# frozen_string_literal: true

module PayCompiler
  module Money
    class UnknownCurrency < ArgumentError; end

    # Explicit minor-unit exponents used by generated integrations.
    #
    # A syntactically valid ISO code is not enough to move money: the compiler
    # must know the exponent the amount is counted in. The registry therefore
    # has no catch-all "two decimals" branch. New currencies are added as data,
    # currencies the industry disagrees about are held out of the table until an
    # operator records the exponent, and an absent entry fails closed.
    class CurrencyRegistry
      ISO_LIST_ONE_PUBLISHED = "2026-01-01"
      ZERO_DECIMAL = %w[
        BIF CLP DJF GNF ISK JPY KMF KRW PYG RWF UGX UYI VND VUV XAF XOF XPF
      ].freeze
      THREE_DECIMAL = %w[BHD IQD JOD KWD LYD OMR TND].freeze
      FOUR_DECIMAL = %w[CLF UYW].freeze
      TWO_DECIMAL = %w[
        AED AFN ALL AMD AOA ARS AUD AWG AZN BAM BBD BDT BMD BND BOB BOV
        BRL BSD BTN BWP BYN BZD CAD CDF CHE CHF CHW CNY COP COU CRC CUP CVE CZK
        DKK DOP DZD EGP ERN ETB EUR FJD FKP GBP GEL GHS GIP GMD GTQ GYD
        HKD HNL HTG HUF IDR ILS INR IRR JMD KES KGS KHR KYD KZT LAK LBP
        KPW LKR LRD LSL MAD MDL MGA MKD MMK MNT MOP MRU MUR MVR MWK MXN MXV MYR
        MZN NAD NGN NIO NOK NPR NZD PAB PEN PGK PHP PKR PLN QAR RON RSD
        RUB SAR SBD SCR SDG SEK SGD SHP SLE SOS SRD SSP STN SVC SYP SZL
        THB TJS TMT TOP TRY TTD TWD TZS UAH USD USN UYU UZS VED VES WST
        XAD XCD XCG YER ZAR ZMW ZWG
      ].freeze

      # Provider contracts and historical records outlive ISO withdrawals.
      # Keep their known exponent without presenting them as current List One.
      LEGACY_EXPONENTS = { "ANG" => 2, "BGN" => 2 }.freeze

      ISO_EXPONENTS = TWO_DECIMAL.to_h { |currency| [currency, 2] }
        .merge(ZERO_DECIMAL.to_h { |currency| [currency, 0] })
        .merge(THREE_DECIMAL.to_h { |currency| [currency, 3] })
        .merge(FOUR_DECIMAL.to_h { |currency| [currency, 4] })
        .merge(LEGACY_EXPONENTS)
        .freeze

      # Currencies whose minor-unit exponent ISO 4217 does not settle on its
      # own. Payment APIs really do disagree here - Adyen's published currency
      # table gives CLP, CNH and ISK two decimals and CVE and IDR none, against
      # ISO's 0, nothing, 0, 2 and 2 - and the disagreement is a factor of a
      # hundred on a real transfer.
      #
      # Nothing in a specification says which reading its API follows, and the
      # name the operator typed after --provider is not evidence of it. So the
      # registry holds neither value: a contested currency is absent from the
      # default table, the money path blocks on MONEY-EXPONENT-CONTESTED-001, and
      # the exponent arrives as an operator's recorded answer on the
      # currency_exponent axis (see docs/HOW_IT_WORKS.md).
      #
      # ponytail: these five are the deviations we have a published source for.
      # Another provider that counts some other currency differently is a row
      # added here, which turns it into a question instead of a wrong amount.
      CONTESTED_EXPONENTS = {
        "CLP" => {
          0 => "ISO 4217: the Chilean peso has no minor unit. 1 CLP is sent as 1.",
          2 => "Two decimals, as Adyen's published currency table documents CLP. 1 CLP is sent as 100."
        }.freeze,
        "CNH" => {
          2 => "Two decimals, as Adyen's published currency table documents CNH. ISO 4217 does not list offshore renminbi at all."
        }.freeze,
        "CVE" => {
          0 => "No minor unit, as Adyen's published currency table documents CVE. 1 CVE is sent as 1.",
          2 => "ISO 4217: the Cape Verdean escudo has two decimals. 1 CVE is sent as 100."
        }.freeze,
        "IDR" => {
          0 => "No minor unit, as Adyen's published currency table documents IDR. 1 IDR is sent as 1.",
          2 => "ISO 4217: the Indonesian rupiah has two decimals. 1 IDR is sent as 100."
        }.freeze,
        "ISK" => {
          0 => "ISO 4217: the Icelandic krona has no minor unit. 1 ISK is sent as 1.",
          2 => "Two decimals, as Adyen's published currency table documents ISK. 1 ISK is sent as 100."
        }.freeze
      }.freeze

      # What the compiler may use without anybody deciding anything.
      DEFAULT_EXPONENTS = ISO_EXPONENTS.reject { |code, _exponent| CONTESTED_EXPONENTS.key?(code) }.freeze

      def initialize(exponents: DEFAULT_EXPONENTS, contested: CONTESTED_EXPONENTS)
        @exponents = normalize_table(exponents)
        @contested = contested.to_h { |code, options| [code.to_s.upcase.freeze, options.freeze] }.freeze
        freeze
      end

      # +overrides+ carries the exponents an operator recorded, currency to
      # exponent. It is the only thing that can settle a contested currency,
      # and it always wins: a decision outranks a table.
      def exponent(currency, overrides: nil)
        code = normalize_currency(currency)
        return nil unless code

        recorded(overrides).fetch(code) { exponents[code] }
      end

      def fetch_exponent(currency, overrides: nil)
        exponent(currency, overrides: overrides) || raise(
          UnknownCurrency,
          "minor-unit exponent is not registered for #{currency.inspect}"
        )
      end

      def table(overrides: nil)
        exponents.merge(recorded(overrides)).freeze
      end

      # The exponents this currency is documented with, each with the reason to
      # pick it, or nil for a currency nobody disagrees about.
      def candidates(currency)
        contested[normalize_currency(currency).to_s]
      end

      def contested?(currency)
        !candidates(currency).nil?
      end

      # A currency the compiler can talk about: it either has an exponent or has
      # a question waiting to give it one. A code that is neither is not a
      # currency as far as this compiler is concerned.
      def known?(currency, overrides: nil)
        !exponent(currency, overrides: overrides).nil? || contested?(currency)
      end

      private

      attr_reader :exponents, :contested

      # A recorded answer that is not a usable exponent settles nothing, so it
      # is dropped rather than raised on: the currency stays unresolved and the
      # money path keeps blocking, which is the safe end of the mistake.
      def recorded(overrides)
        return EMPTY_TABLE if overrides.nil? || overrides.empty?

        overrides.each_with_object({}) do |(currency, exponent), result|
          code = currency.to_s.upcase
          value = Integer(exponent, exception: false)
          next unless code.match?(/\A[A-Z]{3}\z/) && value&.between?(0, 9)

          result[code.freeze] = value
        end.freeze
      end

      def normalize_currency(value)
        code = value.to_s
        code if code.match?(/\A[A-Z]{3}\z/)
      end

      def normalize_table(table)
        table.each_with_object({}) do |(currency, exponent), result|
          code = currency.to_s.upcase
          value = Integer(exponent)
          raise ArgumentError, "invalid currency code #{currency.inspect}" unless code.match?(/\A[A-Z]{3}\z/)
          raise ArgumentError, "invalid exponent #{exponent.inspect} for #{code}" unless value.between?(0, 9)

          result[code.freeze] = value
        end.freeze
      end

      EMPTY_TABLE = {}.freeze
    end
  end
end
