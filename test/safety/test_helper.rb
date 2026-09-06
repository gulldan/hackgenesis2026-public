# frozen_string_literal: true

require "minitest/autorun"

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "pay_compiler"
require "pay_compiler/safety/auditor"
require "pay_compiler/safety/report_renderer"
require_relative "../support/target_profile_fixture"

# Compiles the bundled specifications once per process. The safety rules read a
# real compiled model, so a hand-written stub would only prove that the stub
# matches the rules.
module SafetyFixtures
  ROOT = File.expand_path("../..", __dir__)
  SPECS = {
    "novapay" => "docs/provider_api.yaml",
    "fintrail" => "docs/specs/fintrail.yaml",
    "steppepay" => "docs/specs/steppepay.yaml",
    "cascade" => "docs/specs/cascade.yaml",
    "tollgate" => "docs/specs/tollgate.yaml"
  }.freeze
  PROFILE_CURRENCIES = {
    "novapay" => "RUB", "fintrail" => "EUR", "steppepay" => "KZT", "cascade" => "USD",
    "tollgate" => "EUR"
  }.freeze

  module_function

  def profile
    @profile ||= PayCompiler::Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
  end

  def profile_for(provider)
    TargetProfileFixture.for_currency(PROFILE_CURRENCIES.fetch(provider))
  end

  def compilation(provider)
    @compilations ||= {}
    @compilations[provider] ||= begin
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: File.join(ROOT, SPECS.fetch(provider)),
        provider_name: provider,
        profile: profile_for(provider)
      )
      raise "could not compile #{provider}: #{result.diagnostics.join("\n")}" if result.compilation.nil?

      result.compilation
    end
  end

  def report(provider)
    @reports ||= {}
    @reports[provider] ||= PayCompiler::Safety::Auditor.new.call(compilation(provider))
  end

  def finding(provider, code)
    report(provider).findings.find { |item| item.code == code }
  end

  def evidence_text(finding)
    finding.evidence.join("\n")
  end
end
