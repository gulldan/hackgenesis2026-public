# frozen_string_literal: true

require "minitest/autorun"
require "yaml"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "pay_compiler"

class TargetProfileTest < Minitest::Test
  PROFILE_PATH = File.expand_path("../profiles/space_payments.v1.yml", __dir__)

  def test_the_supported_provider_base_service_abi_loads
    profile = PayCompiler::Domain::TargetProfile.new(path: PROFILE_PATH, data: profile_data)

    assert_equal "Provider::BaseService", profile.contract.fetch("base_class")
    assert_equal PayCompiler::Domain::TargetProfile::SUPPORTED_PROCEDURES,
      profile.contract.fetch("procedures")
    assert_equal PayCompiler::Domain::TargetProfile::SUPPORTED_RESULT,
      profile.contract.fetch("result")
    assert_equal PayCompiler::Domain::TargetProfile::SUPPORTED_CALLBACK_GUARANTEES,
      profile.contract.fetch("callback_transition").fetch("guarantees")
    assert_equal "apply_provider_transition", profile.contract.fetch("callback_transition").fetch("method")
  end

  def test_an_unsupported_base_class_is_rejected_before_lowering
    data = profile_data
    data.fetch("contract")["base_class"] = "Acme::PaymentAdapter"

    error = assert_raises(PayCompiler::Domain::TargetProfile::Error) do
      PayCompiler::Domain::TargetProfile.new(path: PROFILE_PATH, data: data)
    end

    assert_includes error.message, "contract.base_class"
  end

  def test_procedure_names_and_signatures_must_exactly_match_the_supported_abi
    mutations = [
      ->(procedures) { procedures.delete("fetch_status") },
      ->(procedures) { procedures["cancel"] = ["operation"] },
      ->(procedures) { procedures["create_request"] = ["operation"] },
      ->(procedures) { procedures["process_callback"] = ["payload", "headers"] }
    ]

    mutations.each do |mutate|
      data = profile_data
      mutate.call(data.fetch("contract").fetch("procedures"))

      error = assert_raises(PayCompiler::Domain::TargetProfile::Error) do
        PayCompiler::Domain::TargetProfile.new(path: PROFILE_PATH, data: data)
      end
      assert_includes error.message, "contract.procedures"
    end
  end

  def test_result_helpers_and_predicate_must_exactly_match_the_supported_abi
    mutations = [
      ->(result) { result.delete("failure_predicate") },
      ->(result) { result["success"] = [] },
      ->(result) { result["failure"] = %w[status message] },
      ->(result) { result["failure_predicate"] = "ok?" }
    ]

    mutations.each do |mutate|
      data = profile_data
      mutate.call(data.fetch("contract").fetch("result"))

      error = assert_raises(PayCompiler::Domain::TargetProfile::Error) do
        PayCompiler::Domain::TargetProfile.new(path: PROFILE_PATH, data: data)
      end
      assert_includes error.message, "contract.result"
    end
  end

  # The hook name is a platform fact the profile owns, so renaming it is
  # allowed and must reach the generated service and the conformance harness.
  # The guarantees are the ABI and stay pinned.
  def test_the_profile_owns_the_transition_hook_name
    data = profile_data
    data.fetch("contract").fetch("callback_transition")["method"] = "transition_payment"
    profile = PayCompiler::Domain::TargetProfile.new(path: PROFILE_PATH, data: data)

    assert_equal "transition_payment", profile.contract.fetch("callback_transition").fetch("method")
  end

  # The platform's own status helpers are what the generated service calls
  # when no atomic hook is defined; the profile names them.
  def test_the_profile_names_the_platform_status_helpers
    profile = PayCompiler::Domain::TargetProfile.new(path: PROFILE_PATH, data: profile_data)

    assert_equal(
      { "approve" => "approve_operation", "reject" => "reject_operation" },
      profile.contract.fetch("callback_transition").fetch("helpers")
    )
  end

  def test_callback_transition_must_exactly_match_the_supported_abi
    mutations = [
      ->(transition) { transition["method"] = "not a method name" },
      ->(transition) { transition.delete("method") },
      ->(transition) { transition["guarantees"].delete("terminal_state_latch") },
      ->(transition) { transition["guarantees"] << "best_effort" },
      ->(transition) { transition["helpers"] = { "approve" => "not a method" } },
      ->(transition) { transition["helpers"] = { "approve" => "settle_operation" } }
    ]

    mutations.each do |mutate|
      data = profile_data
      mutate.call(data.fetch("contract").fetch("callback_transition"))

      error = assert_raises(PayCompiler::Domain::TargetProfile::Error) do
        PayCompiler::Domain::TargetProfile.new(path: PROFILE_PATH, data: data)
      end
      assert_includes error.message, "contract.callback_transition"
    end
  end

  private

  def profile_data
    YAML.safe_load(
      File.binread(PROFILE_PATH),
      permitted_classes: [],
      permitted_symbols: [],
      aliases: false
    )
  end
end
