# frozen_string_literal: true

require "minitest/autorun"
require "yaml"

# Checks the ground truth in docs/specs/labels/, not the compiler. A yardstick
# that quietly names an operation the specification does not contain, or a
# provider status that is not in its enum, would make every measurement taken
# with it worthless — and it fails silently, because nothing else reads it.
#
# Nothing here loads lib/: the labels must stand on the specification alone.
class LabelsTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  PLATFORM_STATUSES = ["in_progress", "approved", "rejected", "?"].freeze
  UNITS = ["minor", "major", "dynamic"].freeze
  REPRESENTATIONS = ["integer", "decimal_string", "object"].freeze
  # Real specification name => split; a labelled specification is tuned against, so it must be train.
  SPLITS = File.readlines(File.join(ROOT, "docs/specs/SPLITS.tsv"), chomp: true)
    .reject { |line| line.empty? || line.start_with?("#") }
    .to_h { |line| line.split("\t").first(2).reverse }.freeze

  def labels
    @labels ||= Dir.glob(File.join(ROOT, "docs/specs/labels/*.yml")).sort.to_h do |file|
      [File.basename(file), YAML.safe_load_file(file)]
    end
  end

  def spec_for(label)
    path = File.join(ROOT, label.fetch("spec"))
    @specs ||= {}
    @specs[path] ||= [YAML.safe_load_file(path, aliases: true), File.read(path)]
  end

  def each_label
    refute_empty(labels, "no ground truth files under docs/specs/labels/")
    labels.each { |file, label| yield(file, label, *spec_for(label)) }
  end

  def test_every_label_points_at_a_specification_in_the_train_split
    each_label do |file, label, _spec, _text|
      assert_path_exists(File.join(ROOT, label.fetch("spec")), file)
      assert_equal("train", SPLITS.fetch(File.basename(label.fetch("spec")), "train"),
        "#{file}: validation and test specifications are measured, never labelled")
    end
  end

  def test_ground_truth_covers_more_than_five_specifications
    assert_operator labels.length, :>, 5
  end

  def test_create_and_status_name_an_operation_the_specification_really_has
    each_label do |file, label, spec, _text|
      ["create", "status"].each do |role|
        expected = label.fetch(role)
        if expected["operation"] == "?"
          refute expected.key?("method"), "#{file}: an unresolved #{role} must not claim a method"
          refute expected.key?("path"), "#{file}: an unresolved #{role} must not claim a path"
          next
        end

        operation = spec.fetch("paths").dig(expected.fetch("path"), expected.fetch("method").downcase)

        refute_nil(operation, "#{file}: #{role} points at #{expected['method']} #{expected['path']}, which is not in the specification")
        next if expected["operation"].nil?

        assert_equal(expected["operation"], operation["operationId"],
          "#{file}: #{role} names an operationId the specification does not use")
      end
    end
  end

  def test_status_maps_cover_the_provider_vocabulary_and_only_the_target_one
    each_label do |file, label, spec, _text|
      declared = label["status_map"]
      next unless declared

      assert_empty(declared.values.map(&:to_s) - PLATFORM_STATUSES,
        "#{file}: target statuses must be one of #{PLATFORM_STATUSES.join(', ')}")

      vocabulary = status_enums(spec)
      next if vocabulary.empty? # numeric or undeclared states, nothing to compare against

      assert_equal(vocabulary, declared.keys.map(&:to_s).sort,
        "#{file}: the label and the specification disagree about which statuses exist")
    end
  end

  def test_referenced_security_schemes_headers_and_fields_exist_in_the_specification
    each_label do |file, label, spec, text|
      schemes = spec.dig("components", "securitySchemes") || {}

      named = Array(label.dig("auth", "credentials"))

      assert_empty(named - schemes.keys, "#{file}: names a security scheme the specification does not define")
      assert_equal(credential_header(schemes, named), label.dig("auth", "header"),
        "#{file}: the credential header does not follow from the security schemes the label names")

      # Compared as name lists, not with assert_includes: a failure there would
      # print the whole specification and bury the one name that is wrong.
      named_in_text = ([label.dig("callback", "header")].compact + label.fetch("conditional_required", {}).keys)

      assert_empty(named_in_text.reject { |name| text.include?(name) },
        "#{file}: named in the label, absent from the specification")
    end
  end

  def test_formal_callback_and_webhook_containers_are_not_labelled_absent
    each_label do |file, label, spec, _text|
      next unless formal_callback_declared?(spec)

      assert(label.dig("callback", "present"),
        "#{file}: the specification declares callbacks or webhooks, but the label says none exist")
    end
  end

  def test_money_and_signature_use_the_shared_vocabulary
    each_label do |file, label, _spec, _text|
      money = label.fetch("money")

      assert_includes(UNITS, money.fetch("unit"), "#{file}: unknown money unit")
      assert_includes(REPRESENTATIONS, money.fetch("representation"), "#{file}: unknown money representation")
      assert_includes(["inbound", "outbound", "none"], label.fetch("signature").fetch("direction"),
        "#{file}: signature direction must be inbound, outbound or none")
      if label.fetch("signature")["direction"] == "inbound"
        assert(label.dig("callback", "present"),
          "#{file}: an inbound signature cannot exist without an inbound callback")
      end
    end
  end

  def formal_callback_declared?(spec)
    return true if spec["webhooks"].is_a?(Hash) && !spec["webhooks"].empty?

    spec.fetch("paths", {}).values.any? do |path_item|
      path_item.is_a?(Hash) && path_item.values.any? do |operation|
        operation.is_a?(Hash) && operation["callbacks"].is_a?(Hash) && !operation["callbacks"].empty?
      end
    end
  end

  # apiKey carries its own header name; http and oauth2 carry the credential in
  # Authorization by definition of the scheme, and mutualTLS carries none.
  def credential_header(schemes, named)
    named.filter_map do |name|
      scheme = schemes.fetch(name)
      case scheme["type"]
      when "apiKey" then scheme["in"] == "header" ? scheme["name"] : nil
      when "http", "oauth2" then "Authorization"
      end
    end.uniq.sort.join("+")
  end

  # Every enum declared on a property named status or state, anywhere in the
  # document. That is the provider's status vocabulary as the specification
  # states it, which is what the label has to cover exactly.
  def status_enums(node, found = [])
    case node
    when Hash
      node.each do |key, value|
        found.concat(value["enum"]) if ["status", "state"].include?(key) && value.is_a?(Hash) && value["enum"]
        status_enums(value, found)
      end
    when Array then node.each { |item| status_enums(item, found) }
    end
    found.compact.map(&:to_s).uniq.sort
  end
end
