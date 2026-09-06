# Тестовые спецификации

На чём проверяется универсальность компилятора. Как запускать прогоны — в
[`../../README.md`](../../README.md); что означают итоговые поля и где лежат
receipts — в [`../evidence/README.md`](../evidence/README.md).

## Матрица покрытия

Каждая синтетическая спека ломает конкретное допущение, которое легко зашить
в генератор, заточенный под NovaPay. Столбец «фича компилятора» — что именно
проверяется этой спекой.

| Спека | OpenAPI | Auth | Деньги | Входящие | Статусы | Что проверяет |
|---|---|---|---|---|---|---|
| `../provider_api.yaml` (NovaPay) | 3.0.3 | apiKey header | int, копейки | путь-самозванец `/webhooks/payout` | плоский enum ×5 | базовая линия; direction inference; восстановление discriminator; 3 примера нарушают enum |
| `fintrail.yaml` | **3.1.0** | **OAuth2 client_credentials → Bearer** | **decimal-строка** `"150.00"`, мультивалюта | **top-level `webhooks:`** | другой словарь, `authorized` не мапится однозначно | 3.1; получение и кеш токена; unit=major; вложенный `data.attributes.state`; RFC 7807; настоящий `oneOf`+`discriminator`; **депозит**, не выплата |
| `steppepay.yaml` | 3.0.2 | **HMAC-подпись исходящего запроса** | **int в целых единицах — ×100 НЕ нужен** | **нет вообще** | **числовые коды 0..4, смысл только в описании** | «плохая» спека: нет operationId/tags/примеров/`required`; polling-only; двухфазное создание (create → confirm); подпись наружу |
| `cascade.yaml` | 3.0.3 | OAuth2 scopes | **объект `{value, currency, exponent}` — единица в рантайме** | **`callbacks:`** | **два поля: `state` + `failure_reason`** | третья кодировка входящих; `202 Accepted` + `Location`; Stripe-подобная подпись `t=..,v1=..` с защитой от replay; `X-RateLimit-*` вместо `Retry-After`; unix-таймстемпы; пагинация |
| `novapay.v1.1.yaml` | 3.0.3 | — | minimum 100000 → **250000** | — | **+`on_hold`** | цель для `diff`: новый несопоставленный статус, `bank_name` стал обязательным, `Idempotency-Key` стал обязательным, новый обязательный заголовок, изменён порог суммы |
| `tollgate.yaml` | 3.1.0 | apiKey header | int, minor units | **`webhooks:` с `security`: HTTP Basic И подпись тела** | плоский enum ×5 | входящая аутентификация: транспортный credential из окружения сверяется constant-time до чтения тела, вместе с HMAC-подписью; негативные сценарии подставляют чужой Basic |
| `formpay.yaml` | 3.0.3 | apiKey header | int, minor units | нет | плоский enum ×5 | **тело запроса `application/x-www-form-urlencoded`** с вложенными членами в скобочной записи (`recipient[card_number]`, `tags[0]`) — класс Stripe/Braintree; ответы JSON; сгенерированный мок разбирает форму обратно и приводит типы по схеме |

## Битые спеки (`broken/`)

Проверяют, что компилятор выдаёт диагностику с номером строки, а не трейсбек.

| Файл | Ожидаемая диагностика |
|---|---|
| `unresolved-ref.yaml` | `$ref` на несуществующую схему |
| `circular-ref.yaml` | циклический `$ref` (не должен зациклить резолвер) |
| `no-success-response.yaml` | операция без 2xx; операция без `operationId` |
| `duplicate-operation-id.yaml` | дублирующийся `operationId` |
| `invalid-yaml.yaml` | синтаксис YAML, позиция ошибки |
| `no-money-evidence.yaml` | единица измерения суммы невыводима → сборка падает до генерации |

## Реальные спеки

`./fetch_real_specs.sh` кладёт в `real/` **67** публичных спецификаций реальных
платёжных и финтех-провайдеров. Загрузчик проверяет HTTP-ответ и наличие ключа
версии, а `real/MANIFEST.tsv` фиксирует размер и SHA-256 полученных байтов. Если
источник недоступен, прежний файл помечается как `cached`, а команда завершается
с ошибкой: частично обновлённый корпус нельзя принять за свежий. Полный список
источников — в [`real/SOURCES.md`](real/SOURCES.md).

```
bash docs/specs/fetch_real_specs.sh              # весь корпус, ~52 МБ
bash docs/specs/fetch_real_specs.sh core         # 16 компактных, ~4.0 МБ
bash docs/specs/fetch_real_specs.sh large        # 21 крупная, ~47 МБ
bash docs/specs/fetch_real_specs.sh swagger2     # 10 Swagger 2.0, ~1.1 МБ
bash docs/specs/fetch_real_specs.sh fresh        # 17 test split, ~5.3 МБ
```

| Группа | Спек | Что даёт |
|---|---|---|
| `core` | 16 | Adyen (payout / transfers / webhooks), ЮKassa, PayPal, Klarna, GoCardless, Monobank, GOV.UK Pay, Stitch, NOWPayments, PAYONE, SumUp, Paystack, Open Banking UK, Unit — быстрый прогон, все ≤ 530 КБ |
| `large` | 21 | Stripe 6.1 МБ, Paddle 7.1 МБ, Zuora 7.1 МБ, Increase 4.0 МБ, Square 3.1 МБ, Plaid 3.0 МБ, Mollie, Wise, Rapyd, Revolut, Marqeta, Lithic, Chargebee, bunq… — стресс парсера, резолвера, эмиттера |
| `swagger2` | 10 | Qualpay, Beanstream, Mastercard MDES, Taxamo, OpenFinTech, SpectroCoin, Afterbanks, GOV.UK Pay v2, Open Banking UK OpenData, OpenPSD — Swagger 2.0 проходит общий AST → HIR → MIR → Ruby pipeline; [receipt](../evidence/a895e3c-swagger2.json) фиксирует 10/10 записанных интеграций и 0 аварий |
| `fresh` | 17 | Adyen Payments / Balance Platform / Management / Recurring / Stored Value / Disputes, Lago, Fire, VTEX Payments Gateway, Chaingateway, NBG Open Banking, Swiss NextGen Banking, Billingo, Google Payments Reseller, Frankie Financial (Swagger 2.0), Nordigen, change.local — добавлены 2026-09-05 сразу в test split: ни одно изменение компилятора их не видело |

В git лежат только четыре компактные спеки (`adyen_payout_v68.yaml`,
`adyen_transfer_v4.yaml`, `paypal_payments_v2.json`, `yookassa.yaml`), чтобы
решение проверялось без интернета. Остальные отсекает `.gitignore`.

### Границы измерений

Цифры 59 входов, 1 release и 10 отказов Swagger 2.0 были записаны 2026-09-04 до
появления receipt с commit SHA, версией Ruby и хэшами входов. Они остаются
историческим наблюдением, но не подтверждают текущее дерево: прогон считается
доказательством только вместе с файлом `--receipt`. Воспроизводимый baseline для
`c24a295` — в [`../evidence/c24a295-baseline.md`](../evidence/c24a295-baseline.md).

[`SPLITS.tsv`](SPLITS.tsv) делит real-корпус на три части и закрепляет
SHA-256 каждого файла:

| Split | Спек | Роль |
|---|---:|---|
| `train` | 25 | на них компилятор настраивают; здесь же все размеченные спеки |
| `validation` | 13 | измеряются после каждого изменения, но по ним не выбирают эвристики; были доступны до разделения, поэтому это forward-граница, а не невиданный набор |
| `test` | 26 | измеряются один раз на релиз: девять бывших `HELDOUT` и семнадцать спецификаций, добавленных 2026-09-05 до каких-либо правок компилятора |

Синтетические, битые и fuzz-спеки всегда относятся к `train`. Обычный прогон
и `rake conformance` берут только `train`; другой split выбирается явно и
сверяется с закреплёнными байтами до запуска компилятора: изменившийся
upstream-документ считается другим входом и не подменяет закреплённый молча.

### Записанные решения оператора (`locks/`)

`locks/<имя спеки>.lock.yml` — `decisions.lock.yml`, который corpus report и
conformance-петля передают компилятору через `--lock`, когда файл есть. Lock
привязан к SHA-256 спецификации, поэтому на изменившийся вход он не
применяется, а отклоняется. Сюда попадают только ответы, которые можно
обосновать текстом спецификации; сейчас это один файл: Adyen Payout, где
`merchantAccount` объявлен константой аккаунта (`field_source`).

Ручная ground-truth разметка охватывает 8 спецификаций: пять синтетических,
Adyen Payout, Adyen Transfers и PayPal Payments. В ней фиксируются только
выводимые из текста контракты; `?` означает, что выбор должен остаться за
оператором. Разметка лежит в [`labels/`](labels/), источники и лицензии
загруженных спек — в [`real/SOURCES.md`](real/SOURCES.md).

## Инструменты

### `script/corpus_report.rb` — blackbox-прогон по всему корпусу

Компилирует каждую спеку отдельным процессом с жёстким таймаутом и печатает
таблицу: версия OpenAPI, размер, время, код возврата, диагностика по severity,
проходит ли сгенерированный Ruby через `Ripper`, поднялся ли generated
self-consistency runner. В конце
— сводка и ТОП причин отказа, сгруппированных по коду диагностики.

```
ruby script/corpus_report.rb                        # весь корпус
ruby script/corpus_report.rb --only synthetic,broken
ruby script/corpus_report.rb --only real --conformance
ruby script/corpus_report.rb --json corpus.json     # машиночитаемо
ruby script/corpus_report.rb --receipt corpus-receipt.json
ruby script/corpus_report.rb --split validation --receipt validation.json
ruby script/corpus_report.rb --split test --receipt test.json    # один раз на релиз
```

Это инструмент, а не тест: он ничего не роняет и не входит в `rake test`.
Всё, что он показывает, взято снаружи компилятора — код возврата процесса,
`<output>/diagnostics.json`, `Ripper` по сгенерированным файлам, код возврата
self-consistency runner. Поскольку mock и service созданы из одной компиляции,
это regression evidence, не независимая provider certification.
По умолчанию инструмент берёт split `train`; `--split validation|test|review_test|all`
выбирает другой. Полный split на диске требуется, когда прогон пишет `--receipt`
(то есть публикует число) и для любого split, кроме `train`; обычный обзорный
прогон по `train` работает и на неполном корпусе, но печатает, скольких входов
не хватает, и такой прогон измерением не считается. Каждый выбранный real-файл
сверяется с `SPLITS.tsv` до запуска компилятора.

### `test/fuzz/` — детерминированный фаззер

Мутирует валидные спеки репозитория и проверяет девять инвариантов, которые
компилятор обязан держать на **любом** входе (список — в `test/fuzz/runner.rb`).
Сид фиксирован, генератор — чистая функция от сида, поэтому любая находка
воспроизводится одной командой.

```
ruby script/fuzz.rb --iterations 2000               # долгий прогон
ruby script/fuzz.rb --mutations recursive_schema --iterations 20
ruby script/fuzz.rb --base docs/specs/real/klarna_payments.json --iterations 100
ruby script/fuzz.rb --iterations 5000 --save        # записать новые контрпримеры
ruby script/fuzz.rb --iterations 200 --receipt fuzz-receipt.json
```

`rake test` гоняет небольшой фиксированный срез (~2.5 с). Найденные
контрпримеры лежат в `test/fuzz/corpus/` с разбором в
[`test/fuzz/corpus/README.md`](../../test/fuzz/corpus/README.md).
