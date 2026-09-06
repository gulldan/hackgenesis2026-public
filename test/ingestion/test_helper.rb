# frozen_string_literal: true

require "minitest/autorun"
require "tempfile"

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "pay_compiler/ingestion/loader"

module IngestionTestPaths
  ROOT = File.expand_path("../..", __dir__)
  BROKEN = File.join(ROOT, "docs/specs/broken")

  def fixture(relative_path)
    File.join(ROOT, relative_path)
  end

  def broken(name)
    File.join(BROKEN, name)
  end

  def diagnostic(result, code)
    result.diagnostics.find { |item| item.code == code }
  end

  def with_spec(contents, extension: ".yaml")
    file = Tempfile.new(["paycompiler-spec", extension])
    file.binmode
    file.write(contents)
    file.close
    yield file.path
  ensure
    file&.unlink
  end
end
