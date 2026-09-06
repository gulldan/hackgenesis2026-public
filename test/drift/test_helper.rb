# frozen_string_literal: true

require "minitest/autorun"

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "pay_compiler"
require "pay_compiler/drift/comparator"
require "pay_compiler/drift/report_renderer"
require_relative "../support/target_profile_fixture"

# Drift compares two compiled models, so the fixtures are real compilations of
# the bundled specifications.
module DriftFixtures
  ROOT = File.expand_path("../..", __dir__)
  SPECS = {
    "novapay" => "docs/provider_api.yaml",
    "novapay_v11" => "docs/specs/novapay.v1.1.yaml",
    "fintrail" => "docs/specs/fintrail.yaml",
    "steppepay" => "docs/specs/steppepay.yaml",
    "cascade" => "docs/specs/cascade.yaml"
  }.freeze
  PROFILE_CURRENCIES = {
    "novapay" => "RUB", "novapay_v11" => "RUB", "fintrail" => "EUR",
    "steppepay" => "KZT", "cascade" => "USD"
  }.freeze

  module_function

  def profile
    @profile ||= PayCompiler::Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
  end

  def compilation(key, provider_name: nil)
    @compilations ||= {}
    @compilations[key] ||= begin
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: File.join(ROOT, SPECS.fetch(key)),
        provider_name: provider_name || key.sub(/_v\d+\z/, ""),
        profile: TargetProfileFixture.for_currency(PROFILE_CURRENCIES.fetch(key))
      )
      raise "could not compile #{key}: #{result.diagnostics.join("\n")}" if result.compilation.nil?

      result.compilation
    end
  end

  def novapay_upgrade
    @novapay_upgrade ||= PayCompiler::Drift::Comparator.call(
      baseline: compilation("novapay"),
      candidate: compilation("novapay_v11", provider_name: "novapay")
    )
  end

  # A pair chosen for its variety of severities, used to assert ordering.
  def change_order_fixture
    @change_order_fixture ||= PayCompiler::Drift::Comparator.call(
      baseline: compilation("steppepay"),
      candidate: compilation("cascade")
    )
  end

  def change(changes, kind, subject_fragment = nil)
    changes.find do |item|
      item.kind == kind && (subject_fragment.nil? || item.subject.include?(subject_fragment))
    end
  end
end
