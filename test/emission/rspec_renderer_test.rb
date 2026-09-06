# frozen_string_literal: true

require_relative "test_helper"

require "bigdecimal"
require "openssl"
require "open3"
require "rbconfig"
require "ripper"
require "pay_compiler"
require "pay_compiler/emission/rspec_renderer"
require_relative "../support/target_profile_fixture"

# The generated suite claims that its examples enumerate the MIR control-flow
# graph. These tests hold it to that claim: the example count per procedure must
# match the terminator, every example must carry its provenance, and every
# expectation the renderer writes down must actually hold when replayed against
# the service the same compilation emits.
class EmissionRSpecRendererTest < Minitest::Test
  ROOT = File.expand_path("../..", __dir__)
  REFERENCE_SPECS = {
    "novapay" => "docs/provider_api.yaml",
    "fintrail" => "docs/specs/fintrail.yaml",
    "steppepay" => "docs/specs/steppepay.yaml",
    "cascade" => "docs/specs/cascade.yaml"
  }.freeze
  REFERENCE_CURRENCIES = {
    "novapay" => "RUB",
    "fintrail" => "EUR",
    "steppepay" => "KZT",
    "cascade" => "USD"
  }.freeze

  StubResponse = Struct.new(:code, :body)

  # Compiling the reference specifications is the slow part, so every example
  # group shares one provider-compatible test compilation per provider.
  class << self
    def reference_cache
      @reference_cache ||= {}
    end
  end

  # The same transport double the generated suite writes for itself: no webmock,
  # no sockets, a canned status and body.
  class StubClient
    attr_reader :requests

    def initialize(status: nil, body: {}, responses: nil)
      @status = status
      @body = body
      @responses = Array(responses).dup
      @requests = []
    end

    def request(method, path, payload: nil, headers: {})
      @requests << { "method" => method.to_s, "path" => path.to_s, "payload" => payload, "headers" => headers }
      response = @responses.empty? ? { status: @status, body: @body } : @responses.shift
      body = response.fetch(:body)
      StubResponse.new(response.fetch(:status).to_s, body.is_a?(String) ? body : JSON.generate(body))
    end
  end

  def test_renders_syntactically_valid_ruby_for_the_emission_fixture
    rendered = render(fixture_context)

    assert Ripper.sexp(rendered), "generated RSpec did not parse"
    assert_includes rendered, "RSpec.describe Provider::NovaPayService do"
    assert_equal "nova_pay_service_spec.rb", renderer(fixture_context).filename
  end

  def test_renders_syntactically_valid_ruby_for_every_reference_specification
    each_reference do |provider, context, _compilation|
      rendered = render(context)

      assert Ripper.sexp(rendered), "#{provider}: generated RSpec did not parse"
      assert rendered.start_with?("# frozen_string_literal: true\n"), provider
      assert_includes rendered, "require_relative \"conformance/platform_contract\""
      assert_includes rendered, "require_relative \"#{provider}_service\""
    end
  end

  # create_request gets exactly one example per target of the MIR switch.
  def test_create_request_example_count_equals_the_mir_switch_targets
    each_reference do |provider, context, compilation|
      targets = compilation.mir.procedure(:create_request).terminator.targets
      rendered = render(context)

      assert_equal targets.length, group_example_count(rendered, "#create_request"),
        "#{provider}: expected one example per switch target #{targets.keys.inspect}"
      targets.each_key do |target|
        assert_includes rendered, "switch %response.status [#{target} -> #{targets.fetch(target)}]", provider
      end
    end
  end

  def test_fetch_status_and_callback_examples_follow_their_terminators
    each_reference do |provider, context, compilation|
      rendered = render(context)
      fetch_targets = compilation.mir.procedure(:fetch_status).terminator.targets

      assert_equal fetch_targets.length, group_example_count(rendered, "#fetch_status"), provider

      callback = compilation.mir.procedure(:process_callback).terminator
      expected = callback.opcode == :switch ? callback.targets.length : 1

      assert_equal expected, group_example_count(rendered, "#process_callback"), provider
    end
  end

  def test_output_is_byte_for_byte_deterministic
    each_reference do |provider, context, _compilation|
      assert_equal render(context), PayCompiler::Emission::RSpecRenderer.new(context).render, provider
      refute_includes render(context), ROOT, "#{provider}: leaked a host specific path"
    end
  end

  # Traceability is the product, not a nicety: every example names the MIR node
  # it came from and the diagnostic code or JSON Pointer behind that node.
  def test_every_example_carries_its_origin
    contexts = [fixture_context] + REFERENCE_SPECS.keys.map { |provider| reference(provider).fetch(:context) }
    contexts.each do |context|
      rendered = render(context)
      examples = 0
      rendered.lines.map(&:chomp).each_with_index do |line, index|
        next unless line.start_with?('    it "')

        examples += 1
        comments = preceding_comments(rendered, index)

        assert comments.any? { |comment| comment.start_with?("MIR ") }, "no MIR origin for #{line.strip}"
        assert comments.any? { |comment| comment.match?(/\A[A-Z][A-Z0-9]+(?:-[A-Z0-9]+)+/) || comment.include?("#/") },
          "no diagnostic code or JSON Pointer for #{line.strip}"
      end
      assert_operator examples, :>, 0
    end
  end

  def test_polling_only_provider_gets_no_signature_examples
    context = reference("steppepay").fetch(:context)
    rendered = render(context)

    assert_equal 0, group_example_count(rendered, "callback signature verification")
    refute_match(/MIR process_callback: verify_signature/, rendered)
    refute_match(/^require "openssl"$/, rendered)
    refute_match(/CALLBACK_SECRET/, rendered)
    assert_includes rendered, "provider.callback_not_supported"
    assert_equal 1, group_example_count(rendered, "#process_callback")
  end

  # Three envelope shapes are covered: raw bytes with a signature, the parsed
  # body the platform delivers (with and without a signature header), and the
  # helper path a platform without the atomic hook takes.
  def test_webhook_providers_get_one_example_per_signature_behavior
    %w[novapay fintrail cascade].each do |provider|
      rendered = render(reference(provider).fetch(:context))

      assert_equal 6, group_example_count(rendered, "callback signature verification"), provider
      assert_includes rendered, "rejects an unsigned callback", provider
      assert_includes rendered, "rejects a callback whose signature does not match the raw body", provider
      assert_includes rendered, "processes a callback delivered as parsed JSON", provider
      assert_includes rendered, "does not match the canonical body", provider
      assert_includes rendered, "through the platform's approve helper when no", provider
      assert_includes rendered, "verify_signature algorithm=", provider
    end
  end

  # The generated suite must stay on rspec plus the standard library.
  def test_generated_suite_pulls_in_no_external_gems
    each_reference do |provider, context, _compilation|
      rendered = render(context)
      requires = rendered.scan(/^require(?:_relative)? "([^"]+)"/).flatten

      assert_empty(requires - %W[bigdecimal json openssl conformance/platform_contract #{provider}_service], provider)
      refute_match(/^require ["'](?!bigdecimal|json|openssl)/, rendered, provider)
      refute_includes rendered, "Net::HTTP", provider
      refute_includes rendered, "stub_request(", provider
    end
  end

  # Example data is contract evidence, so it comes out of the specification's own
  # examples rather than being invented by the generator.
  def test_request_payload_matches_the_provider_request_example
    context = reference("novapay").fetch(:context)
    fixtures = JSON.parse(PayCompiler::Emission::FixtureRenderer.new(context).render)
    renderer = renderer(context)

    assert_equal fixtures.dig("create_request", "request"), renderer.expected_request_payload
    assert_equal "op_abc123", renderer.operation_attributes.fetch(:id)
    assert_equal BigDecimal("15000.0"), renderer.operation_attributes.fetch(:amount)
    assert_includes render(context), fixtures.dig("callback", "payload", "payout_id")
  end

  def test_money_example_pins_the_float_truncation_trap
    rendered = render(reference("novapay").fetch(:context))

    assert_includes rendered, "scale input=%amount factor=100 exact=true"
    assert_includes rendered, 'expect(service.send(:encode_money, BigDecimal("19.99"), build_operation)).to eq(1999)'
    assert_includes rendered, 'expect(service.send(:encode_money, BigDecimal("19.99"), build_operation)).not_to eq(1998)'
    assert_includes rendered, 'expect(service.send(:decode_money, 1999, build_operation)).to eq("19.99")'
  end

  def test_fixture_currency_uses_the_target_profiles_nominal_money_currency
    context = reference("cascade").fetch(:context)

    assert_equal "USD", renderer(context).operation_attributes.fetch(:currency)
  end

  def test_one_example_per_map_status_table_entry
    each_reference do |provider, context, compilation|
      table = compilation.mir.procedure(:create_request).instructions
        .find { |instruction| instruction.opcode == :map_status }&.arguments&.fetch(:table, nil)
      next if table.nil?

      rendered = render(context)

      assert_equal table.length, group_example_count(rendered, "provider status vocabulary"), provider
      table.each do |provider_status, platform_status|
        assert_includes rendered, "map_status, #{provider_status.to_s.inspect})).to eq(#{platform_status.inspect})", provider
      end
    end
  end

  def test_final_status_is_not_reverted_by_a_later_callback
    %w[novapay fintrail cascade].each do |provider|
      rendered = render(reference(provider).fetch(:context))

      assert_equal 1, group_example_count(rendered, "callback ordering"), provider
      assert_includes rendered, "STATUS-MONOTONIC-001", provider
      assert_includes rendered, "expect(service.transitions.map(&:first)).to eq([:approve_operation])", provider
    end
  end

  def test_external_id_guard_exists_without_max_length_and_checks_shape
    compilation = Marshal.load(Marshal.dump(EmissionFixture.compilation))
    schema = compilation.operations.find { |operation| operation.role == :create }.request_schema
    schema.fetch(:properties).fetch(:external_id).delete(:maxLength)
    context = PayCompiler::Emission::Context.new(compilation)
    generated = renderer(context)
    guard = generated.examples.find do |example|
      example.fact[:kind] == :guard && example.fact[:failure] == "external_id_invalid"
    end

    refute_nil guard
    assert_nil context.external_id_max_length
    assert_includes generated.render, "build_operation(id: nil)"
    assert_includes generated.render, 'build_operation(id: "")'
    assert_includes generated.render, "build_operation(id: {})"
    refute_includes generated.render, 'build_operation(id: "x" *'
  end

  # The strongest check available without running rspec: replay every generated
  # expectation against the service the very same compilation emits.
  def test_generated_expectations_hold_against_the_generated_service
    REFERENCE_SPECS.each_key do |provider|
      context = reference(provider).fetch(:context)
      replay_examples(provider, context)
    end
    replay_examples("nova_pay", fixture_context)
  end

  # This is an artifact-runtime check, not a provider oracle: it executes the
  # exact emitted RSpec file and still reports independent certification as
  # not_run elsewhere in the generated artifacts.
  def test_emitted_rspec_file_executes_in_a_fresh_process
    context = reference("novapay").fetch(:context)

    Dir.mktmpdir("paycompiler-emitted-rspec-") do |directory|
      conformance = File.join(directory, "conformance")
      Dir.mkdir(conformance)
      File.write(File.join(directory, context.service_filename),
        PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      File.write(File.join(conformance, "platform_contract.rb"),
        PayCompiler::Conformance::HarnessRenderer.new(context).render)
      spec_path = File.join(directory, renderer(context).filename)
      File.write(spec_path, renderer(context).render)

      stdout, stderr, status = Open3.capture3(
        RbConfig.ruby,
        Gem.bin_path("rspec-core", "rspec"),
        spec_path,
        "--format", "progress",
        "--no-color",
        chdir: directory
      )

      assert(status.success?, "emitted RSpec failed:\n#{stdout}\n#{stderr}")
      summary = stdout.match(/(\d+) examples?, 0 failures?/)
      refute_nil(summary, "emitted RSpec printed no zero-failure summary:\n#{stdout}")
      assert_operator(Integer(summary[1]), :>, 0, "emitted RSpec executed no examples")
    end
  end

  private

  def renderer(context)
    PayCompiler::Emission::RSpecRenderer.new(context)
  end

  def render(context)
    (@rendered ||= {})[context.object_id] ||= renderer(context).render
  end

  def fixture_context
    @fixture_context ||= PayCompiler::Emission::Context.new(EmissionFixture.compilation)
  end

  def each_reference
    REFERENCE_SPECS.each_key do |provider|
      entry = reference(provider)
      yield provider, entry.fetch(:context), entry.fetch(:compilation)
    end
  end

  def reference(provider)
    cache = self.class.reference_cache
    cache[provider] ||= begin
      path = File.join(ROOT, REFERENCE_SPECS.fetch(provider))
      profile = TargetProfileFixture.for_currency(REFERENCE_CURRENCIES.fetch(provider))
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: path, provider_name: provider, profile: profile
      )
      raise "could not analyze #{path}: #{result.diagnostics.join(', ')}" unless result.compilation

      { compilation: result.compilation, context: PayCompiler::Emission::Context.new(result.compilation) }
    end
  end

  def group_example_count(rendered, group)
    body = rendered[/^  describe #{Regexp.escape(group.inspect)} do$(.*?)^  end$/m]
    body ? body.scan(/^    it "/).length : 0
  end

  def preceding_comments(rendered, index)
    lines = rendered.lines.map(&:chomp)
    comments = []
    cursor = index - 1
    while cursor >= 0 && lines[cursor].start_with?("    # ")
      comments.unshift(lines[cursor].delete_prefix("    # "))
      cursor -= 1
    end
    comments
  end

  # --- replay -------------------------------------------------------------

  def replay_examples(provider, context)
    service_class = load_service(context)
    with_environment(context) do
      renderer(context).examples.each do |example|
        replay(provider, context, service_class, renderer(context), example)
      end
    end
  ensure
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
  end

  def replay(provider, context, service_class, renderer, example)
    label = "#{provider} / #{example.group} / #{example.description}"
    fact = example.fact
    case fact[:kind]
    when :guard then replay_guard(label, service_class, renderer, fact)
    when :switch then replay_switch(label, context, service_class, renderer, fact)
    when :signature then replay_signature(label, context, service_class, fact)
    when :money then replay_money(label, service_class, fact)
    when :map_status
      assert_equal fact[:platform_status], build_service(service_class).send(:map_status, fact[:provider_status]), label
    when :unsupported then replay_unsupported(label, service_class, renderer, fact)
    when :ordering then replay_ordering(label, context, service_class, renderer, fact)
    end
  end

  def replay_guard(label, service_class, renderer, fact)
    service = build_service(service_class)
    operation = operation_double(renderer)

    refute failed_result?(service.check_conditions(operation, "create")), "#{label}: baseline rejected"
    assert failed_result?(service.check_conditions(operation_double(renderer, fact.fetch(:overrides)), "create")), label
  end

  def replay_switch(label, context, service_class, renderer, fact)
    return replay_callback_switch(label, context, service_class, fact) if fact[:procedure] == "process_callback"

    responses = fact[:responses]
    client = if responses
               StubClient.new(responses: responses)
             else
               StubClient.new(status: fact.fetch(:code), body: fact.fetch(:body))
             end
    service = build_service(service_class, client)
    operation = operation_double(renderer)
    result = fact[:procedure] == "create_request" ? service.create_request(operation, "create") : service.fetch_status(operation)

    if fact[:failure]
      assert failed_result?(result), "#{label}: expected a failure"
      assert_equal "provider.#{fact[:error]}", failure_message(result), label
      assert_equal responses.length, client.requests.length, label if responses
    else
      refute failed_result?(result), "#{label}: expected a success, got #{result.inspect}"
      assert_equal fact[:platform_status], result_field(result, :status), label
      assert_equal fact[:amount], result_field(result, :amount), label if fact[:amount]
      assert_equal(responses ? responses.length : 1, client.requests.length, label)
      if fact[:procedure] == "create_request"
        assert_equal renderer.expected_request_payload, client.requests.first["payload"], label
        if context.idempotency_header
          assert client.requests.first["headers"].key?(context.idempotency_header), label
        end
      else
        assert_nil client.requests.first["payload"], label
      end
    end
  end

  def replay_callback_switch(label, context, service_class, fact)
    service = build_service(service_class, StubClient.new(status: 200), accept_signature: true)
    result = service.process_callback(callback_envelope(context, fact.fetch(:body)))
    if fact[:failure]
      assert failed_result?(result), label
      assert_equal fact[:failure], failure_message(result), label
      assert_empty service.transitions, label
      return
    end

    case fact[:target]
    when "approved"
      assert_equal [[:approve_operation, fact[:provider_id]]], service.transitions, label
      refute failed_result?(result), label
    when "rejected"
      assert_equal [[:reject_operation, fact[:provider_id], fact[:reason]]], service.transitions, label
    when "_"
      assert failed_result?(result), label
      assert_equal fact.fetch(:failure), failure_message(result), label
      assert_empty service.transitions, label
    else
      refute failed_result?(result), label
      assert_equal fact[:target], result_field(result, :status), label
      assert_empty service.transitions, label
    end
  end

  def replay_signature(label, context, service_class, fact)
    case fact.fetch(:mode)
    when :parsed then return replay_parsed_delivery(label, service_class, fact)
    when :reserialized_invalid then return replay_reserialized_forgery(label, context, service_class, fact)
    when :helpers then return replay_helper_transition(label, context, service_class, fact)
    end

    service = build_service(service_class)
    result = service.process_callback(callback_envelope(context, fact.fetch(:body), signature: fact.fetch(:mode)))
    if fact[:failure]
      assert failed_result?(result), label
      assert_equal fact[:failure], failure_message(result), label
    else
      refute failed_result?(result), "#{label}: #{result.inspect}"
    end
  end

  # The platform's own envelope: the parsed body, nothing else.
  def replay_parsed_delivery(label, service_class, fact)
    service = build_service(service_class)
    result = service.process_callback(fact.fetch(:body))

    refute failed_result?(result), "#{label}: #{result.inspect}"
    assert_equal [[:approve_operation, fact.fetch(:provider_id)]], service.transitions, label
  end

  def replay_reserialized_forgery(label, context, service_class, fact)
    result = build_service(service_class).process_callback(
      "body" => fact.fetch(:body), "headers" => { context.signature_header => "0" * 64 }
    )

    assert failed_result?(result), label
    assert_equal fact.fetch(:failure), failure_message(result), label
  end

  def replay_helper_transition(label, context, service_class, fact)
    service = build_service(service_class, StubClient.new(status: 200), accept_signature: true)
    service.singleton_class.send(:remove_method, context.callback_transition_method.to_sym)
    result = service.process_callback(callback_envelope(context, fact.fetch(:body)))

    refute failed_result?(result), "#{label}: #{result.inspect}"
    assert_equal [[:approve_operation, fact.fetch(:provider_id)]], service.transitions, label
  end

  def replay_money(label, service_class, fact)
    service = build_service(service_class)
    operation = { "currency" => fact.fetch(:currency) }

    assert_equal fact.fetch(:encoded), service.send(:encode_money, BigDecimal(fact.fetch(:sample)), operation), label
    assert_equal fact.fetch(:decoded), service.send(:decode_money, fact.fetch(:encoded), operation), label
    round_trip = service.send(
      :decode_money,
      service.send(:encode_money, BigDecimal(fact.fetch(:round_trip)), operation),
      operation
    )

    assert_equal fact.fetch(:round_trip), round_trip, label
  end

  def replay_unsupported(label, service_class, renderer, fact)
    service = build_service(service_class)
    result = if fact[:procedure] == "process_callback"
               service.process_callback({})
             else
               service.public_send(fact[:procedure], operation_double(renderer))
             end

    assert failed_result?(result), label
    assert_equal fact[:failure], failure_message(result), label
  end

  def replay_ordering(label, context, service_class, renderer, fact)
    service = build_service(service_class, StubClient.new(status: 200), accept_signature: true)
    bodies = renderer.examples.select { |example| example.fact[:kind] == :switch && example.fact[:procedure] == "process_callback" }
    final = bodies.find { |example| example.fact[:target] == fact[:platform_status] }.fact.fetch(:body)
    later = fact.fetch(:later_body)

    service.process_callback(callback_envelope(context, final))
    assert_equal [fact[:action]], service.transitions.map(&:first), label
    result = service.process_callback(callback_envelope(context, later))

    assert_equal [fact[:action]], service.transitions.map(&:first), "#{label}: a late callback reverted the decision"
    assert_equal fact[:platform_status], result_field(result, :status), label
  end

  # --- replay plumbing ----------------------------------------------------

  def load_service(context)
    Object.send(:remove_const, :Provider) if Object.const_defined?(:Provider, false)
    namespace = Module.new
    namespace.const_set(:Result, EmissionContractResult)
    namespace.const_set(:BaseService, Class.new do
      def check_conditions(_operation, _request_method = "create")
        success
      end

      private

      def success(payload = nil)
        Provider::Result.succeeded(payload)
      end

      def failure(status, message, details = {})
        Provider::Result.failed(status, message, details)
      end
    end)
    Object.const_set(:Provider, namespace)
    Dir.mktmpdir("paycompiler-rspec") do |directory|
      path = File.join(directory, context.service_filename)
      File.write(path, PayCompiler::Emission::RubyServiceRenderer.new(context).render.content)
      load path
    end
    Provider.const_get("#{context.provider_class}Service")
  end

  def with_environment(context)
    values = { "#{context.env_prefix}_BASE_URL" => "https://#{context.provider_slug}.invalid" }
    context.operation_auth_plans.each_value do |authorization|
      authorization.fetch("credentials").each do |credential|
        values[credential.fetch("env")] = "test-#{context.provider_slug}-credential"
      end
    end
    values["#{context.env_prefix}_CALLBACK_SECRET"] = "test-#{context.provider_slug}-callback-secret" if context.callback?
    if context.signature_algorithm == "jws-rs256"
      values["#{context.env_prefix}_CALLBACK_PUBLIC_KEY"] = callback_signing_key(context).public_key.to_pem
    end
    saved = values.keys.to_h { |name| [name, ENV.fetch(name, nil)] }
    values.each { |name, value| ENV[name] = value }
    yield
  ensure
    saved.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  def build_service(service_class, client = StubClient.new(status: 200), accept_signature: false)
    service = service_class.allocate
    transitions = []
    callback_lock = Mutex.new
    callback_deliveries = {}
    callback_states = {}
    callback_platform_ids = {}
    service.define_singleton_method(:transitions) { transitions }
    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|
      wire_headers = service.send(:auth_headers, auth_role).merge(headers)
      client.request(method, path, payload: payload, headers: wire_headers)
    end
    service.define_singleton_method(:approve_operation) do |provider_id|
      transitions << [:approve_operation, provider_id]
      Provider::Result.succeeded(status: "approved", provider_operation_id: provider_id)
    end
    service.define_singleton_method(:reject_operation) do |provider_id, reason = nil|
      transitions << [:reject_operation, provider_id, reason]
      Provider::Result.succeeded(status: "rejected", provider_operation_id: provider_id, reason: reason)
    end
    transition_method = service_class.const_get(:CALLBACK_TRANSITION_METHOD)
    service.define_singleton_method(transition_method) do |provider_operation_id:, platform_operation_id:, platform_status:, delivery_id:, reason: nil, provider_amount: nil, provider_currency: nil, callback_audit:|
      provider_id = provider_operation_id.to_s
      callback_lock.synchronize do
        delivery_key = [provider_id, delivery_id.to_s]
        current = callback_states[provider_id]
        if callback_deliveries.key?(delivery_key)
          next Provider::Result.succeeded(status: current || platform_status, duplicate: true)
        end

        platform_id = platform_operation_id.to_s
        known_platform_id = callback_platform_ids[provider_id]
        if !platform_id.empty? && known_platform_id && known_platform_id != platform_id
          next Provider::Result.failed(:unprocessable_entity, "callback_platform_correlation_mismatch")
        end
        callback_platform_ids[provider_id] ||= platform_id unless platform_id.empty?
        callback_deliveries[delivery_key] = true
        if %w[approved rejected].include?(current)
          next Provider::Result.succeeded(status: current, ignored: "terminal")
        end

        callback_states[provider_id] = platform_status
        case platform_status
        when "approved" then service.send(:approve_operation, provider_id)
        when "rejected" then service.send(:reject_operation, provider_id, reason)
        else Provider::Result.succeeded(status: platform_status)
        end
      end
    end
    service.define_singleton_method(:valid_callback_signature?) { |_body, _signature| true } if accept_signature
    service
  end

  def operation_double(renderer, overrides = {})
    attributes = renderer.operation_attributes
    struct = (@operation_structs ||= {})[attributes.keys] ||= Struct.new(*attributes.keys, keyword_init: true)
    struct.new(**attributes.merge(overrides))
  end

  def callback_envelope(context, body, signature: :valid)
    raw_body = JSON.generate(body)
    header = context.signature_header
    headers = if header.nil? || signature == :missing
                {}
              elsif signature == :invalid
                { header => "0" * 64 }
              elsif context.signature_algorithm.to_s.match?(/\Ahmac[-_]?sha[-_]?256\z/)
                secret = ENV.fetch("#{context.env_prefix}_CALLBACK_SECRET")
                if context.signature_tolerance_seconds
                  timestamp = Time.now.to_i.to_s
                  digest = OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{raw_body}")
                  { header => "t=#{timestamp},v1=#{digest}" }
                else
                  { header => OpenSSL::HMAC.hexdigest("SHA256", secret, raw_body) }
                end
              elsif context.signature_algorithm == "jws-rs256"
                protected_segment = base64url(JSON.generate("alg" => "RS256", "kid" => "replay"))
                payload_segment = base64url(raw_body)
                signing_input = "#{protected_segment}.#{payload_segment}"
                bytes = callback_signing_key(context).sign(OpenSSL::Digest.new("SHA256"), signing_input)
                { header => "#{signing_input}.#{base64url(bytes)}" }
              else
                { header => "unverifiable-signature" }
              end
    { raw_body: raw_body, body: body, headers: headers }
  end

  def callback_signing_key(context)
    (@callback_signing_keys ||= {})[context.env_prefix] ||= OpenSSL::PKey::RSA.generate(2048)
  end

  def base64url(value)
    [value.to_s].pack("m0").tr("+/", "-_").delete("=")
  end

  def failed_result?(result)
    result.failed?
  end

  def failure_message(result)
    result.message
  end

  def result_field(result, name)
    data = result.data
    data.is_a?(Hash) ? (data[name] || data[name.to_s]) : nil
  end
end
