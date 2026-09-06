# frozen_string_literal: true

require "minitest/autorun"
require "tmpdir"

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "pay_compiler"

# Role classification is a whole-document decision, so the fixtures are real
# analyses of real specifications: the bundled synthetic four and the vendor
# documents under docs/specs/real, which is where first-match classification
# used to fall apart.
module AnalysisFixtures
  ROOT = File.expand_path("../..", __dir__)
  SPECS = {
    "novapay" => "docs/provider_api.yaml",
    "fintrail" => "docs/specs/fintrail.yaml",
    "cascade" => "docs/specs/cascade.yaml",
    "steppepay" => "docs/specs/steppepay.yaml",
    "paypal" => "docs/specs/real/paypal_payments_v2.json",
    "yookassa" => "docs/specs/real/yookassa.yaml",
    "adyen_payout" => "docs/specs/real/adyen_payout_v68.yaml",
    "adyen_transfer" => "docs/specs/real/adyen_transfer_v4.yaml",
  }.freeze

  module_function

  def model(key)
    @models ||= {}
    @models[key] ||= analyze(File.join(ROOT, SPECS.fetch(key)), key)
  end

  def analyze(path, provider_name)
    ingestion = PayCompiler::Ingestion::Loader.call(path)
    raise "could not load #{path}: #{ingestion.diagnostics.join("\n")}" if ingestion.document.nil?

    PayCompiler::Analysis::Analyzer.new(
      document: ingestion.document,
      source_path: path,
      provider_name: provider_name
    ).call
  end

  def analyze_source(contents, provider_name: "fixture", extension: ".yaml")
    Dir.mktmpdir do |directory|
      path = File.join(directory, "spec#{extension}")
      File.binwrite(path, contents)
      yield analyze(path, provider_name)
    end
  end
end

# Assertions phrased in the vocabulary of the thing under test: "which operation
# plays this role", not "what is operations[3].role".
module RoleAssertions
  def role_of(model, operation_id)
    operation = model.operations.find { |candidate| candidate.id == operation_id }
    refute_nil operation, "no operation #{operation_id.inspect} in #{model.operations.map(&:id).inspect}"
    operation.role
  end

  def operation_for_role(model, role)
    matching = model.operations.select { |operation| operation.role == role }
    assert_operator matching.length, :<=, 1,
      "role #{role} must be awarded to at most one operation, got #{matching.map(&:id).inspect}"
    matching.first
  end

  def assert_role(model, role, operation_id)
    operation = operation_for_role(model, role)
    refute_nil operation, "no operation was bound to role=#{role}"
    assert_equal operation_id, operation.id
  end

  def refute_role(model, role)
    operation = operation_for_role(model, role)
    assert_nil operation, "expected role=#{role} to stay unassigned, got #{operation&.id.inspect}"
  end

  def diagnostics_for(model, code)
    model.diagnostics.select { |diagnostic| diagnostic.code == code }
  end
end

# MoneyInference reads one create operation and its request schema. Building
# that operation directly keeps the fixtures to the schema under test instead
# of a whole specification.
module AnalysisFixture
  SOURCE_PATH = "spec.yaml"
  POINTER = "#/paths/~1payouts/post"

  module_function

  def infer(request_schema, document: { "openapi" => "3.0.3", "paths" => {} })
    infer_from_operations([operation(request_schema)], document: document)
  end

  # Money is not only written by a create request: a specification with no
  # creation endpoint still decodes amounts out of its status responses, so the
  # inference has to be exercised over whole operations and not only over one
  # request schema.
  def infer_from_operations(operations, document: { "openapi" => "3.0.3", "paths" => {} })
    diagnostics = PayCompiler::Diagnostics::Bag.new
    mapping = PayCompiler::Analysis::MoneyInference.new(
      document: document,
      operations: operations,
      source_path: SOURCE_PATH,
      diagnostics: diagnostics
    ).call
    [mapping, diagnostics.to_a]
  end

  def status_operation(responses)
    PayCompiler::Domain::HIR::Operation.new(
      id: "getPayout",
      method: "get",
      path: "/payouts/{payout_id}",
      direction: :outbound,
      role: :status,
      summary: "Payout status",
      parameters: [],
      request_schema: nil,
      responses: responses,
      auth: [],
      source: PayCompiler::Domain::Source.new(path: SOURCE_PATH, pointer: "#/paths/~1payouts~1{payout_id}/get")
    )
  end

  def operation(request_schema)
    PayCompiler::Domain::HIR::Operation.new(
      id: "createPayout",
      method: "post",
      path: "/payouts",
      direction: :outbound,
      role: :create,
      summary: "Create a payout",
      parameters: [],
      request_schema: request_schema,
      responses: {},
      auth: [],
      source: PayCompiler::Domain::Source.new(path: SOURCE_PATH, pointer: POINTER)
    )
  end
end
