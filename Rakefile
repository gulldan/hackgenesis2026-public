# frozen_string_literal: true

require "rake/testtask"

Rake::TestTask.new do |task|
  task.libs << "lib"
  task.libs << "test"
  task.pattern = "test/**/*_test.rb"
  task.warning = true
end

lint_skip_reason = nil
begin
  require "rubocop/rake_task"

  RuboCop::RakeTask.new(:lint) do |task|
    task.options = ["--display-cop-names"]
    task.formatters = ["progress"]
  end

  namespace :lint do
    desc "Apply safe autocorrections"
    task :fix do
      sh "rubocop --autocorrect"
    end

    desc "Apply every autocorrection, including the ones marked unsafe"
    task :fix_unsafe do
      sh "rubocop --autocorrect-all"
    end

    desc "Report offences grouped by cop"
    task :summary do
      sh "rubocop --format offenses"
    end
  end
rescue LoadError
  lint_skip_reason = "rubocop is not installed; run bundle install"
end

if lint_skip_reason
  desc "Explain why lint is unavailable on this Ruby"
  task :lint do
    abort lint_skip_reason
  end
end

desc "Run generated self-consistency regression (PAYCOMPILER_SPLIT=train|validation|test|all, default train)"
task :conformance do
  require_relative "test/conformance/reporter"

  abort("self-consistency regression: расхождения с test/conformance/expectations.yml") unless ConformanceReport.call
end

namespace :conformance do
  desc "Rewrite self-consistency coverage counts from a zero-failure run (read the diff!)"
  task :record do
    require_relative "test/conformance/recorder"

    ConformanceRecorder.call
  end
end

desc "Soak the fuzzer (ITERATIONS=200 SEED=0 MODE=inline|subprocess BASE=... SAVE=1)"
task :fuzz do
  arguments = [
    "--iterations", ENV.fetch("ITERATIONS", "200"),
    "--seed", ENV.fetch("SEED", "0"),
    "--mode", ENV.fetch("MODE", "inline"),
  ]
  arguments.push("--base", ENV.fetch("BASE")) if ENV.key?("BASE")
  arguments.push("--mutations", ENV.fetch("MUTATIONS")) if ENV.key?("MUTATIONS")
  arguments << "--save" if ENV.key?("SAVE")
  ruby("script/fuzz.rb", *arguments)
end

desc "Blackbox sweep over every specification in the corpus (ONLY=real CONFORMANCE=1)"
task :corpus do
  arguments = []
  arguments.push("--only", ENV.fetch("ONLY")) if ENV.key?("ONLY")
  arguments.push("--filter", ENV.fetch("FILTER")) if ENV.key?("FILTER")
  arguments << "--conformance" if ENV.key?("CONFORMANCE")
  arguments.push("--json", ENV.fetch("JSON")) if ENV.key?("JSON")
  ruby("script/corpus_report.rb", *arguments)
end

desc "Run the test suite and the linter"
task check: %i[test lint]

task default: :check
