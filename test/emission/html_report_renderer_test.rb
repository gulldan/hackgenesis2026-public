# frozen_string_literal: true

require_relative "test_helper"
require "pay_compiler"
require "pay_compiler/emission/html_report_renderer"

class HtmlReportRendererTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  PROFILE = File.join(ROOT, "profiles/space_payments.v1.yml")

  INJECTION = "<script>alert(1)</script>"
  MALICIOUS_SPEC = <<~YAML
    openapi: 3.0.3
    info:
      title: "Evil <script>alert(1)</script> Provider"
      version: "1.0"
    servers:
      - url: https://api.evil.example
    paths:
      /payouts:
        post:
          operationId: "createPayout"
          summary: "Create <script>alert(1)</script> payout"
          description: |
            <script>alert(1)</script>
            <img src=x onerror="alert(2)">
          requestBody:
            required: true
            content:
              application/json:
                schema:
                  type: object
                  required: [amount, currency]
                  properties:
                    amount:
                      type: integer
                      description: "<script>alert(1)</script> unclear units"
                    currency:
                      type: string
                      enum: ["RUB"]
          responses:
            '201':
              description: "created <script>alert(1)</script>"
              content:
                application/json:
                  schema:
                    type: object
                    properties:
                      id: { type: string }
                      status:
                        type: string
                        enum: ["<script>alert(1)</script>", "completed"]
  YAML

  def test_renders_a_complete_self_contained_document
    html = render_fixture

    assert html.start_with?("<!DOCTYPE html>\n<html lang=\"en\">"), html[0, 80]
    assert html.end_with?("</html>\n")
    assert_includes html, "<style>"
    assert_equal 1, html.scan("<script>").length, "exactly one inline script is expected"
    refute_includes html, "<link"
    refute_includes html, "@import"
    refute_match(%r{(?:src|href)="(?:https?:)?//}, html, "no external resource may be referenced")
    refute_match(/https?:\/\/(?:cdn|fonts|unpkg|ajax)/, html)
  end

  def test_header_states_every_reproducibility_fact
    html = render_fixture

    assert_includes html, "NovaPay"
    assert_includes html, "sha256:abc123"
    assert_includes html, "Specification SHA-256"
    assert_includes html, "Target profile"
    assert_includes html, "Optimization"
    assert_includes html, "Compiler"
  end

  def test_reports_pipeline_stages_with_real_counts
    html = render_fixture

    assert_includes html, "Source → AST"
    assert_includes html, "AST → HIR"
    assert_includes html, "HIR → MIR"
    assert_includes html, "MIR → artifacts"
    assert_includes html, "<div><dt>operations</dt><dd>3</dd></div>"
    assert_includes html, "<div><dt>contract procedures</dt><dd>4/4</dd></div>"
    refute_match(/\d+(?:\.\d+)?\s*% confiden/i, html, "the report must not invent confidence percentages")
  end

  def test_distinguishes_generated_self_consistency_from_provider_certification
    html = render_fixture
    verification = html[/<section id="verification">.*?<\/section>/m]

    refute_nil verification
    assert_includes verification, "generated_self_consistency_regression"
    assert_includes verification, "available_not_run"
    assert_includes verification, "Independent provider certification"
    assert_includes verification, "not_run"
    assert_includes verification, "share this verified compilation"
  end

  def test_lists_operations_with_direction_role_and_classification
    html = render_fixture
    operations = html[/<section id="operations">.*?<\/section>/m]

    refute_nil operations
    assert_includes operations, "createPayout"
    assert_includes operations, "check_conditions + create_request"
    assert_includes operations, "process_callback"
    assert_includes operations, "fetch_status"
    assert_includes operations, ">inbound<"
    assert_includes operations, ">outbound<"
    assert_match(/badge b-(?:explicit|inferred|unresolved)/, operations)
  end

  def test_type_map_covers_money_id_status_and_instant
    html = render_fixture
    types = html[/<section id="types">.*?<\/section>/m]

    refute_nil types
    assert_includes types, "<code>Money</code>"
    assert_includes types, "<code>Id</code>"
    assert_includes types, "<code>Status</code>"
    assert_includes types, "<code>Instant</code>"
    assert_includes types, "× 100.0"
    assert_includes types, "Status&lt;space&gt;"
    assert_includes types, "in_progress"
  end

  def test_diagnostics_carry_catalog_explanations_and_pointers
    html = render_fixture

    assert_includes html, "SPEC-EXAMPLE-001"
    assert_includes html, "Example violates its schema"
    assert_includes html, PayCompiler::Diagnostics::Catalog.fetch("SPEC-EXAMPLE-001")[:explanation]
    assert_includes html, "#/components/schemas/Error"
    assert_includes html, "<details class=\"diag sev-warning\""
  end

  def test_diagnostics_and_details_do_not_republish_credentials_or_payment_data
    diagnostic_class = Struct.new(:code, :severity, :message, :source, :hint, :details, keyword_init: true)
    compilation = EmissionFixture.compilation
    compilation.diagnostics = [
      diagnostic_class.new(
        code: "SPEC-EXAMPLE-001",
        severity: :warning,
        message: "invalid PAN 4111111111111111 with Authorization: Bearer bearer-leak-canary",
        source: { pointer: "#/components/schemas/Card", card: { number: "5105105105105100" } },
        hint: "client_secret=secret-leak-canary",
        details: {
          api_secret: "sk_live_diagnostic_canary",
          card: { number: "4111111111111111", holder: "Jane Doe" },
          billing_address: { line1: "123 Main St" }
        }
      )
    ]

    html = PayCompiler::Emission::HtmlReportRenderer.new(compilation).render

    %w[
      4111111111111111 5105105105105100 bearer-leak-canary secret-leak-canary
      sk_live_diagnostic_canary Jane\ Doe 123\ Main\ St
    ].each { |value| refute_includes html, value }
    assert_includes html, "[REDACTED]"
    assert_includes html, "4000000000000000"
  end

  def test_provenance_links_generated_lines_to_the_source_map
    html = render_fixture

    assert_includes html, "<section id=\"provenance\">"
    assert_includes html, "nova_pay_service.rb:"
    assert_match(/<article class="prov(?: thin)?" id="prov-1">/, html)
    assert_includes html, "class=\"ln prov\""
    assert_match(/<a class="no" href="#prov-\d+">/, html)
  end

  def test_output_is_byte_for_byte_deterministic
    first = render_fixture
    second = render_fixture

    assert_equal first, second
    refute_match(/\b20\d{2}-\d{2}-\d{2}T\d{2}:\d{2}/, first, "no generation timestamp may appear")
    refute_match(/[Gg]enerated (?:at|on)\b/, first)
  end

  def test_escapes_hostile_text_from_the_compilation
    compilation = EmissionFixture.compilation
    compilation.provider_name = "NovaPay"
    compilation.operations.first.path = "/payouts#{INJECTION}"
    compilation.diagnostics = [
      FakeDiagnostic.new(
        code: "SPEC-EXAMPLE-001",
        severity: :warning,
        message: "boom #{INJECTION} <img src=x onerror=alert(2)>",
        source: { pointer: "#/components/schemas/#{INJECTION}" },
        hint: "\" onmouseover=\"alert(3)"
      )
    ]

    html = PayCompiler::Emission::HtmlReportRenderer.new(compilation).render

    refute_includes html, INJECTION
    refute_includes html, "<img src=x"
    refute_includes html, "onmouseover=\"alert"
    assert_includes html, "&lt;img src=x onerror=alert(2)&gt;"
    assert_includes html, "&lt;script&gt;alert(1)&lt;/script&gt;"
    assert_equal 1, html.scan("<script>").length
    assert_equal 1, html.scan("</script>").length
  end

  def test_escapes_hostile_text_coming_from_the_specification_file
    with_spec(MALICIOUS_SPEC) do |path|
      html = render_compiled(path, "evilpay")

      refute_includes html, INJECTION
      refute_includes html, "onerror=\"alert(2)\""
      assert_includes html, "&lt;script&gt;alert(1)&lt;/script&gt;"
      assert_equal 1, html.scan("<script>").length, "the specification must not be able to open a script element"
      assert_equal 1, html.scan("</script>").length
      assert_includes html, "&lt;img src=x onerror=&quot;alert(2)&quot;&gt;"
    end
  end

  def test_renders_real_specification_fragments_next_to_generated_code
    spec = File.join(ROOT, "docs/provider_api.yaml")
    skip("#{spec} is unavailable") unless File.file?(spec)

    html = render_compiled(spec, "novapay")

    assert_includes html, "provider_api.yaml"
    assert_includes html, "#/paths/~1payouts/post"
    assert_includes html, "operationId: createPayout"
    assert_includes html, "exact node"
    assert_includes html, "<div><dt>pointer spans</dt>"
    assert_includes html, "MIR instructions"
    # Match the root as a path prefix, not as a bare substring: a short root
    # such as /app also occurs inside "content/application~1json".
    refute_includes html, "#{ROOT}/", "absolute host paths must not leak into the report"
  end

  def test_marks_unresolved_decisions_without_inventing_a_value
    spec = File.join(ROOT, "docs/specs/broken/no-money-evidence.yaml")
    skip("#{spec} is unavailable") unless File.file?(spec)

    html = render_compiled(spec, "vague")

    assert_includes html, "MONEY-UNIT-UNRESOLVED"
    assert_includes html, "badge b-unresolved"
    assert_includes html, "unresolved (emitted fail-safe scale"
  end

  def test_survives_a_specification_that_cannot_be_read
    compilation = EmissionFixture.compilation
    compilation.source_path = "/nonexistent/does-not-exist.yaml"

    html = PayCompiler::Emission::HtmlReportRenderer.new(compilation).render

    assert_includes html, "not readable at render time"
    assert_includes html, "<div><dt>status</dt><dd>not available</dd></div>"
  end

  private

  def render_fixture
    PayCompiler::Emission::HtmlReportRenderer.new(EmissionFixture.compilation).render
  end

  def render_compiled(spec_path, provider)
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: spec_path,
      provider_name: provider,
      profile: PayCompiler::Domain::TargetProfile.load(PROFILE),
      optimize: false
    )
    refute_nil result.compilation, "compilation failed: #{result.diagnostics.join("\n")}"
    PayCompiler::Emission::HtmlReportRenderer.new(result.compilation).render
  end

  def with_spec(contents)
    Dir.mktmpdir("paycompiler-html") do |directory|
      path = File.join(directory, "spec.yaml")
      File.binwrite(path, contents)
      yield path
    end
  end
end
