# frozen_string_literal: true

require_relative "lib/pay_compiler/version"

Gem::Specification.new do |spec|
  spec.name = "pay_compiler"
  spec.version = PayCompiler::VERSION
  spec.authors = ["HackGenesis 2026 Team"]
  spec.summary = "Deterministic compiler from payment-provider OpenAPI to Space Payments Ruby integrations"
  spec.homepage = "https://github.com/gulldan/hackgenesis2026"
  spec.license = "MIT"
  spec.required_ruby_version = "~> 4.0"
  spec.files = Dir["bin/*", "lib/**/*.rb", "profiles/*.yml", "README.md", "LICENSE"]
  spec.bindir = "bin"
  spec.executables = %w[paycompiler integrate]
  spec.require_paths = ["lib"]
  spec.metadata = {
    "rubygems_mfa_required" => "true",
    "source_code_uri" => spec.homepage
  }

  # Used by the compiler and by every generated integration: money is never
  # computed in binary floating point. Not a default gem since Ruby 3.4.
  spec.add_dependency "bigdecimal"
end
