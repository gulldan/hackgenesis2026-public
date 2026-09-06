# frozen_string_literal: true

require "minitest/autorun"
require "json"
require "open3"
require "rbconfig"
require "ripper"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "pay_compiler"
require "pay_compiler/conformance/mock_server_renderer"
require "pay_compiler/conformance/harness_renderer"
require "pay_compiler/conformance/runner_renderer"
require_relative "../support/target_profile_fixture"

# Compiles the checked-in specifications once and renders the conformance
# artifacts from the resulting emission context. Renderer unit tests use an
# explicit provider-compatible nominal currency so they test rendering rather
# than the production Money<RUB> release gate; ConformanceLoop covers that gate.
module ConformanceFixture
  ROOT = File.expand_path("../..", __dir__)
  SPECS = {
    "novapay" => "docs/provider_api.yaml",
    "fintrail" => "docs/specs/fintrail.yaml",
    "cascade" => "docs/specs/cascade.yaml",
    "steppepay" => "docs/specs/steppepay.yaml",
    "formpay" => "docs/specs/formpay.yaml"
  }.freeze
  PROFILE_CURRENCIES = {
    "novapay" => "RUB",
    "fintrail" => "EUR",
    "cascade" => "USD",
    "steppepay" => "KZT",
    "formpay" => "USD"
  }.freeze

  module_function

  def profile
    @profile ||= PayCompiler::Domain::TargetProfile.load(File.join(ROOT, "profiles/space_payments.v1.yml"))
  end

  def profile_for(provider)
    TargetProfileFixture.for_currency(PROFILE_CURRENCIES.fetch(provider))
  end

  # The conformance renderers read HIR-level facts only, so the MIR
  # optimization level is irrelevant here; O0 keeps these tests independent of
  # the optimizer.
  def context(provider)
    @contexts ||= {}
    @contexts[provider] ||= begin
      result = PayCompiler::Application::CompileSpecification.new.call(
        spec_path: File.join(ROOT, SPECS.fetch(provider)),
        provider_name: provider,
        profile: profile_for(provider),
        optimize: false
      )
      raise "analysis of #{provider} failed: #{result.diagnostics.map(&:to_s)}" unless result.compilation

      PayCompiler::Emission::Context.new(result.compilation)
    end
  end

  def mock_server(provider)
    PayCompiler::Conformance::MockServerRenderer.new(context(provider)).render
  end

  def harness(provider)
    PayCompiler::Conformance::HarnessRenderer.new(context(provider)).render
  end

  def runner(provider)
    PayCompiler::Conformance::RunnerRenderer.new(context(provider)).render
  end

  def service(provider)
    PayCompiler::Emission::RubyServiceRenderer.new(context(provider)).render.content
  end

  def artifacts(provider)
    {
      context(provider).service_filename => service(provider),
      "mock_provider.rb" => mock_server(provider),
      "platform_contract.rb" => harness(provider),
      "run.rb" => runner(provider)
    }
  end

  # Lays the artifacts out the way the pipeline does: the service at the root of
  # the output directory, the conformance files one level below it.
  def with_workspace(provider)
    Dir.mktmpdir("paycompiler-conformance") do |directory|
      conformance = File.join(directory, "conformance")
      Dir.mkdir(conformance)
      artifacts(provider).each do |name, content|
        destination = name.end_with?("_service.rb") ? directory : conformance
        File.write(File.join(destination, name), content)
      end
      yield directory, conformance
    end
  end

  def run_ruby(*arguments, chdir:)
    Open3.capture3(RbConfig.ruby, *arguments, chdir: chdir)
  end

  # Writes a driver next to the generated files and runs it in a subprocess so
  # the generated constants never leak into the test process.
  def drive(provider, source, *arguments)
    with_workspace(provider) do |_directory, conformance|
      File.write(File.join(conformance, "driver.rb"), source)
      stdout, stderr, status = run_ruby("driver.rb", *arguments, chdir: conformance)
      raise "driver failed (#{status.exitstatus}):\n#{stdout}\n#{stderr}" unless status.success?

      JSON.parse(stdout.lines.last.to_s)
    end
  end
end
