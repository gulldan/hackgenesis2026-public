# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "pay_compiler"
require "pay_compiler/decisions/lockfile"
require "pay_compiler/decisions/prompter"
require "pay_compiler/decisions/question"
require "pay_compiler/decisions/resolver"
require_relative "../support/target_profile_fixture"

module DecisionsFixture
  ROOT = File.expand_path("../..", __dir__)
  PROFILE = File.join(ROOT, "profiles/space_payments.v1.yml")

  SPECS = {
    novapay: "docs/provider_api.yaml",
    fintrail: "docs/specs/fintrail.yaml",
    steppepay: "docs/specs/steppepay.yaml",
    cascade: "docs/specs/cascade.yaml",
    vague: "docs/specs/broken/no-money-evidence.yaml"
  }.freeze
  PROFILE_CURRENCIES = {
    novapay: "RUB", fintrail: "EUR", steppepay: "KZT", cascade: "USD", vague: "RUB"
  }.freeze

  module_function

  def spec_path(name)
    File.join(ROOT, SPECS.fetch(name))
  end

  # Compiles at O0 so the decisions tests exercise the frontend contract rather
  # than the optimizer.
  def compile(name, provider: name.to_s)
    result = PayCompiler::Application::CompileSpecification.new.call(
      spec_path: spec_path(name),
      provider_name: provider,
      profile: TargetProfileFixture.for_currency(PROFILE_CURRENCIES.fetch(name)),
      optimize: false
    )
    raise "compilation failed: #{result.diagnostics.join("\n")}" if result.compilation.nil?

    result.compilation
  end

  def questions_for(name, provider: name.to_s)
    PayCompiler::Decisions::Resolver.new(compile(name, provider: provider)).questions
  end

  # The same specification as `broken/no-money-evidence.yaml`, with a declared
  # currency so the assumed unit has a concrete factor, and with one sentence
  # about the whole API written into it. Kept out of docs/specs on purpose: a
  # file there is a corpus input and a conformance subject, and these variants
  # only exist to move one sentence around.
  def vague_spec(api_description)
    File.read(spec_path(:vague)).sub(
      /^info: .*$/,
      "info: { title: NoMoneyEvidence, version: \"1.0\", description: #{api_description.inspect} }"
    ) + "                currency:\n                  type: string\n                  enum: [EUR]\n"
  end

  # The analysis a resolver is built from, before any decision was applied. A
  # finished compilation is the wrong input here: it has already had the
  # questions the compiler settled removed from its diagnostics, so an assumed
  # decision would be invisible by the time the test looked.
  def analyze_source(contents, provider: "vague")
    Dir.mktmpdir do |directory|
      path = File.join(directory, "spec.yaml")
      File.binwrite(path, contents)
      ingestion = PayCompiler::Ingestion::Loader.call(path)
      raise "could not load fixture: #{ingestion.diagnostics.join("\n")}" if ingestion.document.nil?

      hir = PayCompiler::Analysis::Analyzer.new(
        document: ingestion.document, source_path: path, provider_name: provider
      ).call
      return {
        provider_name: provider,
        source_path: path,
        spec_digest: Digest::SHA256.hexdigest(contents),
        hir: hir,
        operations: hir.operations,
        mappings: hir.mappings,
        diagnostics: hir.diagnostics
      }
    end
  end

  def question(code:, subject:, options: nil, default: nil, pointer: "#/paths/~1payouts/post", blocking: false, assumption: nil)
    values = options || [%w[minor scales], %w[major identity], %w[unresolved open]]
    PayCompiler::Decisions::Question.new(
      code: code,
      subject: subject,
      prompt: "Which one?",
      options: values,
      default: default || values.first[0],
      pointer: pointer,
      blocking: blocking,
      assumption: assumption
    )
  end
end
