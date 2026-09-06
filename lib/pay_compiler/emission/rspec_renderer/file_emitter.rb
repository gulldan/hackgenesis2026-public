# frozen_string_literal: true

require_relative "../../conformance/verification_status"

module PayCompiler
  module Emission
    class RSpecFileEmitter
      GROUP_ORDER = RSpecRenderer::GROUP_ORDER

      def initialize(context, examples:, fixtures:, literals:)
        @context = context
        @examples = examples
        @fixtures = fixtures
        @literals = literals
      end

      def render
        @writer = LineWriter.new
        emit_file_header
        emit_support_constants
        writer << "RSpec.describe Provider::#{context.provider_class}Service do"
        emit_environment_hook
        emit_helpers
        emit_groups
        writer << "end"
        writer.to_s
      end

      private

      attr_reader :context, :examples, :fixtures, :literals, :writer

      def operation_attributes
        fixtures.operation_attributes
      end

      def rb(value)
        literals.rb(value)
      end

      def literal(value, indent = 0)
        literals.literal(value, indent)
      end

      def constant(suffix)
        literals.constant(suffix)
      end

      def prefix
        literals.prefix
      end

      def service_require
        literals.service_require
      end

      def callback_secret_env
        literals.callback_secret_env
      end

      def callback_public_key_env
        literals.callback_public_key_env
      end

      def signature_header
        literals.signature_header
      end

      def signature_algorithm
        literals.signature_algorithm
      end

      def hmac_sha256?
        literals.hmac_sha256?
      end

      def jws_rs256?
        literals.jws_rs256?
      end

      def spec_env
        literals.spec_env
      end

      def emit_file_header
        writer << "# frozen_string_literal: true"
        writer << ""
        writer << "# Generated deterministically by PayCompiler. Do not edit by hand."
        writer << "#"
        writer << "# Generated self-consistency regression: the service, fixtures, and"
        writer << "# assertions share one compilation context; this is not a provider oracle."
        writer << "# Independent provider certification: #{Conformance::VerificationStatus::INDEPENDENT_PROVIDER_CERTIFICATION}."
        writer << "#"
        writer << "# [TEST-DERIVED-001] Every example below is one node of the MIR control-flow"
        writer << "# graph printed in program.mir: a `switch` target, a `guard`, a money"
        writer << "# conversion, a `map_status` table entry or a `verify_signature` instruction."
        writer << "# The example set covers every lowered target and guard; unreachable"
        writer << "# combinations are asserted as failures. The comment above each example"
        writer << "# records the diagnostic code and the JSON Pointer the node was compiled from."
        writer << "require \"bigdecimal\""
        writer << "require \"json\""
        writer << "require \"openssl\"" if signature_header
        writer << ""
        writer << "require_relative \"conformance/platform_contract\""
        writer << "require_relative #{rb(service_require)}"
        writer << ""
      end

      def emit_support_constants
        if jws_rs256?
          writer << "#{constant('CALLBACK_SIGNING_KEY')} = OpenSSL::PKey::RSA.generate(2048)"
          writer << ""
        end
        writer << "#{constant('SPEC_ENV')} = {"
        spec_env.each do |name, value|
          rendered = if jws_rs256? && name == callback_public_key_env
                       "#{constant('CALLBACK_SIGNING_KEY')}.public_key.to_pem"
                     else
                       rb(value)
                     end
          writer << "  #{rb(name)} => #{rendered},"
        end
        writer << "}.freeze"
        writer << ""
        writer << "#{prefix}StubResponse = Struct.new(:code, :body)"
        writer << ""
        writer << "# Transport double. No webmock, no sockets: it answers with the status and"
        writer << "# body taken from the provider's own OpenAPI examples and records what the"
        writer << "# generated service put on the wire."
        writer << "class #{prefix}StubClient"
        writer << "  attr_reader :requests"
        writer << ""
        writer << "  def initialize(status: nil, body: {}, responses: nil)"
        writer << "    @status = status"
        writer << "    @body = body"
        writer << "    @responses = Array(responses).dup"
        writer << "    @requests = []"
        writer << "  end"
        writer << ""
        writer << "  def request(method, path, payload: nil, headers: {})"
        writer << "    @requests << { \"method\" => method.to_s, \"path\" => path.to_s, \"payload\" => payload, \"headers\" => headers }"
        writer << "    response = @responses.empty? ? { status: @status, body: @body } : @responses.shift"
        writer << "    status = response.fetch(:status) { response.fetch(\"status\") }"
        writer << "    body = response.key?(:body) ? response[:body] : response.fetch(\"body\", {})"
        writer << "    #{prefix}StubResponse.new(status.to_s, body.is_a?(String) ? body : JSON.generate(body))"
        writer << "  end"
        writer << "end"
        writer << ""
        writer << "# Read-only operation double: the platform contract may supply a richer one,"
        writer << "# the generated service only reads these fields."
        writer << "#{prefix}OperationDouble = Struct.new("
        writer << "  #{operation_attributes.keys.map { |key| ":#{key}" }.join(', ')},"
        writer << "  keyword_init: true"
        writer << ")"
        writer << ""
        writer << "#{constant('OPERATION')} = {"
        operation_attributes.each { |name, value| writer << "  #{name}: #{literal(value, 2)}," }
        writer << "}.freeze"
        writer << ""
      end

      def emit_environment_hook
        writer << "  around do |example|"
        writer << "    saved = #{constant('SPEC_ENV')}.keys.to_h { |name| [name, ENV[name]] }"
        writer << "    #{constant('SPEC_ENV')}.each { |name, value| ENV[name] = value }"
        writer << "    begin"
        writer << "      example.run"
        writer << "    ensure"
        writer << "      saved.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }"
        writer << "    end"
        writer << "  end"
        writer << ""
      end

      def emit_helpers
        emit_service_helper
        emit_result_helpers
        emit_callback_helper if context.callback?
      end

      def emit_service_helper
        writer << "  def stub_client(status: nil, body: {}, responses: nil)"
        writer << "    #{prefix}StubClient.new(status: status, body: body, responses: responses)"
        writer << "  end"
        writer << ""
        writer << "  def build_operation(**overrides)"
        writer << "    #{prefix}OperationDouble.new(**#{constant('OPERATION')}.merge(overrides))"
        writer << "  end"
        writer << ""
        writer << "  # The transport seam is the only thing replaced. Platform transitions are"
        writer << "  # recorded instead of executed so each switch target is observable."
        writer << "  def build_service(client = stub_client(status: 200), accept_signature: false)"
        writer << "    service = begin"
        writer << "      described_class.new"
        writer << "    rescue ArgumentError"
        writer << "      described_class.allocate"
        writer << "    end"
        writer << "    transitions = []"
        writer << "    callback_lock = Mutex.new"
        writer << "    callback_deliveries = {}"
        writer << "    callback_states = {}"
        writer << "    callback_platform_ids = {}"
        writer << "    service.define_singleton_method(:transitions) { transitions }"
        writer << "    service.define_singleton_method(:perform_request) do |method, path, payload: nil, headers: {}, auth_role: :create, media_type: nil|"
        writer << "      wire_headers = service.send(:auth_headers, auth_role).merge(headers)"
        writer << "      client.request(method, path, payload: payload, headers: wire_headers)"
        writer << "    end"
        writer << "    service.define_singleton_method(:approve_operation) do |provider_id|"
        writer << "      transitions << [:approve_operation, provider_id]"
        writer << "      Provider::Result.succeeded(status: \"approved\", provider_operation_id: provider_id)"
        writer << "    end"
        writer << "    service.define_singleton_method(:reject_operation) do |provider_id, reason = nil|"
        writer << "      transitions << [:reject_operation, provider_id, reason]"
        writer << "      Provider::Result.succeeded(status: \"rejected\", provider_operation_id: provider_id, reason: reason)"
        writer << "    end"
        if context.callback?
          writer << "    service.define_singleton_method(#{context.callback_transition_method.to_sym.inspect}) do |provider_operation_id:, platform_operation_id:, platform_status:, delivery_id:, reason: nil, provider_amount: nil, provider_currency: nil, callback_audit:|"
          writer << "      provider_id = provider_operation_id.to_s"
          writer << "      delivery = delivery_id.to_s"
          writer << "      callback_lock.synchronize do"
          writer << "        delivery_key = [provider_id, delivery]"
          writer << "        current = callback_states[provider_id]"
          writer << "        if callback_deliveries.key?(delivery_key)"
          writer << "          next Provider::Result.succeeded(status: current || platform_status, duplicate: true, provider_operation_id: provider_id)"
          writer << "        end"
          writer << "        platform_id = platform_operation_id.to_s"
          writer << "        known_platform_id = callback_platform_ids[provider_id]"
          writer << "        if !platform_id.empty? && known_platform_id && known_platform_id != platform_id"
          writer << "          next Provider::Result.failed(:unprocessable_entity, \"callback_platform_correlation_mismatch\")"
          writer << "        end"
          writer << "        callback_platform_ids[provider_id] ||= platform_id unless platform_id.empty?"
          writer << "        callback_deliveries[delivery_key] = true"
          writer << "        if %w[approved rejected].include?(current)"
          writer << "          next Provider::Result.succeeded(status: current, ignored: \"terminal\", provider_operation_id: provider_id)"
          writer << "        end"
          writer << "        callback_states[provider_id] = platform_status"
          writer << "        case platform_status"
          writer << "        when \"approved\" then service.send(:approve_operation, provider_id)"
          writer << "        when \"rejected\" then service.send(:reject_operation, provider_id, reason)"
          writer << "        else Provider::Result.succeeded(status: platform_status, provider_operation_id: provider_id)"
          writer << "        end"
          writer << "      end"
          writer << "    end"
        end
        writer << "    service.define_singleton_method(:valid_callback_signature?) { |_body, _signature| true } if accept_signature"
        writer << "    service"
        writer << "  end"
        writer << ""
      end

      def emit_result_helpers
        writer << "  # The target profile defines one Result ABI; the generated suite exercises"
        writer << "  # that exact contract instead of accepting alternate hash shapes."
        writer << "  def failed_result?(result)"
        writer << "    result.failed?"
        writer << "  end"
        writer << ""
        writer << "  def result_data(result)"
        writer << "    result.data"
        writer << "  end"
        writer << ""
        writer << "  def result_status(result)"
        writer << "    data = result_data(result)"
        writer << "    data.is_a?(Hash) ? (data[:status] || data[\"status\"]) : nil"
        writer << "  end"
        writer << ""
        writer << "  def result_amount(result)"
        writer << "    data = result_data(result)"
        writer << "    data.is_a?(Hash) ? (data[:amount] || data[\"amount\"]) : nil"
        writer << "  end"
        writer << ""
        writer << "  def expect_failure(result, message)"
        writer << "    expect(failed_result?(result)).to be(true)"
        writer << "    expect(failure_message(result)).to eq(message)"
        writer << "  end"
        writer << ""
        writer << "  def failure_message(result)"
        writer << "    result.message"
        writer << "  end"
        writer << ""
      end

      def emit_callback_helper
        writer << "  def callback_envelope(body, signature: :valid)"
        writer << "    raw_body = JSON.generate(body)"
        if signature_header
          writer << "    headers = case signature"
          writer << "              when :missing then {}"
          writer << "              when :invalid then { #{rb(signature_header)} => \"0\" * 64 }"
          if hmac_sha256?
            if context.signature_tolerance_seconds
              writer << "              else"
              writer << "                timestamp = Time.now.to_i.to_s"
              writer << "                digest = OpenSSL::HMAC.digest(\"SHA256\", ENV.fetch(#{rb(callback_secret_env)}), \"\#{timestamp}.\#{raw_body}\")"
              writer << "                { #{rb(signature_header)} => \"t=\#{timestamp},v1=\#{encode_callback_hmac(digest)}\" }"
            else
              writer << "              else"
              writer << "                digest = OpenSSL::HMAC.digest(\"SHA256\", ENV.fetch(#{rb(callback_secret_env)}), raw_body)"
              writer << "                { #{rb(signature_header)} => encode_callback_hmac(digest) }"
            end
          elsif jws_rs256?
            writer << "              else"
            writer << "                protected_segment = base64url(JSON.generate(\"alg\" => \"RS256\", \"kid\" => \"generated-spec\"))"
            writer << "                payload_segment = base64url(raw_body)"
            writer << "                signing_input = \"\#{protected_segment}.\#{payload_segment}\""
            writer << "                bytes = #{constant('CALLBACK_SIGNING_KEY')}.sign(OpenSSL::Digest.new(\"SHA256\"), signing_input)"
            writer << "                { #{rb(signature_header)} => \"\#{signing_input}.\#{base64url(bytes)}\" }"
          else
            writer << "              # #{signature_algorithm.inspect} is not an HMAC-SHA256 scheme, so no"
            writer << "              # correct signature can be produced by the generated verifier."
            writer << "              else { #{rb(signature_header)} => \"unverifiable-signature\" }"
          end
          writer << "              end"
        else
          writer << "    headers = {}"
        end
        writer << "    headers = headers.merge(callback_credentials)" if context.callback_inbound_auth.any?
        writer << "    { raw_body: raw_body, body: body, headers: headers }"
        writer << "  end"
        emit_callback_credentials
        if hmac_sha256?
          writer << ""
          writer << "  def encode_callback_hmac(digest)"
          writer << "    case described_class::CALLBACK_SIGNATURE_ENCODING"
          writer << "    when \"hex_upper\" then digest.unpack1(\"H*\").upcase"
          writer << "    when \"base64\" then [digest].pack(\"m0\")"
          writer << "    when \"base64url\" then base64url(digest)"
          writer << "    else digest.unpack1(\"H*\")"
          writer << "    end"
          writer << "  end"
        end
        if jws_rs256? || hmac_sha256?
          writer << ""
          writer << "  def base64url(value)"
          writer << "    [value.to_s].pack(\"m0\").tr(\"+/\", \"-_\").delete(\"=\")"
          writer << "  end"
        end
        writer << ""
      end

      # Every envelope carries the transport credentials the compiled handler
      # checks before it reads the body, so the signature examples still exercise
      # the branch they name instead of stopping one guard earlier.
      def emit_callback_credentials
        credentials = context.callback_inbound_auth
        return if credentials.empty?

        writer << ""
        writer << "  def callback_credentials"
        writer << "    {"
        credentials.each do |credential|
          environment = credential.fetch("env")
          value = case credential.fetch("scheme")
                  when "basic"
                    "\"Basic \#{[\"\#{ENV.fetch(#{rb(environment.fetch('username'))})}:\#{ENV.fetch(#{rb(environment.fetch('password'))})}\"].pack(\"m0\")}\""
                  when "bearer" then "\"Bearer \#{ENV.fetch(#{rb(environment.fetch('token'))})}\""
                  else "ENV.fetch(#{rb(environment.fetch('key'))})"
                  end
          writer << "      #{rb(credential.fetch('header'))} => #{value},"
        end
        writer << "    }"
        writer << "  end"
      end

      def emit_groups
        populated = GROUP_ORDER.filter_map do |group|
          members = examples.select { |example| example.group == group }
          [group, members] unless members.empty?
        end

        populated.each_with_index do |(group, members), group_index|
          writer << "" unless group_index.zero?
          writer << "  describe #{rb(group)} do"
          members.each_with_index do |example, index|
            writer << "" unless index.zero?
            example.origin.each { |line| writer << "    # #{line}" }
            writer << "    it #{rb(example.description)} do"
            example.body.each { |line| writer << (line.empty? ? "" : "      #{line}") }
            writer << "    end"
          end
          writer << "  end"
        end
      end

      # -------------------------------------------------------------- examples
    end
  end
end
