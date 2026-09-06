# frozen_string_literal: true

require "digest"
require "minitest/autorun"
require "open3"
require "rbconfig"

# The split manifest is what makes a corpus number comparable with the last
# one: every real specification is assigned to exactly one split and pinned to
# exact bytes, and the default sweep never measures validation or test.
class CorpusReportBoundaryTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)
  SCRIPT = File.join(ROOT, "script/corpus_report.rb")
  SPLITS = File.readlines(File.join(ROOT, "docs/specs/SPLITS.tsv"), chomp: true)
    .reject { |line| line.empty? || line.start_with?("#") }
    .map { |line| line.split("\t") }

  def test_default_selection_does_not_measure_a_test_specification
    _stdout, stderr, status = run_report("--only", "real", "--filter", "yookassa", "--list")

    refute_predicate status, :success?
    assert_includes stderr, "no specifications matched"
  end

  def test_an_explicit_split_selection_verifies_the_pinned_bytes
    stdout, stderr, status = run_report("--only", "real", "--filter", "yookassa", "--split", "test", "--list")
    digest = SPLITS.find { |_, name, _| name == "yookassa.yaml" }.last

    assert_predicate status, :success?, stderr
    assert_equal "real\tyookassa.yaml\t#{digest}\n", stdout
  end

  def test_every_real_specification_on_disk_has_one_split_and_matches_its_digest
    names = SPLITS.map { |_, name, _| name }
    assert_equal names.length, names.uniq.length, "a specification is assigned twice"
    assert_equal %w[review_test test train validation], SPLITS.map(&:first).uniq.sort

    Dir.glob(File.join(ROOT, "docs/specs/real/*.{yaml,yml,json}")).each do |path|
      row = SPLITS.find { |_, name, _| name == File.basename(path) }

      refute_nil row, "#{File.basename(path)} is not assigned in docs/specs/SPLITS.tsv"
      assert_equal row.last, Digest::SHA256.file(path).hexdigest, "#{File.basename(path)} drifted from its pinned bytes"
    end
  end

  private

  def run_report(*arguments)
    Open3.capture3(RbConfig.ruby, SCRIPT, *arguments, chdir: ROOT)
  end
end
