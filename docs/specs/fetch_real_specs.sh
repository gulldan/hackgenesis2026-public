#!/usr/bin/env bash
#
# Скачивает публичные OpenAPI/Swagger-спеки реальных платёжных и финтех-провайдеров.
# Все источники открытые, спеки опубликованы вендорами или зеркалом APIs-guru.
# Права на содержимое принадлежат вендорам; здесь только ссылки.
#
#   bash docs/specs/fetch_real_specs.sh            # весь корпус (~58 МБ, 67 спек)
#   bash docs/specs/fetch_real_specs.sh core       # только компактные (<600 КБ)
#   bash docs/specs/fetch_real_specs.sh large      # только тяжёлые (стресс парсера)
#   bash docs/specs/fetch_real_specs.sh swagger2   # только Swagger 2.0
#   bash docs/specs/fetch_real_specs.sh fresh      # test split, добавлен 2026-09-05
#   bash docs/specs/fetch_real_specs.sh review     # review_test split, добавлен 2026-09-05
#   bash docs/specs/fetch_real_specs.sh core swagger2
#
# Каждый успешно загруженный файл проверяется на ключ openapi: или swagger:.
# Манифест фиксирует SHA-256 фактических байтов, поэтому повторный прогон
# показывает дрейф источника вместо того, чтобы молча подменить вход корпуса.
#
# Что с этим делать дальше:
#   ruby script/corpus_report.rb --only real          # прогнать компилятор по всему корпусу
#   ruby script/corpus_report.rb --only real --conformance
#
# Какой файл в каком split (train / validation / test / review_test) и с каким
# SHA-256 — в docs/specs/SPLITS.tsv; скрипт только скачивает. Адреса и байты
# review_test продублированы в docs/specs/REVIEW_TEST.json.

set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)/real"
mkdir -p "$DIR"

WANT="${*:-all}"
FAILED=0
FETCHED=0
CACHED=0
SKIPPED=0
MANIFEST="$DIR/MANIFEST.tsv"
FRESH="$DIR/.MANIFEST.new"
: > "$FRESH"
trap 'rm -f "$DIR"/*.part "$FRESH"' EXIT INT TERM

CONNECT_TIMEOUT="${PAYCOMPILER_FETCH_CONNECT_TIMEOUT:-10}"
MAX_TIME="${PAYCOMPILER_FETCH_MAX_TIME:-60}"
RETRIES="${PAYCOMPILER_FETCH_RETRIES:-2}"

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  else
    shasum -a 256 "$1" | awk '{ print $1 }'
  fi
}

manifest_row() {
  local group="$1" file="$2" vendor="$3" version="$4" license="$5" url="$6" status="$7"
  local bytes digest
  bytes="$(wc -c < "$DIR/$file" | tr -d ' ')"
  digest="$(sha256 "$DIR/$file")"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$group" "$file" "$vendor" "$version" "$bytes" "$digest" "$license" "$status" "$url" >> "$FRESH"
  printf '  %-40s %8s B  %-14s %-6s %s\n' "$file" "$bytes" "$version" "$status" "$vendor"
}

want() {
  case " $WANT " in
    *" all "*) return 0 ;;
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}

# get <group> <файл> <вендор> <версия> <лицензия> <url>
get() {
  local group="$1" file="$2" vendor="$3" version="$4" license="$5" url="$6"
  if ! want "$group"; then
    SKIPPED=$((SKIPPED + 1))
    return 0
  fi

  local code
  code="$(curl -sSL --connect-timeout "$CONNECT_TIMEOUT" --max-time "$MAX_TIME" --retry "$RETRIES" \
    -o "$DIR/$file.part" -w '%{http_code}' "$url" 2>/dev/null || true)"
  code="${code:-000}"
  if [ "$code" != "200" ] || [ ! -s "$DIR/$file.part" ]; then
    rm -f "$DIR/$file.part"
    if [ -s "$DIR/$file" ]; then
      manifest_row "$group" "$file" "$vendor" "$version" "$license" "$url" cached
      CACHED=$((CACHED + 1))
      printf '    source refresh failed (http %s); retained and hashed cached bytes\n' "$code" >&2
    else
      printf '  %-40s FAILED (http %s)\n' "$file" "$code" >&2
    fi
    FAILED=$((FAILED + 1))
    return 0
  fi

  if ! LC_ALL=C grep -Eq "(^|[,{])[[:space:]]*['\"]?(openapi|swagger)['\"]?[[:space:]]*:" "$DIR/$file.part"; then
    rm -f "$DIR/$file.part"
    if [ -s "$DIR/$file" ]; then
      manifest_row "$group" "$file" "$vendor" "$version" "$license" "$url" cached
      CACHED=$((CACHED + 1))
      printf '    downloaded body has no OpenAPI/Swagger version key; retained cached bytes\n' >&2
    else
      printf '  %-40s FAILED (body has no OpenAPI/Swagger version key)\n' "$file" >&2
    fi
    FAILED=$((FAILED + 1))
    return 0
  fi

  mv "$DIR/$file.part" "$DIR/$file"
  manifest_row "$group" "$file" "$vendor" "$version" "$license" "$url" fresh
  FETCHED=$((FETCHED + 1))
}

echo "PayCompiler: корпус реальных спецификаций (группы: $WANT)"
echo

# ---------------------------------------------------------------------------
# core — компактные спеки, лежат в основе быстрых прогонов
# ---------------------------------------------------------------------------
echo "[core] выплаты, эквайринг, переводы — OpenAPI 3.x"
get core adyen_payout_v68.yaml           "Adyen Payout"              "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/PayoutService-v68.yaml
get core adyen_transfer_v4.yaml          "Adyen Transfers"           "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/TransferService-v4.yaml
get core adyen_transfer_webhooks_v4.yaml "Adyen Transfer webhooks"   "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/BalancePlatformTransferNotification-v4.yaml
get core yookassa.yaml                   "ЮKassa"                    "OpenAPI 3.0.2" "vendor-published" https://yookassa.ru/developers/api/yookassa-openapi-specification.yaml
get core paypal_payments_v2.json         "PayPal Payments"           "OpenAPI 3.0.4" "vendor-published" https://raw.githubusercontent.com/paypal/paypal-rest-api-specifications/main/openapi/payments_payment_v2.json
get core klarna_payments.json            "Klarna Payments"           "OpenAPI 3.0.0" "apis.guru mirror" https://api.apis.guru/v2/specs/klarna.com/payments/1.0.0/openapi.json
get core gocardless_bank_data.json       "GoCardless Bank Data"      "OpenAPI 3.0.3" "vendor-published" https://bankaccountdata.gocardless.com/api/swagger.json
get core monobank_acquiring.json         "Monobank Acquiring"        "OpenAPI 3.0.3" "MIT (3rd party)"  https://raw.githubusercontent.com/DemianParkhomenko/mono-openapi/main/generated/acquiring.json
get core govuk_pay.json                  "GOV.UK Pay"                "OpenAPI 3.0.1" "MIT"              https://raw.githubusercontent.com/alphagov/pay-publicapi/master/openapi/publicapi_spec.json
get core stitch.json                     "Stitch"                    "OpenAPI 3.1.0" "vendor-published" https://api.stitch.money/openapi.json
get core nowpayments.json                "NOWPayments"               "OpenAPI 3.0.3" "apis.guru mirror" https://api.apis.guru/v2/specs/nowpayments.io/1.0.0/openapi.json
get core payone_link.json                "PAYONE Link"               "OpenAPI 3.0.1" "apis.guru mirror" https://api.apis.guru/v2/specs/pay1.de/link/v1/openapi.json
get core sumup.json                      "SumUp"                     "OpenAPI 3.0.3" "Apache-2.0"       https://raw.githubusercontent.com/sumup/sumup-go/main/openapi.json
get core paystack.yaml                   "Paystack"                  "OpenAPI 3.0.1" "MIT"              https://raw.githubusercontent.com/PaystackOSS/openapi/main/dist/paystack.yaml
get core openbanking_uk_pis.yaml         "Open Banking UK PIS"       "OpenAPI 3.0.0" "vendor-published" https://raw.githubusercontent.com/OpenBankingUK/read-write-api-specs/master/dist/openapi/payment-initiation-openapi.yaml
get core unit.yaml                       "Unit"                      "OpenAPI 3.0.2" "MPL-2.0"          https://raw.githubusercontent.com/unit-finance/unit-openapi-java-sdk/main/api/openapi.yaml

echo
echo "[large] тяжёлые спеки — стресс парсера, резолвера и эмиттера"
get large square_connect.json            "Square Connect"            "OpenAPI 3.0.0" "vendor-published" https://raw.githubusercontent.com/square/connect-api-specification/master/api.json
get large stripe_v3.yaml                 "Stripe"                    "OpenAPI 3.0.0" "MIT"              https://raw.githubusercontent.com/stripe/openapi/master/openapi/spec3.yaml
get large plaid.yaml                     "Plaid"                     "OpenAPI 3.0.0" "MIT"              https://raw.githubusercontent.com/plaid/plaid-openapi/master/2020-09-14.yml
get large mollie.yaml                    "Mollie"                    "OpenAPI 3.1.0" "vendor-published" https://raw.githubusercontent.com/mollie/openapi/main/specs.yaml
get large paddle_v1.yaml                 "Paddle"                    "OpenAPI 3.1.0" "Apache-2.0"       https://raw.githubusercontent.com/PaddleHQ/paddle-openapi/main/v1/openapi.yaml
get large wise.yaml                      "Wise"                      "OpenAPI 3.1.0" "vendor-published" "https://api-docs.wise.com/_bundle/api-reference/@latest/index.yaml"
get large rapyd.yaml                     "Rapyd"                     "OpenAPI 3.0.0" "MIT"              https://raw.githubusercontent.com/Rapyd-Samples/RapydOpenAPI/master/rapyd-openapi.yaml
get large revolut_merchant.yaml          "Revolut Merchant"          "OpenAPI 3.0.0" "vendor-published" https://raw.githubusercontent.com/revolut-engineering/revolut-openapi/master/yaml/merchant-1.0.yaml
get large revolut_business.yaml          "Revolut Business"          "OpenAPI 3.0.1" "vendor-published" https://raw.githubusercontent.com/revolut-engineering/revolut-openapi/master/yaml/business.yaml
get large adyen_checkout_v71.yaml        "Adyen Checkout"            "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/CheckoutService-v71.yaml
get large paypal_orders_v2.json          "PayPal Orders"             "OpenAPI 3.0.4" "vendor-published" https://raw.githubusercontent.com/paypal/paypal-rest-api-specifications/main/openapi/checkout_orders_v2.json

# review_test: выбраны после коммита 610be8a, до какой-либо компиляции; байты
# и адреса продублированы в ../REVIEW_TEST.json.
get review fresh_paypal_payouts_batch_v1.json "PayPal Payouts Batch" "OpenAPI 3.0.4" "vendor-published" https://raw.githubusercontent.com/paypal/paypal-rest-api-specifications/main/openapi/payments_payouts_batch_v1.json
get review fresh_paypal_disputes_v1.json      "PayPal Disputes"      "OpenAPI 3.0.4" "vendor-published" https://raw.githubusercontent.com/paypal/paypal-rest-api-specifications/main/openapi/customer_disputes_v1.json
get review fresh_adyen_balance_control_v1.yaml "Adyen Balance Control" "OpenAPI 3.1.0" "MIT"            https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/BalanceControlService-v1.yaml
get large conekta.yaml                   "Conekta"                   "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/conekta/openapi/main/_build/api.yaml
get large lithic.yaml                    "Lithic"                    "OpenAPI 3.1.0" "Apache-2.0"       https://raw.githubusercontent.com/lithic-com/lithic-openapi/main/lithic-openapi.yml
get large marqeta_core.yaml              "Marqeta Core"              "OpenAPI 3.0.3" "vendor-published" https://raw.githubusercontent.com/marqeta/marqeta-openapi/main/yaml/CoreAPI.yaml
get large velo_payments.yaml             "Velo Payments"             "OpenAPI 3.0.2" "MIT"              https://raw.githubusercontent.com/velopaymentsapi/VeloOpenApi/master/spec/openapi.yaml
get large increase.json                  "Increase"                  "OpenAPI 3.1.0" "vendor-published" https://increase.com/openapi.json
get large chargebee_v1.yaml              "Chargebee"                 "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/chargebee/openapi/main/spec/chargebee_api_v1_spec.yaml
get large yapily.json                    "Yapily"                    "OpenAPI 3.0.1" "vendor-published" https://raw.githubusercontent.com/yapily/yapily-openapi/main/openapi.json
get large rebilly.json                   "Rebilly"                   "OpenAPI 3.0.3" "apis.guru mirror" https://api.apis.guru/v2/specs/rebilly.com/2.1/openapi.json
get large zuora.json                     "Zuora Billing"             "OpenAPI 3.0.0" "apis.guru mirror" https://api.apis.guru/v2/specs/zuora.com/2021-08-20/openapi.json
get large bunq.json                      "bunq"                      "OpenAPI 3.0.0" "MIT"              https://raw.githubusercontent.com/bunq/doc/master/swagger.json

echo
echo "[swagger2] Swagger 2.0 — НЕ поддерживается, ожидается SPEC-VERSION-001"
get swagger2 swagger2_govuk_pay.json      "GOV.UK Pay (v2)"          "Swagger 2.0"   "MIT"              https://raw.githubusercontent.com/alphagov/pay-publicapi/master/swagger/swagger.json
get swagger2 swagger2_qualpay.json        "Qualpay Gateway"          "Swagger 2.0"   "apis.guru mirror" https://api.apis.guru/v2/specs/qualpay.com/1.7.0/swagger.json
get swagger2 swagger2_beanstream.json     "Beanstream/Bambora"       "Swagger 2.0"   "apis.guru mirror" https://api.apis.guru/v2/specs/beanstream.com/1.0.1/swagger.json
get swagger2 swagger2_mastercard_mdes.json "Mastercard MDES"         "Swagger 2.0"   "apis.guru mirror" https://api.apis.guru/v2/specs/mastercard.com/MDES/2.0.7/swagger.json
get swagger2 swagger2_openfintech.json    "OpenFinTech.io"           "Swagger 2.0"   "apis.guru mirror" https://api.apis.guru/v2/specs/openfintech.io/2017-08-24/swagger.json
get swagger2 swagger2_spectrocoin.json    "SpectroCoin Merchant"     "Swagger 2.0"   "apis.guru mirror" https://api.apis.guru/v2/specs/spectrocoin.com/1.0.0/swagger.json
get swagger2 swagger2_taxamo.json         "Taxamo"                   "Swagger 2.0"   "apis.guru mirror" https://api.apis.guru/v2/specs/taxamo.com/1/swagger.json
get swagger2 swagger2_afterbanks.json     "Afterbanks"               "Swagger 2.0"   "apis.guru mirror" https://api.apis.guru/v2/specs/afterbanks.com/3.0.0/swagger.json
get swagger2 swagger2_openbanking_uk.json "Open Banking UK OpenData" "Swagger 2.0"   "vendor-published" https://raw.githubusercontent.com/OpenBankingUK/opendata-api-spec-compiled/master/opendata-swagger.json
get swagger2 swagger2_openpsd_psd2.yaml   "OpenPSD Berlin Group"     "Swagger 2.0"   "NOASSERTION"      https://raw.githubusercontent.com/OpenPSD/specs/master/psd2_swagger2.yaml

# --- test split, добавлен 2026-09-05 до каких-либо правок компилятора ---
get fresh adyen_payment_v68.yaml         "Adyen Payments (classic)"  "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/PaymentService-v68.yaml
get fresh adyen_balance_platform_v2.yaml "Adyen Balance Platform"    "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/BalancePlatformService-v2.yaml
get fresh adyen_management_v3.yaml       "Adyen Management"          "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/ManagementService-v3.yaml
get fresh adyen_recurring_v68.yaml       "Adyen Recurring"           "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/RecurringService-v68.yaml
get fresh adyen_stored_value_v46.yaml    "Adyen Stored Value"        "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/StoredValueService-v46.yaml
get fresh adyen_disputes_v30.yaml        "Adyen Disputes"            "OpenAPI 3.1.0" "MIT"              https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/DisputeService-v30.yaml
get fresh lago.yaml                      "Lago Billing"              "OpenAPI 3.1.0" "NOASSERTION"      https://raw.githubusercontent.com/getlago/lago-openapi/main/openapi.yaml
get fresh fire_business.json             "Fire Business"             "OpenAPI 3.0.2" "apis.guru mirror" https://api.apis.guru/v2/specs/fire.com/1.0/openapi.json
get fresh change_v1.json                 "change.local"              "OpenAPI 3.0.1" "apis.guru mirror" https://api.apis.guru/v2/specs/change.local/v1/openapi.json
get fresh vtex_payments_gateway.json     "VTEX Payments Gateway"     "OpenAPI 3.0.0" "apis.guru mirror" https://api.apis.guru/v2/specs/vtex.local/Payments-Gateway-API/1.0/openapi.json
get fresh chaingateway.json              "Chaingateway.io"           "OpenAPI 3.0.0" "apis.guru mirror" https://api.apis.guru/v2/specs/chaingateway.io/1.0/openapi.json
get fresh nbg_open_banking.json          "NBG Open Banking"          "OpenAPI 3.0.1" "apis.guru mirror" https://api.apis.guru/v2/specs/nbg.gr/v3.1.5/openapi.json
get fresh swiss_nextgen_banking.json     "Swiss NextGen Banking"     "OpenAPI 3.0.1" "apis.guru mirror" "https://api.apis.guru/v2/specs/openbankingproject.ch/1.3.8_2020-12-14%20-%20Swiss%20edition%201.3.8.1-CH/openapi.json"
get fresh billingo_v3.json               "Billingo"                  "OpenAPI 3.0.0" "apis.guru mirror" https://api.apis.guru/v2/specs/billingo.hu/3.0.7/openapi.json
get fresh google_payments_reseller.json  "Google Payments Reseller"  "OpenAPI 3.0.0" "apis.guru mirror" https://api.apis.guru/v2/specs/googleapis.com/paymentsresellersubscription/v1/openapi.json
get fresh swagger2_frankie_financial.json "Frankie Financial"        "Swagger 2.0"   "apis.guru mirror" https://api.apis.guru/v2/specs/frankiefinancial.io/1.5.3/swagger.json
get fresh nordigen_ais.json              "Nordigen AIS"              "OpenAPI 3.0.3" "apis.guru mirror" "https://api.apis.guru/v2/specs/nordigen.com/2.0%20(v2)/openapi.json"

echo
printf 'Готово: %d скачано, %d взято из кеша, %d пропущено (другая группа), %d источников не обновились.\n' \
  "$FETCHED" "$CACHED" "$SKIPPED" "$FAILED"
# Записи групп, которые в этот раз не качали, сохраняются: манифест всегда
# описывает то, что реально лежит в real/.
if [ -f "$MANIFEST" ]; then
  awk -F"\t" -v want="$WANT" \
    'BEGIN { split(want, w, " "); for (i in w) skip[w[i]] = 1 }
     { if (want == "all" || $1 in skip) next; print }' "$MANIFEST" >> "$FRESH"
fi
LC_ALL=C sort -k1,1 -k2,2 -o "$MANIFEST" "$FRESH"
rm -f "$FRESH"

echo "Манифест: $MANIFEST (группа, файл, вендор, версия, размер, sha256, лицензия, статус, url)"
if [ -s "$MANIFEST" ]; then
  awk -F'\t' '{ total += $5 } END { printf "Суммарный размер: %.1f МБ\n", total / 1048576 }' "$MANIFEST"
fi
[ "$FAILED" -eq 0 ] || echo "Корпус не обновлён полностью — команда завершится с ошибкой." >&2
exit "$FAILED"
