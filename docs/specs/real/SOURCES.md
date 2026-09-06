# Реальные спецификации провайдеров

64 публичные OpenAPI/Swagger-спецификации платёжных и финтех-провайдеров.
Права на содержимое принадлежат вендорам; здесь только ссылки и результаты
прогона. Загрузчик требует `200` и документ с ключом `openapi:` или `swagger:`.
Недоступный источник оставляет прежние байты с пометкой `cached` и делает код
завершения ненулевым, поэтому частичное обновление видно автоматизации.

```
bash docs/specs/fetch_real_specs.sh              # весь корпус, ~52 МБ
bash docs/specs/fetch_real_specs.sh core         # только компактные, ~3.6 МБ
bash docs/specs/fetch_real_specs.sh swagger2     # только Swagger 2.0, ~1.1 МБ
ruby script/corpus_report.rb --only real         # прогнать компилятор по корпусу
```

Скрипт пишет `real/MANIFEST.tsv` — машиночитаемый список
(группа, файл, вендор, версия, размер, SHA-256, лицензия, статус загрузки, URL).

**Что лежит в git.** Только четыре компактные спеки —
`adyen_payout_v68.yaml`, `adyen_transfer_v4.yaml`, `paypal_payments_v2.json`,
`yookassa.yaml` — чтобы решение проверялось без интернета. Остальные 43
(суммарно ~50 МБ) в репозиторий не коммитятся, `.gitignore` их отсекает.

## Как читать результаты

`integration written` означает, что компилятор смог построить и проверить
программу. `cleared for release` дополнительно означает отсутствие блокирующих
диагностик и решений оператора. `nothing written` означает отказ до безопасной
публикации. Ни один из этих статусов сам по себе не является independent
provider certification; до отдельной проверки на стороне провайдера её статус
остаётся `not_run`.

Текущий результат должен ссылаться на JSON `--receipt`: в нём есть commit SHA,
Ruby, режим выбора корпуса, SHA-256 каждого входа и раздельные итоги written /
cleared / blocked / refused. Число без такого receipt считается историческим.
Первый такой срез: [`../../evidence/c24a295-baseline.md`](../../evidence/c24a295-baseline.md).

## Историческая колонка `compile`

Таблицы ниже сохраняют первоначальный exploratory-прогон, по которому находили
дефекты. Это не текущий release verdict; актуальный результат всегда выдаёт
`ruby script/corpus_report.rb --only real`.

* ✅ `0` — сборка прошла, в скобках диагностика (e/w/i = error/warning/info);
* ⛔ `1` — отказ с диагностикой (это корректное поведение);
* 💥 — **баг**: трейсбек или `fatal [CLI-001]` вместо диагностики.

### Компактные (`core`) — ежедневный прогон

| Файл | Вендор | Версия | Размер | Лицензия | `compile` |
|---|---|---|---|---|---|
| `adyen_payout_v68.yaml` | Adyen Payout | OpenAPI 3.1.0 | 91 КБ | MIT | ✅ `0` (1e/4w/4i) · conf 7c,4f |
| `adyen_transfer_v4.yaml` | Adyen Transfers | OpenAPI 3.1.0 | 213 КБ | MIT | ✅ `0` (70e/4w/5i) · conf 12c,10f |
| `adyen_transfer_webhooks_v4.yaml` | Adyen Transfer webhooks | OpenAPI 3.1.0 | 129 КБ | MIT | ✅ `0` (64e/3w) · conf pass |
| `gocardless_bank_data.json` | GoCardless Bank Data | OpenAPI 3.0.3 | 259 КБ | vendor-published | ✅ `0` (51w/1i) · conf pass |
| `govuk_pay.json` | GOV.UK Pay | OpenAPI 3.0.1 | 109 КБ | MIT | ✅ `0` (6e/23w/3i) · conf 12c,8f |
| `klarna_payments.json` | Klarna Payments | OpenAPI 3.0.0 | 68 КБ | apis.guru mirror | ✅ `0` (1e/2w/2i) · conf 7c,1f |
| `monobank_acquiring.json` | Monobank Acquiring | OpenAPI 3.0.3 | 149 КБ | MIT (3rd party) | ✅ `0` (4e/51w/3i) · conf 11c,9f |
| `nowpayments.json` | NOWPayments | OpenAPI 3.0.3 | 110 КБ | apis.guru mirror | ✅ `0` (15w/1i) · conf pass |
| `openbanking_uk_pis.yaml` | Open Banking UK PIS | OpenAPI 3.0.0 | 501 КБ | vendor-published | ✅ `0` (21e/4w/1i) · conf pass |
| `payone_link.json` | PAYONE Link | OpenAPI 3.0.1 | 33 КБ | apis.guru mirror | ✅ `0` (3e/5w/2i) · conf 8c,5f |
| `paypal_payments_v2.json` | PayPal Payments | OpenAPI 3.0.4 | 493 КБ | vendor-published | ✅ `0` (9e/12w/3i) · conf 9c,3f |
| `paystack.yaml` | Paystack | OpenAPI 3.0.1 | 508 КБ | MIT | ✅ `0` (33w/3i) · conf 8c,5f |
| `stitch.json` | Stitch | OpenAPI 3.1.0 | 154 КБ | vendor-published | ✅ `0` (4e/11w/4i) · conf 14c,10f |
| `sumup.json` | SumUp | OpenAPI 3.0.3 | 394 КБ | Apache-2.0 | ✅ `0` (17e/17w/5i) · conf 14c,10f |
| `unit.yaml` | Unit | OpenAPI 3.0.2 | 529 КБ | MPL-2.0 | ⛔ `1` SPEC-YAML-TAG-001 |
| `yookassa.yaml` | ЮKassa | OpenAPI 3.0.2 | 330 КБ | vendor-published | ✅ `0` (9e/79w/6i) · conf pass |

### Крупные (`large`) — стресс парсера, резолвера, эмиттера

| Файл | Вендор | Версия | Размер | Лицензия | `compile` |
|---|---|---|---|---|---|
| `adyen_checkout_v71.yaml` | Adyen Checkout | OpenAPI 3.1.0 | 803 КБ | MIT | ✅ `0` (9e/13w/5i) · conf 11c,8f |
| `bunq.json` | bunq | OpenAPI 3.0.0 | 1.3 МБ | MIT | ⛔ `1` SPEC-SYNTAX-001 |
| `chargebee_v1.yaml` | Chargebee | OpenAPI 3.1.0 | 1.5 МБ | MIT | ✅ `0` (31e/9569w/5i) · conf 13c,9f |
| `conekta.yaml` | Conekta | OpenAPI 3.1.0 | 785 КБ | MIT | ⛔ `1` SPEC-YAML-TAG-001 |
| `increase.json` | Increase | OpenAPI 3.1.0 | 4.0 МБ | vendor-published | ✅ `0` (59e/10w/7i) · conf 15c,11f |
| `lithic.yaml` | Lithic | OpenAPI 3.1.0 | 1.1 МБ | Apache-2.0 | ✅ `0` (50e/27w/4i) · conf 12c,8f |
| `marqeta_core.yaml` | Marqeta Core | OpenAPI 3.0.3 | 1.8 МБ | vendor-published | ⛔ `1` SPEC-YAML-TAG-001 |
| `mollie.yaml` | Mollie | OpenAPI 3.1.0 | 1.9 МБ | vendor-published | ⛔ `1` SPEC-YAML-TAG-001 |
| `paddle_v1.yaml` | Paddle | OpenAPI 3.1.0 | 7.1 МБ | Apache-2.0 | ✅ `0` (14e/3w/8i) · conf 14c,10f |
| `paypal_orders_v2.json` | PayPal Orders | OpenAPI 3.0.4 | 949 КБ | vendor-published | ✅ `0` (5e/26w/6i) · conf 7c,4f |
| `plaid.yaml` | Plaid | OpenAPI 3.0.0 | 3.0 МБ | MIT | ✅ `0` (62e/1834w/18i) · conf 13c,9f |
| `rapyd.yaml` | Rapyd | OpenAPI 3.0.0 | 1.1 МБ | MIT | ⛔ `1` SPEC-YAML-TAG-001 |
| `rebilly.json` | Rebilly | OpenAPI 3.0.3 | 1.1 МБ | apis.guru mirror | ✅ `0` (32e/38w/4i) · conf 11c,8f |
| `revolut_business.yaml` | Revolut Business | OpenAPI 3.0.1 | 704 КБ | vendor-published | ✅ `0` (20e/98w/7i) · conf 14c,10f |
| `revolut_merchant.yaml` | Revolut Merchant | OpenAPI 3.0.0 | 875 КБ | vendor-published | ✅ `0` (16e/41w/7i) · conf pass |
| `square_connect.json` | Square Connect | OpenAPI 3.0.0 | 3.1 МБ | vendor-published | ⛔ `1` SPEC-REF-001 |
| `stripe_v3.yaml` | Stripe | OpenAPI 3.0.0 | 6.1 МБ | MIT | 💥 `1` **трейсбек** |
| `velo_payments.yaml` | Velo Payments | OpenAPI 3.0.2 | 692 КБ | MIT | ⛔ `1` SPEC-YAML-TAG-001 |
| `wise.yaml` | Wise | OpenAPI 3.1.0 | 1.5 МБ | vendor-published | ⛔ `1` SPEC-YAML-TAG-001 |
| `yapily.json` | Yapily | OpenAPI 3.0.1 | 964 КБ | vendor-published | ⛔ `1` SPEC-REF-004 |
| `zuora.json` | Zuora Billing | OpenAPI 3.0.0 | 7.1 МБ | apis.guru mirror | ✅ `0` (4e/165w/9i) · conf 12c,9f |

### Свежие (`fresh`) — test split, добавлены 2026-09-05

Скачаны до каких-либо правок компилятора того дня и сразу закреплены в
`../SPLITS.tsv` как `test`. Колонки `compile` у них нет: результат test split
публикуется только через receipt в `docs/evidence/`.

| Файл | Вендор | Версия | Размер | Лицензия / источник |
|---|---|---|---|---|
| `adyen_payment_v68.yaml` | Adyen Payments (classic) | OpenAPI 3.1.0 | 316 КБ | MIT |
| `adyen_balance_platform_v2.yaml` | Adyen Balance Platform | OpenAPI 3.1.0 | 643 КБ | MIT |
| `adyen_management_v3.yaml` | Adyen Management | OpenAPI 3.1.0 | 973 КБ | MIT |
| `adyen_recurring_v68.yaml` | Adyen Recurring | OpenAPI 3.1.0 | 46 КБ | MIT |
| `adyen_stored_value_v46.yaml` | Adyen Stored Value | OpenAPI 3.1.0 | 38 КБ | MIT |
| `adyen_disputes_v30.yaml` | Adyen Disputes | OpenAPI 3.1.0 | 23 КБ | MIT |
| `lago.yaml` | Lago Billing | OpenAPI 3.1.0 | 983 КБ | NOASSERTION, <https://github.com/getlago/lago-openapi> |
| `fire_business.json` | Fire Business | OpenAPI 3.0.2 | 337 КБ | apis.guru mirror |
| `change_v1.json` | change.local | OpenAPI 3.0.1 | 18 КБ | apis.guru mirror |
| `vtex_payments_gateway.json` | VTEX Payments Gateway | OpenAPI 3.0.0 | 272 КБ | apis.guru mirror |
| `chaingateway.json` | Chaingateway.io | OpenAPI 3.0.0 | 73 КБ | apis.guru mirror |
| `nbg_open_banking.json` | NBG Open Banking | OpenAPI 3.0.1 | 449 КБ | apis.guru mirror |
| `swiss_nextgen_banking.json` | Swiss NextGen Banking | OpenAPI 3.0.1 | 555 КБ | apis.guru mirror |
| `billingo_v3.json` | Billingo | OpenAPI 3.0.0 | 117 КБ | apis.guru mirror |
| `google_payments_reseller.json` | Google Payments Reseller | OpenAPI 3.0.0 | 65 КБ | apis.guru mirror |
| `swagger2_frankie_financial.json` | Frankie Financial | Swagger 2.0 | 331 КБ | apis.guru mirror |
| `nordigen_ais.json` | Nordigen AIS | OpenAPI 3.0.3 | 197 КБ | apis.guru mirror |

### Swagger 2.0 (`swagger2`) — исторический baseline до поддержки

Актуальный [receipt для `a895e3c`](../../evidence/a895e3c-swagger2.json)
фиксирует 10/10 записанных интеграций, 10/10 синтаксически корректных
Ruby-сервисов и 0 аварий. Все 10 остаются заблокированы для выпуска обычными
диагностиками контракта и safety-аудита; снятие запрета версии само по себе не
разрешает им двигать деньги. Таблица ниже сохраняет исходное состояние корпуса.

| Файл | Вендор | Версия | Размер | Лицензия | `compile` |
|---|---|---|---|---|---|
| `swagger2_afterbanks.json` | Afterbanks | Swagger 2.0 | 13 КБ | apis.guru mirror | ⛔ `1` SPEC-VERSION-001 |
| `swagger2_beanstream.json` | Beanstream/Bambora | Swagger 2.0 | 56 КБ | apis.guru mirror | ⛔ `1` SPEC-VERSION-001 |
| `swagger2_govuk_pay.json` | GOV.UK Pay (v2) | Swagger 2.0 | 52 КБ | MIT | ⛔ `1` SPEC-VERSION-001 |
| `swagger2_mastercard_mdes.json` | Mastercard MDES | Swagger 2.0 | 98 КБ | apis.guru mirror | ⛔ `1` SPEC-VERSION-001 |
| `swagger2_openbanking_uk.json` | Open Banking UK OpenData | Swagger 2.0 | 410 КБ | vendor-published | ⛔ `1` SPEC-VERSION-001, SPEC-RESPONSE-001 |
| `swagger2_openfintech.json` | OpenFinTech.io | Swagger 2.0 | 76 КБ | apis.guru mirror | ⛔ `1` SPEC-VERSION-001 |
| `swagger2_openpsd_psd2.yaml` | OpenPSD Berlin Group | Swagger 2.0 | 136 КБ | NOASSERTION | ⛔ `1` SPEC-VERSION-001 |
| `swagger2_qualpay.json` | Qualpay Gateway | Swagger 2.0 | 144 КБ | apis.guru mirror | ⛔ `1` SPEC-VERSION-001 |
| `swagger2_spectrocoin.json` | SpectroCoin Merchant | Swagger 2.0 | 6 КБ | apis.guru mirror | ⛔ `1` SPEC-VERSION-001 |
| `swagger2_taxamo.json` | Taxamo | Swagger 2.0 | 150 КБ | apis.guru mirror | ⛔ `1` SPEC-VERSION-001 |

## Источники

* `adyen_payout_v68.yaml` — Adyen Payout — <https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/PayoutService-v68.yaml>
* `adyen_transfer_v4.yaml` — Adyen Transfers — <https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/TransferService-v4.yaml>
* `adyen_transfer_webhooks_v4.yaml` — Adyen Transfer webhooks — <https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/BalancePlatformTransferNotification-v4.yaml>
* `gocardless_bank_data.json` — GoCardless Bank Data — <https://bankaccountdata.gocardless.com/api/swagger.json>
* `govuk_pay.json` — GOV.UK Pay — <https://raw.githubusercontent.com/alphagov/pay-publicapi/master/openapi/publicapi_spec.json>
* `klarna_payments.json` — Klarna Payments — <https://api.apis.guru/v2/specs/klarna.com/payments/1.0.0/openapi.json>
* `monobank_acquiring.json` — Monobank Acquiring — <https://raw.githubusercontent.com/DemianParkhomenko/mono-openapi/main/generated/acquiring.json>
* `nowpayments.json` — NOWPayments — <https://api.apis.guru/v2/specs/nowpayments.io/1.0.0/openapi.json>
* `openbanking_uk_pis.yaml` — Open Banking UK PIS — <https://raw.githubusercontent.com/OpenBankingUK/read-write-api-specs/master/dist/openapi/payment-initiation-openapi.yaml>
* `payone_link.json` — PAYONE Link — <https://api.apis.guru/v2/specs/pay1.de/link/v1/openapi.json>
* `paypal_payments_v2.json` — PayPal Payments — <https://raw.githubusercontent.com/paypal/paypal-rest-api-specifications/main/openapi/payments_payment_v2.json>
* `paystack.yaml` — Paystack — <https://raw.githubusercontent.com/PaystackOSS/openapi/main/dist/paystack.yaml>
* `stitch.json` — Stitch — <https://api.stitch.money/openapi.json>
* `sumup.json` — SumUp — <https://raw.githubusercontent.com/sumup/sumup-go/main/openapi.json>
* `unit.yaml` — Unit — <https://raw.githubusercontent.com/unit-finance/unit-openapi-java-sdk/main/api/openapi.yaml>
* `yookassa.yaml` — ЮKassa — <https://yookassa.ru/developers/api/yookassa-openapi-specification.yaml>
* `adyen_checkout_v71.yaml` — Adyen Checkout — <https://raw.githubusercontent.com/Adyen/adyen-openapi/main/yaml/CheckoutService-v71.yaml>
* `bunq.json` — bunq — <https://raw.githubusercontent.com/bunq/doc/master/swagger.json>
* `chargebee_v1.yaml` — Chargebee — <https://raw.githubusercontent.com/chargebee/openapi/main/spec/chargebee_api_v1_spec.yaml>
* `conekta.yaml` — Conekta — <https://raw.githubusercontent.com/conekta/openapi/main/_build/api.yaml>
* `increase.json` — Increase — <https://increase.com/openapi.json>
* `lithic.yaml` — Lithic — <https://raw.githubusercontent.com/lithic-com/lithic-openapi/main/lithic-openapi.yml>
* `marqeta_core.yaml` — Marqeta Core — <https://raw.githubusercontent.com/marqeta/marqeta-openapi/main/yaml/CoreAPI.yaml>
* `mollie.yaml` — Mollie — <https://raw.githubusercontent.com/mollie/openapi/main/specs.yaml>
* `paddle_v1.yaml` — Paddle — <https://raw.githubusercontent.com/PaddleHQ/paddle-openapi/main/v1/openapi.yaml>
* `paypal_orders_v2.json` — PayPal Orders — <https://raw.githubusercontent.com/paypal/paypal-rest-api-specifications/main/openapi/checkout_orders_v2.json>
* `plaid.yaml` — Plaid — <https://raw.githubusercontent.com/plaid/plaid-openapi/master/2020-09-14.yml>
* `rapyd.yaml` — Rapyd — <https://raw.githubusercontent.com/Rapyd-Samples/RapydOpenAPI/master/rapyd-openapi.yaml>
* `rebilly.json` — Rebilly — <https://api.apis.guru/v2/specs/rebilly.com/2.1/openapi.json>
* `revolut_business.yaml` — Revolut Business — <https://raw.githubusercontent.com/revolut-engineering/revolut-openapi/master/yaml/business.yaml>
* `revolut_merchant.yaml` — Revolut Merchant — <https://raw.githubusercontent.com/revolut-engineering/revolut-openapi/master/yaml/merchant-1.0.yaml>
* `square_connect.json` — Square Connect — <https://raw.githubusercontent.com/square/connect-api-specification/master/api.json>
* `stripe_v3.yaml` — Stripe — <https://raw.githubusercontent.com/stripe/openapi/master/openapi/spec3.yaml>
* `velo_payments.yaml` — Velo Payments — <https://raw.githubusercontent.com/velopaymentsapi/VeloOpenApi/master/spec/openapi.yaml>
* `wise.yaml` — Wise — <https://api-docs.wise.com/_bundle/api-reference/@latest/index.yaml>
* `yapily.json` — Yapily — <https://raw.githubusercontent.com/yapily/yapily-openapi/main/openapi.json>
* `zuora.json` — Zuora Billing — <https://api.apis.guru/v2/specs/zuora.com/2021-08-20/openapi.json>
* `swagger2_afterbanks.json` — Afterbanks — <https://api.apis.guru/v2/specs/afterbanks.com/3.0.0/swagger.json>
* `swagger2_beanstream.json` — Beanstream/Bambora — <https://api.apis.guru/v2/specs/beanstream.com/1.0.1/swagger.json>
* `swagger2_govuk_pay.json` — GOV.UK Pay (v2) — <https://raw.githubusercontent.com/alphagov/pay-publicapi/master/swagger/swagger.json>
* `swagger2_mastercard_mdes.json` — Mastercard MDES — <https://api.apis.guru/v2/specs/mastercard.com/MDES/2.0.7/swagger.json>
* `swagger2_openbanking_uk.json` — Open Banking UK OpenData — <https://raw.githubusercontent.com/OpenBankingUK/opendata-api-spec-compiled/master/opendata-swagger.json>
* `swagger2_openfintech.json` — OpenFinTech.io — <https://api.apis.guru/v2/specs/openfintech.io/2017-08-24/swagger.json>
* `swagger2_openpsd_psd2.yaml` — OpenPSD Berlin Group — <https://raw.githubusercontent.com/OpenPSD/specs/master/psd2_swagger2.yaml>
* `swagger2_qualpay.json` — Qualpay Gateway — <https://api.apis.guru/v2/specs/qualpay.com/1.7.0/swagger.json>
* `swagger2_spectrocoin.json` — SpectroCoin Merchant — <https://api.apis.guru/v2/specs/spectrocoin.com/1.0.0/swagger.json>
* `swagger2_taxamo.json` — Taxamo — <https://api.apis.guru/v2/specs/taxamo.com/1/swagger.json>

## Исторические exploratory-находки

До появления receipts автор сообщал о штатном завершении 47/47 real-спек без
`CLI-001`, traceback, timeout или signal. Этот результат не привязан к точным
байтам корпуса и не считается текущим baseline. Сохраняем только найденные на
том прогоне классы дефектов, потому что для них есть регрессионные входы.

Корпус обнаружил и закрепил регрессиями stack overflow на рекурсивном Stripe,
ложный отказ YAML `Date`/`Time`, неправильный JSON-first parse, два shape crash,
нелинейный `$ref`-обход Square и недопустимые vendor-regex. Square теперь
завершается примерно за 0,95 с с теми же пятью `SPEC-REF-001`; Stripe — за
10,7 с без падения.

## Исторические замеры производительности

Следующие числа были записаны без commit SHA, описания машины и хэшей входов.
Они помогают выбрать тяжёлые примеры, но не подходят для сравнения скорости
между изменениями. Новый performance baseline будет отдельным receipt.

| Спека | Размер | Время | Итог |
|---|---|---|---|
| `paddle_v1.yaml` | 7.1 МБ | 14.2 с | управляемый отказ |
| `stripe_v3.yaml` | 6.1 МБ | 10.7 с | управляемый отказ |
| `increase.json` | 4.0 МБ | 9.2 с | управляемый отказ |
| `zuora.json` | 7.1 МБ | 5.8 с | управляемый отказ |
| `plaid.yaml` | 3.0 МБ | 5.7 с | управляемый отказ |
| `square_connect.json` | 3.1 МБ | 0.95 с | `SPEC-REF-001` |

## Внешний оракул: официальные SDK вендоров

Всё остальное в репозитории самосогласованно: сервис и mock собираются из одной
спеки, поэтому неверная спека компилируется в верную ложь. Вендорские SDK —
единственный доступный внешний источник: их генерирует сам вендор из того же
OpenAPI-документа.

```
ssh gpu-server 'mkdir -p /mnt/storage/paycompiler/tmp/sdks && cd $_ && \
  git clone --depth 1 https://github.com/Adyen/adyen-ruby-api-library.git && \
  git clone --depth 1 https://github.com/plaid/plaid-ruby.git'
./bin/remote ruby script/sdk_differential.rb            # таблица «мы → SDK»
```

Чекауты живут в `tmp/` — единственном каталоге, который `bin/remote` не
синхронизирует и не удаляет, а `.gitignore` отсекает. Чужой код в git не
попадает.

| Спека | SDK | Связь | Что SDK материализует |
|---|---|---|---|
| `adyen_payout_v68.yaml` | `Adyen/adyen-ruby-api-library` (OpenAPI Generator) | `DEFAULT_VERSION = 68` = версия спеки | метод, путь, summary, base URL, схемы авторизации |
| `adyen_transfer_v4.yaml` | то же, `Transfers` | `DEFAULT_VERSION = 4` = версия спеки | то же |
| `adyen_checkout_v71.yaml` | то же, `Checkout` | SDK ушёл на v72, спека v71 | то же |
| `plaid.yaml` | `plaid/plaid-ruby` (OpenAPI Generator 6.3.0) | `info.version` совпадает точно: `2020-09-14_1.740.1` | метод, путь, заголовки авторизации, обязательные поля тела, enum статусов |

Adyen передаёт тело запроса как нетипизированный `Hash` и не генерирует модели,
поэтому по осям «обязательные поля» и «статусы» он говорит `-`, а не `совпало`.
Plaid генерирует модели целиком, поэтому закрывает все четыре оси.

Отчёт — инструмент, а не тест: SDK живёт своим релизным циклом, `DIFF` это
вопрос, а не дефект сборки. `test/differential/sdk_extractor_test.rb` держит
форму парсеров: если генератор вендора переедет, отчёт замолчит, и молчание
диагностируется одним тестом, а не чтением 20k строк SDK.

### Что ранее сообщил оракул

SDK-чекауты этого прогона не были закреплены commit SHA, а JSON-отчёт не лежит
в репозитории. Поэтому пункты ниже — кандидаты для воспроизведения, а не
подтверждённый текущий результат.

* **Реальное расхождение.** Для `plaid.yaml` компилятор выбрал
  `create = POST /payment_initiation/payment/create`, но
  `status = GET /fdx/consents/{consentId}` — другой ресурс. SDK показывает
  правильную пару: `PlaidApi#payment_initiation_payment_get`, чей ответ
  типизирован `PaymentInitiationPaymentStatus` (14 значений). Из-за неверной
  пары словарь статусов собрался из FDX-согласий (`ACTIVE`/`REVOKED`/`EXPIRED`)
  плюс единственное `PAYMENT_STATUS_INPUT_NEEDED`; 13 реальных состояний
  платежа, включая все терминальные, в `map_status` не попали. Внутренних
  сигналов не было: `ROLE-ASSIGNED-001` связал `fdxConsentsGet` с весом 19 без
  `ROLE-AMBIGUOUS-001`.
* **Расхождение в пользу компилятора.** На `POST /processor/token/webhook/update`
  мы требуем `processor_token` и `webhook`, SDK — только `processor_token`.
  Спека требует оба; `webhook` объявлен `nullable: true`, а OpenAPI Generator
  не пишет nil-проверку для nullable-полей. Права наша сторона.
* **Согласие там, где оно чего-то стоит.** Base URL Adyen собирается в SDK
  вручную (`service_url_base` + `/v{version}`) и совпадает с `servers[0]` спеки
  для Payout и Transfers; для Checkout расходится ровно на версию (v71/v72).
  Приоритет схем авторизации у Adyen (`api-key` → `oauth` → `basic`) совпадает
  с нашим ранжированием, которое выбирает `ApiKeyAuth` из двух альтернатив.

### Насколько это масштабируется

Стоимость — один парсер на *генератор*, а не на вендора. Два уже написаны
(OpenAPI Generator в двух его раскладках). Дальше:

* `lithic.yaml`, `increase.json` — SDK от Stainless, форма единая
  (`method: :post, path: "v1/payments"`, `required :field, Type`, enum-модули),
  один общий парсер закрыл бы обоих. Но `.stats.yml` называет источником
  снапшот на хостинге Stainless, а не документ, который лежит у нас, — связь
  правдоподобная, но не документированная.
* `square_connect.json`, `paypal_orders_v2.json` — компилятор не назначает ни
  одной роли, сравнивать нечего.
* `mollie.yaml` (`mollie-api-ruby`), `gocardless_bank_data.json`
  (`gocardless_pro-ruby` — другое API), `klarna_payments.json` (официального
  Ruby SDK нет) — связь спека→SDK отсутствует или написана руками.

## Лицензии

* **MIT**: Adyen, Stripe, Plaid, Paystack, Rapyd, Conekta, Chargebee,
  Velo Payments, bunq, GOV.UK Pay, Monobank (сторонний генератор).
* **Apache-2.0**: Paddle, Lithic, SumUp.
* **MPL-2.0**: Unit.
* **vendor-published**: спека опубликована вендором на своём домене или в своём
  репозитории без явного файла лицензии (ЮKassa, PayPal, Square, Mollie, Wise,
  Revolut, Marqeta, Increase, Yapily, GoCardless, Stitch, Open Banking UK).
* **apis.guru mirror**: зеркало [APIs-guru/openapi-directory][guru] (индекс
  CC0-1.0, содержимое спек — на условиях вендора).
* **NOASSERTION**: OpenPSD/Berlin Group — лицензия в репозитории не указана.

[guru]: https://github.com/APIs-guru/openapi-directory

Ничего из этого в репозиторий не коммитится, кроме четырёх файлов выше.
