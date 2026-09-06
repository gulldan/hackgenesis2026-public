# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "time"

module PayCompilerEvidence
  ROOT = File.expand_path("../..", __dir__)

  module_function

  def source
    diff = git_value("diff", "--binary", "HEAD")
    {
      "commit" => git_value("rev-parse", "HEAD"),
      "branch" => git_value("branch", "--show-current"),
      "tracked_worktree_clean" => diff.to_s.empty?,
      "tracked_diff_sha256" => diff.to_s.empty? ? nil : Digest::SHA256.hexdigest(diff),
    }
  end

  def runtime
    {
      "ruby" => RUBY_DESCRIPTION,
      "platform" => RUBY_PLATFORM,
      "host_os" => RbConfig::CONFIG["host_os"],
      "container_image" => ENV["PAYCOMPILER_RUNTIME_IMAGE"],
    }
  end

  def input(path)
    absolute = File.expand_path(path, ROOT)
    {
      "path" => absolute.delete_prefix("#{ROOT}/"),
      "bytes" => File.size(absolute),
      "sha256" => Digest::SHA256.file(absolute).hexdigest,
    }
  end

  def write(path, payload)
    absolute = File.expand_path(path, ROOT)
    FileUtils.mkdir_p(File.dirname(absolute))
    File.write(absolute, "#{JSON.pretty_generate(payload)}\n")
  end

  def generated_at
    Time.now.utc.iso8601
  end

  def git_value(*arguments)
    stdout, _stderr, status = Open3.capture3("git", *arguments, chdir: ROOT)
    status.success? ? stdout.strip : nil
  end
  private_class_method :git_value
end
