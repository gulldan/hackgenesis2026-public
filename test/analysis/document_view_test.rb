# frozen_string_literal: true

require_relative "test_helper"

# A specification is untrusted input of arbitrary shape, and the two ways of
# reading such a node are both wrong: indexing it raises a TypeError that the
# CLI reports as a masked traceback, and guarding it with `is_a?(Hash)` drops a
# branch of the user's contract in silence.
#
# These are the tests for the third way: the read declares the shape it needs,
# a node of another shape is reported at its pointer, and the walk continues.
class AnalysisDocumentViewTest < Minitest::Test
  def test_a_well_shaped_node_is_returned_unchanged_and_says_nothing
    properties = { "amount" => { "type" => "integer" } }

    assert_same properties, view.object(properties, pointer: "#/x", what: "properties")
    assert_empty diagnostics.to_a
  end

  # Absent is not malformed. A specification that omits `properties` is not
  # making a mistake, and reporting it would bury the mistakes that matter.
  def test_an_absent_node_reads_as_empty_without_a_diagnostic
    assert_empty view.object(nil, pointer: "#/x", what: "properties")
    assert_empty view.list(nil, pointer: "#/x", what: "allOf")
    assert_nil view.number(nil)
    assert_nil view.text(nil)
    assert_empty diagnostics.to_a
  end

  def test_a_list_where_an_object_belongs_is_reported_with_its_pointer
    result = view.object([{ "amount" => {} }], pointer: "#/paths/~1p/post/requestBody/properties", what: "properties")

    assert_empty result
    diagnostic = only_diagnostic

    assert_equal "SPEC-SHAPE-001", diagnostic.code
    assert_equal :warning, diagnostic.severity
    assert_equal "#/paths/~1p/post/requestBody/properties", diagnostic.pointer
    assert_equal "properties", diagnostic.details[:member]
    assert_equal "an object", diagnostic.details[:expected]
    assert_equal "an array", diagnostic.details[:found]
  end

  # The compiler keeps reading. One malformed node costs the branch under it
  # and nothing else.
  def test_the_walk_continues_past_a_mismatch
    schema = { "properties" => "not an object", "allOf" => [{ "type" => "object" }] }

    assert_empty view.object(schema["properties"], pointer: "#/s/properties", what: "properties")
    assert_equal [{ "type" => "object" }], view.list(schema["allOf"], pointer: "#/s/allOf", what: "allOf")
    assert_equal 1, diagnostics.to_a.length
  end

  # A lone member written without the list around it is what the document
  # means, so it is read that way - and still reported, because the provider's
  # own tooling need not be as forgiving.
  def test_a_scalar_where_a_list_belongs_is_read_as_one_member_and_reported
    assert_equal ["pending"], view.list("pending", pointer: "#/s/enum", what: "enum")
    assert_equal "SPEC-SHAPE-001", only_diagnostic.code
  end

  def test_a_bound_that_is_not_a_number_is_dropped_and_reported
    assert_nil view.number("1000", pointer: "#/s/minimum", what: "minimum")
    assert_equal "a number", only_diagnostic.details[:expected]
  end

  def test_a_pattern_that_is_not_a_string_is_dropped_and_reported
    assert_nil view.text({ "regex" => "^x$" }, pointer: "#/s/pattern", what: "pattern")
    assert_equal "a string", only_diagnostic.details[:expected]
  end

  # `type` is the one member OpenAPI writes both ways round: a name in 3.0, a
  # list of names in 3.1. Neither reading is a mismatch.
  def test_type_is_read_as_a_name_or_as_a_union
    assert_equal "string", view.type_of({ "type" => "string" })
    assert_equal "string", view.type_of({ "type" => %w[string null] })
    assert_nil view.type_of({})
    assert_empty diagnostics.to_a

    assert_nil view.type_of({ "type" => { "$ref" => "#/x" } }, pointer: "#/s")
    assert_equal "type", only_diagnostic.details[:member]
  end

  # JSON Schema lets a schema be `true` or `false`, and OpenAPI 3.1 inherits
  # that. A boolean schema carries no members; it is not a malformed object.
  def test_a_boolean_schema_is_legal_and_carries_nothing
    assert_empty view.schema(true, pointer: "#/s")
    assert_empty view.schema(false, pointer: "#/s")
    assert_empty diagnostics.to_a
  end

  def test_a_string_where_a_schema_belongs_is_reported
    assert_empty view.schema("PayoutRequest", pointer: "#/components/schemas/X")
    assert_equal "a string", only_diagnostic.details[:found]
  end

  # One mismatch is one report however many rules walk past it, or a document
  # with a malformed node inside a shared component would drown the ones that
  # are only stated once.
  def test_the_same_mismatch_is_reported_once
    3.times { view.object([], pointer: "#/s/properties", what: "properties") }

    assert_equal 1, diagnostics.to_a.length
  end

  def test_distinct_places_are_reported_separately
    view.object([], pointer: "#/a/properties", what: "properties")
    view.object([], pointer: "#/b/properties", what: "properties")

    assert_equal 2, diagnostics.to_a.length
  end

  # The body schema of a response reaches through three nodes the document is
  # free to get wrong, and the reader has to survive all three.
  def test_a_response_body_schema_is_read_through_three_declared_shapes
    response = { "content" => { "application/json" => { "schema" => { "type" => "object" } } } }
    schema, pointer = view.body_schema(response, pointer: "#/r")

    assert_equal({ "type" => "object" }, schema)
    assert_equal "#/r/content/application~1json/schema", pointer
    assert_empty diagnostics.to_a
  end

  def test_a_response_whose_content_is_a_list_yields_no_schema_and_one_diagnostic
    schema, = view.body_schema({ "content" => [{ "application/json" => {} }] }, pointer: "#/r")

    assert_nil schema
    assert_equal "content", only_diagnostic.details[:member]
  end

  def test_a_problem_json_body_is_read_when_there_is_no_plain_json
    response = { "content" => { "application/problem+json" => { "schema" => { "type" => "object" } } } }
    schema, = view.body_schema(response, pointer: "#/r")

    assert_equal({ "type" => "object" }, schema)
  end

  # Resolution merges a reference's own siblings into a fresh hash at every
  # visit, so a `seen` set keyed on the result never matches twice and a legal
  # reference cycle is walked until the stack runs out.
  def test_a_referenced_node_is_identified_by_its_reference
    node = { "$ref" => "#/components/schemas/Node", "description" => "a" }

    assert_equal "#/components/schemas/Node", view.identity_of(node, { "type" => "object" })
  end

  def test_reference_lookups_are_reused_without_leaking_ref_siblings
    document = {
      "components" => {
        "schemas" => {
          "Amount" => { "type" => "number" }
        }
      }
    }
    cached = PayCompiler::Analysis::DocumentView.new(document)
    reference = { "$ref" => "#/components/schemas/Amount" }

    assert_same cached.at("#/components/schemas/Amount"), cached.at("#/components/schemas/Amount")
    assert_same cached.resolve(reference), cached.resolve(reference)
    assert_equal(
      { "type" => "number", "description" => "provider amount" },
      cached.resolve(reference.merge("description" => "provider amount"))
    )
    refute cached.resolve(reference).key?("description")
  end

  def test_an_inline_node_is_identified_by_the_object_it_resolves_to
    resolved = { "type" => "object" }

    assert_equal resolved.object_id, view.identity_of(resolved, resolved)
  end

  # Without a bag there is nowhere to report a mismatch. The read still refuses
  # to raise, because a view is also built by code that has no diagnostics.
  def test_a_view_without_diagnostics_still_refuses_to_raise
    quiet = PayCompiler::Analysis::DocumentView.new({})

    assert_empty quiet.object([], pointer: "#/s", what: "properties")
    assert_equal ["x"], quiet.list("x", pointer: "#/s", what: "enum")
  end

  private

  def diagnostics
    @diagnostics ||= PayCompiler::Diagnostics::Bag.new
  end

  def view
    @view ||= PayCompiler::Analysis::DocumentView.new({}, diagnostics: diagnostics)
  end

  def only_diagnostic
    entries = diagnostics.to_a

    assert_equal 1, entries.length, "expected exactly one diagnostic, got #{entries.map(&:to_s).inspect}"
    entries.first
  end
end
