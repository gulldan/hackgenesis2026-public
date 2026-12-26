[English](README.md) · **Русский**

# PayCompiler

По документу OpenAPI платёжного провайдера компилятор создаёт сервис на Ruby, тестовые данные и локальный имитатор провайдера. Если требуется решение человека, инструмент указывает спорные места. Например, какая операция создаёт выплату и какой статус считать окончательным.

[Презентация на русском · PDF](docs/PayCompiler_Hackathon_Pitch_RU.pdf) · [Пример спецификации](docs/provider_api.yaml) · [Методика проверки и ограничения](docs/TESTING.md)

**HackGenesis 2026 · Задача Space Payments**  
Команда «Квадрицепс» — Роман Громов, Рустам Сахабутдинов и Максим Клещенок.

## От спецификации к коду на Ruby

В задании используется вымышленный провайдер NovaPay. Этот фрагмент [входного документа OpenAPI](docs/provider_api.yaml) задаёт адрес операции создания выплаты. В полном файле также есть схемы запросов и ответов.

```yaml
paths:
  /payouts:
    post:
      operationId: createPayout
```

[Генератор Ruby](lib/pay_compiler/emission/ruby_service/definitions_emitter.rb) записывает путь в код сервиса. [Обработчик запросов](lib/pay_compiler/emission/ruby_service/contracts_emitter.rb) сопоставляет действие платформы с операцией провайдера. Ниже приведены отдельные строки сгенерированного сервиса.

```ruby
CREATE_PATH = "/payouts"

def create_request(operation, request_method = "create")
  action = request_method_action(request_method)
  return unsupported_request_method_failure(request_method) if action.nil?
  # …
end
```

[Профиль Space Payments](profiles/space_payments.v1.yml) определяет, как созданный класс взаимодействует с `Provider::BaseService`. Например, `request_method` задаёт действие шлюза, такое как `sbp`, `cancel` или `status`. HTTP-метод сервис определяет по спецификации.

## Локальный пример

Нужны [Ruby 4.0.6](.ruby-version) и Bundler. Выполняйте команды из корня репозитория. Для установки зависимостей может потребоваться интернет. В примере используются локальный имитатор и вымышленные данные. Не вводите реальные платёжные реквизиты или ключи провайдера.

```bash
bundle install
./integrate --spec docs/provider_api.yaml --provider novapay --lang ruby --output output/novapay
```

Посмотрите результаты в каталоге `output/novapay/`.

| Файл | Что проверить |
| --- | --- |
| `novapay_service.rb` и `novapay_service.rb.map.json` | Сверьте путь запроса со спецификацией. Карта соответствий связывает строки кода со строками входного документа. |
| `INTEGRATION.md` и `fixtures.json` | Изучите принятые допущения и примеры сообщений. |
| `diagnostics.json`, `SAFETY.md` и `generation.json` | Проверьте риски и решение о допуске. Файлы могут появиться и при запрете выпуска. |

После генерации выполните из корня репозитория следующую команду.

```bash
(cd output/novapay && ruby conformance/run.rb)
```

Проверка запускает локальный HTTP-сервер, имитирует создание выплаты, повторный запрос, изменения статуса и уведомления. Посмотрите число ошибок в итоговой сводке. Сервис и имитатор используют одно прочтение спецификации, поэтому общая ошибка может остаться незамеченной. Перед внедрением нужны независимая сверка контракта и проверка в тестовой среде провайдера.

## Проверка компилятора и своя спецификация

```bash
bundle exec rake check
bundle exec rake conformance
```

Первая [задача](Rakefile) запускает тесты и проверку стиля. Без необязательного корпуса внешних спецификаций часть тестов пропускается. Вторая сверяет поведение с [сохранёнными ожиданиями](test/conformance/expectations.yml). Для этого набора команда описала 88 проверок на десяти спецификациях.

[Консольная программа](lib/pay_compiler/cli.rb) принимает OpenAPI 3.0, OpenAPI 3.1 и Swagger 2.0 в формате YAML или JSON. Для другого тестового провайдера замените `my-spec.yaml` своим документом. Уточните спорные решения у провайдера и запишите ответы в файл.

```bash
./integrate resolve --spec my-spec.yaml --provider sample --lock decisions.lock.yml
./integrate --spec my-spec.yaml --provider sample --lang ruby --lock decisions.lock.yml --output output/sample
```

Ответы привязаны к контрольной сумме спецификации. При изменении документа проверьте их заново.

[Устройство компилятора](docs/HOW_IT_WORKS.md) · [Результаты испытаний](docs/evidence/) · [Лицензия MIT](LICENSE)
