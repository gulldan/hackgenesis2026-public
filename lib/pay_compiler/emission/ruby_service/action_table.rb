# frozen_string_literal: true

require_relative "../support"

module PayCompiler
  module Emission
    module RubyService
      # The table that gives `request_method` a meaning.
      #
      # `request_method` is not an HTTP verb: it names the logical action the
      # platform wants performed - create the operation, cancel it, ask the
      # provider what happened to it, or create it over one specific payment
      # method the gateway offers. The table is built from the roles the
      # classifier assigned and from the payment-method vocabulary the request
      # schema declares, so an integration dispatches on data rather than on a
      # ladder of provider-specific conditionals, and an action the
      # specification never described is refused by name instead of silently
      # falling through to "create".
      class ActionTable
        # What the generated procedure does with the selected action. A status
        # operation may still need a body when the provider puts its operation
        # identifier in JSON instead of in the path.
        CREATE = "create"
        CANCEL = "cancel"
        STATUS = "status"

        # The only synonym the compiler accepts without evidence, because the
        # platform contract itself names both: a status request is a check.
        SYNONYMS = { "check" => STATUS }.freeze

        # Preconditions in the order `check_conditions` applies them. Each name
        # is a compiled step, not a free-form string: an unknown name is a
        # compiler defect and the generated service says so.
        CREATE_PRECONDITIONS = %w[
          amount currency money_encoding minimum_amount maximum_amount amount_multiple external_id
        ].freeze
        ADDRESSED_PRECONDITIONS = %w[provider_operation_id].freeze

        PROVIDER_ID_PARAMETER = /\A(?:[a-z0-9]+(?:_[a-z0-9]+)*_)?id\z/i

        def initialize(context)
          @context = context
        end

        # Logical action name => compiled provider operation, sorted so the
        # emitted constant is byte-identical across runs.
        def actions
          @actions ||= build_actions.sort.to_h.freeze
        end

        # Alias => canonical action name. Provider operation ids are accepted so
        # a caller that already knows the endpoint does not have to learn the
        # compiler's role vocabulary.
        def aliases
          @aliases ||= begin
            entries = SYNONYMS.select { |_alias_name, target| actions.key?(target) }.to_h
            actions.each_value do |action|
              id = action["operation_id"].to_s
              next if id.empty? || actions.key?(id) || entries.key?(id)
              next unless action["payment_method"].nil?

              entries[id] = action["name"]
            end
            # The platform's own gateway method names, from the target profile.
            context.payment_method_aliases.each do |alias_name, target|
              entries[alias_name] = target if actions.key?(target) && !actions.key?(alias_name) && !entries.key?(alias_name)
            end
            entries.sort.to_h.freeze
          end
        end

        def default_action
          CREATE
        end

        # Every precondition any compiled action asks for, so the generated
        # service carries exactly the checks it can be asked to run.
        def preconditions
          actions.values.flat_map { |action| action["preconditions"] }.uniq.sort.freeze
        end

        def payment_methods
          actions.values.filter_map { |action| action["payment_method"] }.uniq.sort.freeze
        end

        # Rules the operator confirmed or the compiler assumed on the
        # `required_if` axis, reduced to what the generated service enforces.
        def conditional_requirements
          @conditional_requirements ||= raw_conditional_requirements.filter_map do |requirement|
            rule = Support.read(requirement, :rule, default: "unresolved").to_s
            path = Support.read(requirement, :path, default: nil)
            next nil unless %w[documented always].include?(rule)
            next nil if path.nil?

            {
              "path" => path.to_s.freeze,
              "tag" => Support.read(requirement, :tag).to_s.freeze,
              "field" => Support.read(requirement, :field).to_s.freeze,
              "variants" => Array(Support.read(requirement, :variants, default: [])).map { |value| value.to_s.freeze }.freeze,
              "rule" => rule.freeze,
              "subject" => Support.read(requirement, :subject).to_s.freeze,
              "decision" => Support.read(requirement, :decision, default: "assumed").to_s.freeze
            }.freeze
          end.sort_by { |requirement| [requirement["path"], requirement["field"]] }.freeze
        end

        # Every reconstructed rule, enforced or not, for the integration guide.
        def raw_conditional_requirements
          @raw_conditional_requirements ||= begin
            resolution = Support.read(context.metadata, :decision_resolution, default: {}) || {}
            Array(Support.read(resolution, :conditional_requirements, default: [])).freeze
          end
        end

        # Best-effort values the compiler took on its own, as the integration
        # guide reports them.
        def assumptions
          @assumptions ||= begin
            resolution = Support.read(context.metadata, :decision_resolution, default: {}) || {}
            Array(Support.read(resolution, :assumptions, default: [])).freeze
          end
        end

        private

        attr_reader :context

        def build_actions
          entries = {}
          entries[CREATE] = create_action(CREATE, payment_method: nil)
          cancel = context.operation_for(:cancel)
          entries[CANCEL] = addressed_action(CANCEL, cancel, CANCEL) if cancel
          status = context.status_operation
          entries[STATUS] = addressed_action(STATUS, status, STATUS) if status
          payment_method_actions(entries)
          entries
        end

        # A gateway that offers more than one payment method makes the method a
        # logical action of its own: the platform asks for a payout over one of
        # them, and the compiled preconditions differ between them. A single
        # declared method is not an action - there is nothing to choose.
        def payment_method_actions(entries)
          return unless context.create_operation
          return unless context.recipient_types.length > 1

          context.recipient_types.each do |method|
            name = method.to_s
            next if name.empty? || entries.key?(name)

            entries[name] = create_action(name, payment_method: name)
          end
        end

        def create_action(name, payment_method:)
          operation = context.create_operation
          preconditions = CREATE_PRECONDITIONS.dup
          preconditions.delete("maximum_amount") unless context.maximum_amount
          preconditions.delete("amount_multiple") unless context.amount_multiple_of
          preconditions << "payment_method" if payment_method
          preconditions << "recipient_phone" if context.phone_pattern
          preconditions << "conditional_requirements" unless conditional_requirements.empty?

          {
            "name" => name.freeze,
            "kind" => CREATE,
            "role" => "create",
            "operation_id" => operation&.id&.freeze,
            "http_method" => operation&.method&.freeze,
            "path" => operation&.path&.freeze,
            "path_bindings" => context.path_bindings_for(:create),
            "auth_role" => auth_role_for(operation).freeze,
            "payment_method" => payment_method&.freeze,
            "body" => true,
            "media_type" => operation&.request_media_type&.freeze,
            "preconditions" => preconditions.freeze,
            "purpose" => payment_method ? "Create an operation over #{payment_method}" : "Create an operation"
          }.freeze
        end

        def addressed_action(name, operation, kind)
          {
            "name" => name.freeze,
            "kind" => kind,
            "role" => operation.role.to_s.freeze,
            "operation_id" => operation.id.freeze,
            "http_method" => operation.method.freeze,
            "path" => operation.path.freeze,
            "path_bindings" => path_bindings_for(operation),
            "auth_role" => auth_role_for(operation).freeze,
            "payment_method" => nil,
            "body" => kind == STATUS && !context.status_request_fields.empty?,
            "media_type" => operation.request_media_type.freeze,
            "preconditions" => ADDRESSED_PRECONDITIONS,
            "purpose" => kind == CANCEL ? "Cancel an operation" : "Fetch operation status",
            "success_codes" => context.success_codes(operation).freeze,
            # The compiled response table for an operation the MIR does not
            # lower. Reading it from the operation's own declared responses
            # keeps a cancel from inheriting the status endpoint's table.
            "response_actions" => context.response_actions(operation),
            "status_path" => context.response_status_path(operation)&.freeze,
            "status_default" => context.response_status_path(operation) ? nil : "in_progress",
            "provider_id_path" => context.response_provider_id_path(operation)&.freeze,
            "provider_id_type" => context.response_provider_id_type(operation)&.freeze,
            "platform_id_path" => context.response_platform_id_path(operation)&.freeze,
            "platform_id_type" => context.response_platform_id_type(operation)&.freeze,
            "amount_path" => context.response_amount_path(operation)&.freeze,
            "currency_path" => context.response_currency_path(operation)&.freeze,
            "require_platform_id" => context.response_platform_id_required?(operation),
            "require_amount" => context.response_amount_required?(operation),
            "require_currency" => context.response_currency_required?(operation)
          }.freeze
        end

        # A cancellation and a status poll both address an operation the
        # provider already issued an id for, so a path parameter that names an
        # identifier is bound to the recorded provider id rather than to a
        # platform field that does not exist.
        def path_bindings_for(operation)
          status_bindings = begin
            context.status_operation ? context.path_bindings_for(:status) : {}
          rescue InvalidCompilation
            {}
          end
          names = operation.path.to_s.scan(/\{([^}]+)\}/).flatten.uniq
          names.to_h do |name|
            binding = status_bindings[name]
            binding ||= name.match?(PROVIDER_ID_PARAMETER) ? "%provider_id" : "operation.#{name}"
            [name.freeze, binding.freeze]
          end.freeze
        end

        # Actions the specification never gave their own security requirement
        # reuse the one compiled for the operation that issues the money, which
        # is what a provider that documents a single credential expects.
        def auth_role_for(operation)
          return "create" if operation.nil?

          id = operation.id.to_s
          return id if context.operation_auth_plans.key?(id)
          role = operation.role.to_s
          return role if context.operation_auth_roles.key?(role)
          return "create" if Array(operation.auth).empty? && context.operation_auth_roles.key?("create")
          return "status" if context.operation_auth_roles.key?("status")

          "create"
        end
      end
    end
  end
end
