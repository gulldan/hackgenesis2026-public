**English** · [Русский](README.ru.md)

# PayCompiler

Turn a payment provider's OpenAPI document into a Ruby service, test fixtures and a local provider simulator. The compiler also flags decisions that need a human review, such as which operation creates a payout or which status ends it.

What happens if a payment request is sent twice? We ran the generated Ruby service with the [fictional NovaPay specification](docs/provider_api.yaml) and its local simulator.

| Local check | Observed result |
| --- | --- |
| Submit a payout | The service called `POST /payouts` and saved the operation ID. |
| Repeat the same request | The simulator returned HTTP 409. The service recovered the original operation. |
| Review the contract | The compiler warned that the provider allows requests without an idempotency key, the identifier used to recognize retries. |

**20 checks passed** in the generated test suite. The service and simulator use the same specification. The audit still calls for manual review. No payment was sent to an external provider.

**HackGenesis 2026 · Space Payments challenge**  
Team Kvadriceps — Roman Gromov, Rustam Sakhabutdinov and Maksim Kleshchenok.

## From a specification to Ruby

The challenge uses a fictional provider called NovaPay. This excerpt identifies the payout endpoint in the [OpenAPI input](docs/provider_api.yaml). The full document also includes request and response schemas.

```yaml
paths:
  /payouts:
    post:
      operationId: createPayout
```

The [Ruby generator](lib/pay_compiler/emission/ruby_service/definitions_emitter.rb) records the path in the service. The [request handler](lib/pay_compiler/emission/ruby_service/contracts_emitter.rb) maps the platform's requested action to the provider operation. These are selected lines from the generated service.

```ruby
CREATE_PATH = "/payouts"

def create_request(operation, request_method = "create")
  action = request_method_action(request_method)
  return unsupported_request_method_failure(request_method) if action.nil?
  # …
end
```

The [Space Payments profile](profiles/space_payments.v1.yml) defines how the generated class interacts with `Provider::BaseService`. For example, `request_method` names a gateway action such as `sbp`, `cancel` or `status`. The service determines the HTTP verb from the specification.

## Run the local example

Use [Ruby 4.0.6](.ruby-version) and Bundler. Start in the repository root. Installing dependencies may require internet access. The example uses a local simulator and synthetic fixtures. Do not supply real payment details or provider credentials.

```bash
bundle install
./integrate --spec docs/provider_api.yaml --provider novapay --lang ruby --output output/novapay
```

Inspect the generated files in `output/novapay/`.

| File | What to check |
| --- | --- |
| `novapay_service.rb` and `novapay_service.rb.map.json` | Compare the request path with the source specification. Use the mapping to trace generated code back to the input. |
| `INTEGRATION.md` and `fixtures.json` | Review the assumptions and sample messages. |
| `diagnostics.json`, `SAFETY.md` and `generation.json` | Check the reported risks and release decision. Files can exist even if the compiler blocks release. |

Run this command from the repository root after generation.

```bash
(cd output/novapay && ruby conformance/run.rb)
```

The harness starts a local HTTP simulator and exercises payout creation, duplicate submission, status changes and callbacks. Review the summary for failures. The service and simulator share the same interpretation of the specification. Both can agree on an incorrect interpretation. A passing run still requires independent contract review and testing in the provider's sandbox before deployment.

## Test the compiler or use your own specification

```bash
bundle exec rake check
bundle exec rake conformance
```

The first [task](Rakefile) runs tests and lint checks. Some tests skip when the optional external corpus is absent. The second compares generated behavior with [recorded expectations](test/conformance/expectations.yml). The team documented 88 checks across ten specifications in that regression suite.

The [CLI](lib/pay_compiler/cli.rb) accepts OpenAPI 3.0, OpenAPI 3.1 and Swagger 2.0 in YAML or JSON. For a separate test provider, replace `my-spec.yaml` with your document. Review unresolved decisions with the provider and record the answers in a file.

```bash
./integrate resolve --spec my-spec.yaml --provider sample --lock decisions.lock.yml
./integrate --spec my-spec.yaml --provider sample --lang ruby --lock decisions.lock.yml --output output/sample
```

The answers are tied to the specification's digest. Review them again when the document changes.

[Compiler design · Russian](docs/HOW_IT_WORKS.md) · [Test evidence](docs/evidence/) · [MIT license](LICENSE)

[Pitch · PDF, Russian](docs/PayCompiler_Hackathon_Pitch_RU.pdf) · [Sample specification](docs/provider_api.yaml) · [Testing and limitations · Russian](docs/TESTING.md)
