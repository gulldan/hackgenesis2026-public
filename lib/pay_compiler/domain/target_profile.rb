# frozen_string_literal: true

require "digest"
require "yaml"
require_relative "immutable"

module PayCompiler
  module Domain
    class TargetProfile
      class Error < ArgumentError; end

      SUPPORTED_BASE_CLASS = "Provider::BaseService"
      SUPPORTED_PROCEDURES = {
        "check_conditions" => %w[operation request_method].freeze,
        "create_request" => %w[operation request_method].freeze,
        "process_callback" => %w[payload].freeze,
        "fetch_status" => %w[operation].freeze
      }.freeze
      SUPPORTED_RESULT = {
        "success" => %w[payload].freeze,
        "failure" => %w[status message details].freeze,
        "failure_predicate" => "failed?",
        "provider_operation_key" => %w[result id].freeze
      }.freeze
      # The guarantees are the ABI: one atomic transaction, deduplicated by
      # delivery, latched once terminal. The *name* of the hook is not - it is
      # whatever the platform calls the seam onto its own approve/reject
      # helpers, so the profile is the only place it is written and the
      # constant below is the fallback for a compilation with no profile at all.
      DEFAULT_CALLBACK_TRANSITION_METHOD = "apply_provider_transition"
      # The platform's own status helpers, the canonical way a final status is
      # applied when the platform defines no atomic hook.
      DEFAULT_CALLBACK_HELPERS = { "approve" => "approve_operation", "reject" => "reject_operation" }.freeze
      CALLBACK_TRANSITION_METHOD = /\A[a-z_]\w*[!?]?\z/
      SUPPORTED_CALLBACK_GUARANTEES = %w[atomic deduplicate_delivery terminal_state_latch].freeze

      attr_reader :name, :version, :contract, :operation, :callback_envelope, :statuses, :path, :source_digest

      class << self
        def load(path)
          content = File.binread(path)
          data = YAML.safe_load(content, permitted_classes: [], permitted_symbols: [], aliases: false)
          new(path: path, data: data, source_digest: Digest::SHA256.hexdigest(content))
        rescue Psych::Exception => error
          raise Error, "invalid target profile #{path}: #{error.message}"
        end
      end

      def initialize(path:, data:, source_digest: nil)
        raise Error, "target profile must be an object" unless data.is_a?(Hash)
        raise Error, "target profile version is required" unless data["version"]

        contract = data["contract"] || {}
        validate_contract!(contract)

        @path = File.expand_path(path)
        @name = data.fetch("profile").to_s.freeze
        @version = data.fetch("version").to_s.freeze
        @contract = Immutable.deep_freeze(contract)
        @operation = Immutable.deep_freeze(data["operation"] || {})
        @callback_envelope = Immutable.deep_freeze(data["callback_envelope"] || {})
        @statuses = Immutable.deep_freeze(data["statuses"] || {})
        @source_digest = source_digest&.to_s&.freeze
        freeze
      end

      def id
        "#{name}@#{version}"
      end

      private

      def validate_contract!(contract)
        raise Error, "target profile contract must be an object" unless contract.is_a?(Hash)
        unless contract["base_class"] == SUPPORTED_BASE_CLASS
          raise Error, "target profile contract.base_class must be #{SUPPORTED_BASE_CLASS.inspect}"
        end

        procedures = contract["procedures"]
        unless procedures == SUPPORTED_PROCEDURES
          raise Error,
            "target profile contract.procedures must exactly match the supported Provider::BaseService ABI"
        end

        unless contract["result"] == SUPPORTED_RESULT
          raise Error,
            "target profile contract.result must exactly match the supported Provider::BaseService Result ABI"
        end

        transition = contract["callback_transition"]
        valid = transition.is_a?(Hash) && (transition.keys.sort - ["helpers"]) == %w[guarantees method] &&
          transition["method"].is_a?(String) && transition["method"].match?(CALLBACK_TRANSITION_METHOD) &&
          transition["guarantees"] == SUPPORTED_CALLBACK_GUARANTEES &&
          valid_helpers?(transition["helpers"])
        return if valid

        raise Error,
          "target profile contract.callback_transition must name one Ruby method and declare exactly " \
          "the supported Provider::BaseService guarantees"
      end

      def valid_helpers?(helpers)
        return true if helpers.nil?

        helpers.is_a?(Hash) && helpers.keys.sort == DEFAULT_CALLBACK_HELPERS.keys.sort &&
          helpers.values.all? { |name| name.is_a?(String) && name.match?(CALLBACK_TRANSITION_METHOD) }
      end
    end
  end
end
