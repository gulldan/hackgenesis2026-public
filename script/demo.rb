#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require_relative "../lib/pay_compiler"

root = File.expand_path("..", __dir__)
output = File.expand_path(ARGV.fetch(0, "tmp/review-demo"), root)
FileUtils.mkdir_p(output)
profile = PayCompiler::Domain::TargetProfile.load(File.join(root, "profiles/space_payments.v1.yml"))
spec = File.join(root, "docs/provider_api.yaml")
compiled = PayCompiler::Application::CompileSpecification.new.call(spec_path: spec, provider_name: "demo", profile: profile)
abort(compiled.diagnostics.join("\n")) unless compiled.success?
resolver = PayCompiler::Decisions::Resolver.new(compiled.compilation)
# Explicit demonstration decisions. This records the reviewer's choices; the
# source does not suddenly become evidence for a previously unstated encoding.
choices = {
  "field.required_if.Recipient.bank_code" => "documented",
  "field.required_if.Recipient.card_number" => "documented",
  "direction.payoutWebhook" => "inbound",
}.freeze
answers = choices.to_h do |subject, value|
  question = resolver.questions.find { |item| item.subject == subject }
  abort("demo question changed: #{subject}") unless question && question.values.any? { |candidate| candidate == value }

  [question, value]
end
lock_path = File.join(output, "demo.lock.yml")
resolver.lockfile_with(answers).write(lock_path)
puts "Сохранены #{answers.length} явных решений для демонстрационной спецификации: #{lock_path}"
result = PayCompiler::Application::GenerateIntegration.new.call(
  spec_path: spec, provider_name: "demo", profile: profile,
  output_dir: File.join(output, "integration"), lock_path: lock_path
)
abort(result.diagnostics.join("\n")) unless result.success?
puts "Артефакты: #{File.join(output, 'integration')}"
# Запись артефактов и допуск к выпуску — разные вердикты. Экран не выводит
# свой ответ, а читает блок release из generation.json этого же запуска, чтобы
# показанное и записанное не могли разойтись.
release = JSON.parse(File.read(result.artifacts.fetch("generation.json"))).fetch("release")
{
  "artifacts_written" => "Артефакты записаны",
  "decisions_closed" => "Решения закрыты",
  "manual_review_required" => "Требуется ручная проверка рисков",
  "cleared" => "Допуск к выпуску",
}.each { |field, label| puts "#{label}: #{release.fetch(field) ? 'да' : 'нет'}" }
puts "Источник вердикта — generation.json (блок release); основания — SAFETY.md и diagnostics.json."
stdout, stderr, status = Open3.capture3(RbConfig.ruby, File.join(output, "integration/conformance/run.rb"))
puts stdout
warn stderr unless stderr.empty?
abort("Локальная проверка завершилась ошибкой") unless status.success?
puts "Демонстрация завершена. Проверен локальный контракт; сертификация провайдера не проводилась."
