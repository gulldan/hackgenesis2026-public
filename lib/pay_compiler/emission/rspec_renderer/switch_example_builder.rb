# frozen_string_literal: true

module PayCompiler
  module Emission
    class RSpecSwitchExampleBuilder
      Example = RSpecRenderer::Example
      CHECK_CONDITIONS = RSpecRenderer::CHECK_CONDITIONS
      CREATE_REQUEST = RSpecRenderer::CREATE_REQUEST
      FETCH_STATUS = RSpecRenderer::FETCH_STATUS
      NON_FINAL_STATUS = RSpecRenderer::NON_FINAL_STATUS

      def initialize(context, fixtures:, origins:, literals:)
        @context = context
        @fixtures = fixtures
        @origins = origins
        @literals = literals
      end

      def guard_examples
        return [] unless context.create_operation

        [amount_guard, external_id_guard, phone_guard, currency_guard].compact
      end

      def amount_guard
        minimum = context.minimum_amount
        return nil unless minimum

        below = (BigDecimal(minimum) - BigDecimal("0.01")).to_s("F")
        Example.new(
          group: CHECK_CONDITIONS,
          description: "rejects an amount below the compiled minimum of #{BigDecimal(minimum).to_s('F')}",
          origin: origin_lines("check_conditions", "guard predicate=%amount_ok failure=\"amount_too_low\"", *money_origin),
          body: [
            "service = build_service",
            "",
            "expect(failed_result?(service.check_conditions(build_operation, \"create\"))).to be(false)",
            "expect(failed_result?(service.check_conditions(build_operation(amount: BigDecimal(#{rb(below)})), \"create\"))).to be(true)"
          ],
          fact: { kind: :guard, failure: "amount_too_low", overrides: { amount: BigDecimal(below) } }
        )
      rescue ArgumentError
        nil
      end

      def external_id_guard
        maximum = integer_or_nil(context.external_id_max_length)
        description = "rejects a missing or non-scalar external id"
        description = "#{description}, or one longer than the compiled maximum of #{maximum}" if maximum
        body = [
          "service = build_service",
          "",
          "expect(failed_result?(service.check_conditions(build_operation(id: nil), \"create\"))).to be(true)",
          "expect(failed_result?(service.check_conditions(build_operation(id: \"\"), \"create\"))).to be(true)",
          "expect(failed_result?(service.check_conditions(build_operation(id: {}), \"create\"))).to be(true)"
        ]
        if maximum
          body << "expect(failed_result?(service.check_conditions(build_operation(id: \"x\" * #{maximum + 1}), \"create\"))).to be(true)"
        end

        Example.new(
          group: CHECK_CONDITIONS,
          description: description,
          origin: origin_lines(
            "check_conditions", "guard failure=\"external_id_invalid\"",
            "SPEC-CONSTRAINT-001", request_property_pointer(%w[external_id])
          ),
          body: body,
          fact: { kind: :guard, failure: "external_id_invalid", overrides: { id: nil } }
        )
      end

      def phone_guard
        pattern = context.phone_pattern
        return nil unless pattern

        broken = broken_phone_requisite
        return nil if broken.nil?

        Example.new(
          group: CHECK_CONDITIONS,
          description: "rejects a recipient phone that violates #{pattern}",
          origin: origin_lines(
            "check_conditions", "guard failure=\"recipient_phone_invalid\"",
            "SPEC-CONSTRAINT-001", request_property_pointer(%w[recipient phone])
          ),
          body: [
            "service = build_service",
            "requisite = #{literal(broken, 6)}",
            "",
            "expect(failed_result?(service.check_conditions(build_operation(payout_requisite: requisite), \"create\"))).to be(true)"
          ],
          fact: { kind: :guard, failure: "recipient_phone_invalid", overrides: { payout_requisite: broken } }
        )
      end

      def currency_guard
        allowed = context.currencies
        return nil if allowed.empty?

        rejected = %w[XTS ZZZ XXX].find { |code| !allowed.include?(code) }
        return nil unless rejected

        Example.new(
          group: CHECK_CONDITIONS,
          description: "rejects a currency outside the compiled set #{allowed.join(', ')}",
          origin: origin_lines(
            "check_conditions", "guard failure=\"currency_not_supported\"",
            "SPEC-CONSTRAINT-001", request_property_pointer(%w[currency])
          ),
          body: [
            "service = build_service",
            "",
            "expect(failed_result?(service.check_conditions(build_operation(currency: #{rb(rejected)}), \"create\"))).to be(true)"
          ],
          fact: { kind: :guard, failure: "currency_not_supported", overrides: { currency: rejected } }
        )
      end

      # --- create_request / fetch_status switch targets ----------------------

      def create_examples
        operation = context.create_operation
        return [unsupported_example(CREATE_REQUEST, "create_request", "create_not_supported")] unless operation
        return follow_up_response_switch_examples(operation) unless context.follow_up_steps.empty?

        response_switch_examples(operation, CREATE_REQUEST, "create_request")
      end

      def follow_up_response_switch_examples(create_operation)
        final_step = context.follow_up_steps.last
        final_operation = context.operations.find { |operation| operation.id == final_step.fetch("operation_id") }
        branches(final_operation).map do |branch|
          responses = follow_up_response_sequence(create_operation, branch)
          response_switch_example(
            final_operation, CREATE_REQUEST, "create_request", branch,
            responses: responses, request_operation: create_operation
          )
        end
      end

      def fetch_examples
        operation = context.status_operation
        return [unsupported_example(FETCH_STATUS, "fetch_status", "status_not_supported")] unless operation

        response_switch_examples(operation, FETCH_STATUS, "fetch_status")
      end

      def response_switch_examples(operation, group, procedure)
        branches(operation).map { |branch| response_switch_example(operation, group, procedure, branch) }
      end

      # One example per `switch %response.status` target, the trailing `_ ->
      # unknown` default included.
      def response_switch_example(operation, group, procedure, branch, responses: nil, request_operation: operation)
        status = branch.fetch(:status)
        target = branch.fetch(:target)
        code = branch.fetch(:code)
        body = branch.fetch(:body)
        call = procedure == "create_request" ? "create_request(build_operation, \"create\")" : "fetch_status(build_operation)"

        client = if responses
                   "client = stub_client(responses: #{literal(responses, 6)})"
                 else
                   "client = stub_client(status: #{code}, body: #{literal(body, 6)})"
                 end
        lines = [
          client,
          "",
          "result = build_service(client).#{call}",
          ""
        ]
        if branch.fetch(:failure)
          lines << "expect_failure(result, #{rb("provider.#{branch.fetch(:error)}")})"
        else
          lines << "expect(failed_result?(result)).to be(false)"
          lines << "expect(result_status(result)).to eq(#{rb(branch.fetch(:platform_status))})"
          lines << "expect(result_amount(result)).to eq(#{rb(branch[:amount])})" if branch[:amount]
        end
        lines.concat(request_assertions(request_operation, procedure, responses: responses)) unless branch.fetch(:failure) && responses.nil?

        Example.new(
          group: group,
          description: switch_description(branch, procedure),
          origin: origin_lines(
            procedure, "switch %response.status [#{status} -> #{target}]",
            *response_origin(operation, status)
          ),
          body: lines,
          fact: branch.merge(kind: :switch, procedure: procedure, responses: responses)
        )
      end

      def switch_description(branch, procedure)
        status = branch.fetch(:status)
        subject = status == "_" ? "an undeclared HTTP #{branch.fetch(:code)} response" : "HTTP #{status}"
        if branch.fetch(:failure)
          "fails #{procedure} with the compiled error #{branch.fetch(:error).inspect} on #{subject}"
        else
          "returns platform status #{branch.fetch(:platform_status).inspect} on #{subject}"
        end
      end

      def request_assertions(operation, procedure, responses: nil)
        request_count = responses ? context.follow_up_steps.length + 1 : 1
        lines = ["expect(client.requests.length).to eq(#{request_count})"]
        lines << "expect(client.requests.first[\"method\"]).to eq(#{rb(operation.method)})"
        if procedure == "create_request"
          lines << "expect(client.requests.first[\"path\"]).to eq(#{rb(operation.path)})"
          if context.idempotency_header
            lines << "expect(client.requests.first[\"headers\"]).to include(#{context.idempotency_header.inspect})"
          end
          lines << "expect(client.requests.first[\"payload\"]).to eq(#{literal(expected_request_payload, 6)})"
        else
          lines << "expect(client.requests.first[\"path\"]).to eq(#{rb(interpolated_status_path)})"
          lines << "expect(client.requests.first[\"payload\"]).to be_nil"
        end
        credentials = context.auth_credentials_for(operation.id)
        credentials.filter_map { |credential| credential["header"] }.each do |header|
          lines << "expect(client.requests.first[\"headers\"]).to include(#{rb(header)})"
        end
        if credentials.any? { |credential| credential["cookie"] }
          lines << 'expect(client.requests.first["headers"]).to include("Cookie")'
        end
        lines.concat(follow_up_request_assertions(responses)) if responses
        lines
      end

      def follow_up_request_assertions(responses)
        bodies = { "%response" => responses.first.fetch(:body) }
        context.follow_up_steps.each_with_index.flat_map do |step, index|
          request = "client.requests[#{index + 1}]"
          operation = context.operations.find { |candidate| candidate.id == step.fetch("operation_id") }
          lines = [
            "expect(#{request}[\"method\"]).to eq(#{rb(step.fetch("method"))})",
            "expect(#{request}[\"path\"]).to eq(#{rb(interpolate_follow_up_path(step, bodies))})",
            "expect(#{request}[\"payload\"]).to be_nil"
          ]
          context.auth_credentials_for(operation.id).filter_map { |credential| credential["header"] }.each do |header|
            lines << "expect(#{request}[\"headers\"]).to include(#{rb(header)})"
          end
          if step["idempotency_header"]
            lines << "expect(#{request}[\"headers\"]).to include(#{rb(step.fetch("idempotency_header"))})"
          end
          bodies[step.fetch("response")] = responses.fetch(index + 1).fetch(:body)
          lines
        end
      end

      # Enumerates the terminator targets exactly the way the lowerer builds
      # them: one per declared response plus the `_` default.
      def branches(operation)
        declared = context.response_pairs(operation).sort_by { |status, _| [Support.numeric_status(status) || 9999, status.to_s] }
        codes = declared.filter_map { |status, _| Support.numeric_status(status) }
        successes = context.success_codes(operation)

        rows = declared.map do |status, response|
          code = Support.numeric_status(status) || undeclared_status(codes)
          example = response_example(response)
          branch_row(operation, status.to_s, code, example, successes.include?(code))
        end
        rows << branch_row(operation, "_", undeclared_status(codes), {}, false)
        rows
      end

      def branch_row(operation, status, code, example, success)
        target = context.response_actions(operation)[status] || (status == "_" ? "unknown" : "success")
        body = example.is_a?(Hash) ? example : {}
        status_path = context.response_status_path(operation)
        provider_status = read_path(body, status_path)
        platform_status = if status_path.to_s.empty?
                            context.response_status_default(operation)
                          else
                            context.status_map[provider_status.to_s]
                          end

        # A success code whose example carries no mapped status still exercises
        # the branch, so the example gets one - but only when the compiler found
        # a status field at all. Without a path the emitted extractor can never
        # resolve a status, and the branch really does end in unknown_status.
        if success && platform_status.nil? && !status_path.to_s.empty? && preferred_provider_status
          provider_status = preferred_provider_status
          body = write_path(body, status_path, provider_status)
          platform_status = context.status_map[provider_status.to_s]
        end
        body = consistent_success_response(body, operation) if success
        failure = !success || platform_status.nil?

        {
          status: status,
          code: code,
          target: target,
          body: body,
          failure: failure,
          error: failure ? failure_error(body, code, success, operation: operation) : nil,
          provider_status: provider_status,
          platform_status: platform_status,
          amount: success && !failure ? decoded_amount(body, context.response_amount_path(operation)) : nil
        }
      end

      # An accepted money-moving request is ambiguous when its response cannot
      # be interpreted: treating it like an ordinary bad gateway can invite a
      # duplicate retry. Read-only status responses remain ordinary provider
      # response failures.
      def failure_error(body, code, success, operation: nil)
        if success
          if %w[create follow_up].include?(operation&.role.to_s) &&
             context.response_retry_policy(operation) == "never"
            return "unknown_outcome"
          end
          return "response_invalid"
        end
        if (500..599).cover?(code) && %w[create follow_up].include?(operation&.role) &&
           context.response_retry_policy(operation) == "never"
          return "unknown_outcome"
        end

        context.response_actions(operation)[code.to_s] || map_error(code, extract_provider_error(body))
      end

      def follow_up_response_sequence(create_operation, final_branch)
        responses = [successful_response_fixture(create_operation, platform_status: NON_FINAL_STATUS)]
        response_indexes = { "%response" => 0 }

        context.follow_up_steps.each_with_index do |step, index|
          step.fetch("path_bindings").each_value do |binding|
            response_index = response_indexes.fetch(binding.fetch("response"))
            source = responses.fetch(response_index)
            next unless read_path(source.fetch(:body), binding.fetch("path")).nil?

            responses[response_index] = source.merge(
              body: write_path(source.fetch(:body), binding.fetch("path"), operation_attributes.fetch(:provider_operation_id))
            )
          end

          operation = context.operations.find { |candidate| candidate.id == step.fetch("operation_id") }
          response = if index == context.follow_up_steps.length - 1
                       { status: final_branch.fetch(:code), body: final_branch.fetch(:body) }
                     else
                       successful_response_fixture(operation)
                     end
          responses << response
          response_indexes[step.fetch("response")] = responses.length - 1
        end

        responses
      end

      def successful_response_fixture(operation, platform_status: nil)
        branch = branches(operation).find { |candidate| !candidate.fetch(:failure) }
        raise InvalidCompilation, "#{operation.id} has no successful response fixture" unless branch

        body = branch.fetch(:body)
        provider_status = provider_status_for(platform_status) if platform_status
        body = write_path(body, context.response_status_path(operation), provider_status) if provider_status
        provider_id_path = context.response_provider_id_path(operation)
        if provider_id_path && read_path(body, provider_id_path).nil?
          body = write_path(body, provider_id_path, operation_attributes.fetch(:provider_operation_id))
        end
        { status: branch.fetch(:code), body: body }
      end

      def interpolate_follow_up_path(step, response_bodies)
        bindings = step.fetch("path_bindings").to_h do |name, binding|
          body = response_bodies.fetch(binding.fetch("response"))
          [name, read_path(body, binding.fetch("path"))]
        end
        step.fetch("path").gsub(/\{([^}]+)\}/) do
          URI.encode_www_form_component(bindings.fetch(Regexp.last_match(1)).to_s).gsub("+", "%20")
        end
      end

      def unsupported_example(group, procedure, failure)
        Example.new(
          group: group,
          description: "reports #{procedure} as not implemented because the specification declares no such operation",
          origin: [
            "MIR #{procedure}: unsupported / return value: unsupported",
            "at #/paths - no operation matched this role"
          ],
          body: [
            "result = build_service.#{procedure == 'process_callback' ? 'process_callback({})' : "#{procedure}(build_operation)"}",
            "",
            "expect_failure(result, #{rb("provider.#{failure}")})"
          ],
          fact: { kind: :unsupported, procedure: procedure, failure: "provider.#{failure}" }
        )
      end

      # --- process_callback switch targets -----------------------------------

      private

      attr_reader :context, :fixtures, :origins, :literals

      def rb(value)
        literals.rb(value)
      end

      def literal(value, indent = 0)
        literals.literal(value, indent)
      end

      def origin_lines(*arguments)
        origins.origin_lines(*arguments)
      end

      def money_origin
        origins.money_origin
      end

      def request_property_pointer(segments)
        origins.request_property_pointer(segments)
      end

      def response_origin(operation, status)
        origins.response_origin(operation, status)
      end

      def operation_attributes
        fixtures.operation_attributes
      end

      def expected_request_payload
        fixtures.expected_request_payload
      end

      def integer_or_nil(value)
        fixtures.integer_or_nil(value)
      end

      def broken_phone_requisite
        fixtures.broken_phone_requisite
      end

      def interpolated_status_path
        fixtures.interpolated_status_path
      end

      def undeclared_status(codes)
        fixtures.undeclared_status(codes)
      end

      def response_example(response)
        fixtures.response_example(response)
      end

      def read_path(object, path)
        fixtures.read_path(object, path)
      end

      def write_path(object, path, value)
        fixtures.write_path(object, path, value)
      end

      def preferred_provider_status
        fixtures.preferred_provider_status
      end

      def provider_status_for(platform)
        fixtures.provider_status_for(platform)
      end

      def consistent_success_response(body, operation)
        fixtures.consistent_success_response(body, operation)
      end

      def decoded_amount(body, path)
        fixtures.decoded_amount(body, path)
      end

      def extract_provider_error(body)
        fixtures.extract_provider_error(body)
      end

      def map_error(status, code)
        fixtures.map_error(status, code)
      end
    end
  end
end
