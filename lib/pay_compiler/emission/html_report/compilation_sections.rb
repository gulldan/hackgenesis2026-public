# frozen_string_literal: true

require_relative "../../conformance/verification_status"

module PayCompiler
  module Emission
    module HtmlReport
      class CompilationSections
        PLATFORM_STATUSES = %w[in_progress approved rejected].freeze
        CONTRACT_PROCEDURE = {
          "create" => "check_conditions + create_request",
          "status" => "fetch_status",
          "callback" => "process_callback"
        }.freeze

        def initialize(document)
          @document = document
        end

        def emit_pipeline
          section("pipeline", "Compilation pipeline", "Four stages, each with the counts it actually produced.") do
            line("<ol class=\"stages\">")
            pipeline_stages.each_with_index do |stage, index|
              line("<li class=\"stage\">")
              line("<div class=\"stage-head\"><span class=\"step\">#{index + 1}</span><h3>#{h(stage[:title])}</h3></div>")
              line("<p class=\"stage-note\">#{h(stage[:note])}</p>")
              line("<dl class=\"counts\">")
              stage[:counts].each do |label, value|
                line("<div><dt>#{h(label)}</dt><dd>#{h(value)}</dd></div>")
              end
              line("</dl>")
              line("</li>")
            end
            line("</ol>")
          end
        end

        def emit_operations
          section("operations", "Operations", "Every operation the frontend extracted, with the target contract slot it was bound to.") do
            line("<div class=\"scroll\">")
            line("<table>")
            line("<thead><tr><th>Direction</th><th>Method</th><th>Path</th><th>Operation</th><th>Role</th><th>BaseService contract</th><th>Classification</th><th>Pointer</th></tr></thead>")
            line("<tbody>")
            if context.operations.empty?
              line("<tr><td colspan=\"8\" class=\"empty\">No operations were extracted from the specification.</td></tr>")
            else
              context.operations.each { |operation| emit_operation_row(operation) }
            end
            line("</tbody>")
            line("</table>")
            line("</div>")
          end
        end

        def emit_verification
          status = Conformance::VerificationStatus
          section(
            "verification",
            "Verification status",
            "Generated self-consistency and independent provider certification are different evidence classes."
          ) do
            line("<div class=\"scroll\">")
            line("<table>")
            line("<thead><tr><th>Evidence</th><th>Status</th><th>Scope</th></tr></thead>")
            line("<tbody>")
            line("<tr><td><code>#{h(status::SELF_CONSISTENCY_KIND)}</code></td><td><code>#{h(status::SELF_CONSISTENCY_STATUS)}</code></td>" \
                 "<td>Generated service, mock, fixtures, and assertions share this verified compilation.</td></tr>")
            line("<tr><td>Independent provider certification</td><td><code>#{h(status::INDEPENDENT_PROVIDER_CERTIFICATION)}</code></td>" \
                 "<td>No provider-sourced sandbox capture, contract fixture, or official SDK oracle was supplied or invented.</td></tr>")
            line("</tbody>")
            line("</table>")
            line("</div>")
          end
        end

        def emit_type_map
          section("types", "Type map", "How provider values become platform values. Each row is a typed conversion, not a rename.") do
            line("<div class=\"scroll\">")
            line("<table>")
            line("<thead><tr><th>Type</th><th>Provider side</th><th>Platform side</th><th>Conversion</th><th>Representation</th><th>Decision</th></tr></thead>")
            line("<tbody>")
            type_rows.each do |row|
              line("<tr>")
              line("<td><code>#{h(row[:type])}</code></td>")
              line("<td class=\"mono small\">#{h(row[:provider])}</td>")
              line("<td class=\"mono small\">#{h(row[:platform])}</td>")
              line("<td>#{h(row[:conversion])}</td>")
              line("<td>#{h(row[:representation])}</td>")
              line("<td>#{badge(row[:decision], row[:decision])}</td>")
              line("</tr>")
            end
            line("</tbody>")
            line("</table>")
            line("</div>")
            emit_status_table
          end
        end

        private

        attr_reader :document

        def context
          document.context
        end

        def compilation
          document.compilation
        end

        def spec
          document.spec
        end

        def mappings
          document.mappings
        end

        def line(text = "")
          document.line(text)
        end

        def h(value)
          document.h(value)
        end

        def badge(text, kind)
          document.badge(text, kind)
        end

        def section(id, title, subtitle = nil, &block)
          document.section(id, title, subtitle, &block)
        end

        def pipeline_stages
          [
            {
              title: "Source → AST",
              note: spec.available? ? "Psych syntax tree of the specification, every node addressable by JSON Pointer." : "The specification was not readable at render time; AST counts are omitted rather than guessed.",
              counts: ast_counts
            },
            {
              title: "AST → HIR",
              note: "Operations, vocabularies and field bindings with a provenance record per decision.",
              counts: {
                "operations" => context.operations.length,
                "schemas" => spec.schema_count || "not available",
                "status values" => context.status_map.length,
                "error values" => context.error_map.length,
                "field bindings" => context.field_mappings.length,
                "diagnostics" => context.diagnostics.length
              }
            },
            {
              title: "HIR → MIR",
              note: "Typed lowering onto the four-procedure target contract; the verifier rejects incompatible payment types.",
              counts: mir_counts
            },
            {
              title: "MIR → artifacts",
              note: "Ruby service, source map, fixtures, documentation, receipt and this report.",
              counts: {
                "generated files" => artifact_names.length,
                "Ruby lines" => document.ruby_lines.length,
                "mapped sections" => mappings.length,
                "lines with provenance" => document.provenance_line_count
              }
            }
          ]
        end

        def ast_counts
          return { "status" => "not available" } unless spec.available?

          {
            "pointer spans" => spec.span_count,
            "documents" => 1,
            "source lines" => spec.lines.length,
            "bytes" => spec.byte_size
          }
        end

        def mir_counts
          counts = {
            "contract procedures" => "#{bound_procedures.length}/4",
            "typed tables" => context.status_map.length + context.error_map.length,
            "money scale" => money_factor_text
          }
          if compilation.respond_to?(:mir) && compilation.mir.respond_to?(:procedures)
            procedures = Array(compilation.mir.procedures)
            counts["MIR procedures"] = procedures.length
            counts["MIR instructions"] = procedures.sum { |procedure| Array(procedure.instructions).length }
            counts["effectful instructions"] = procedures.sum do |procedure|
              Array(procedure.instructions).count { |instruction| !Array(instruction.effects).empty? }
            end
          end
          counts
        end

        def bound_procedures
          %w[check_conditions create_request fetch_status process_callback].select do |name|
            mappings.any? { |mapping| mapping[:symbol] == name }
          end
        end

        def artifact_names
          [
            context.service_filename,
            context.source_map_filename,
            "INTEGRATION.md",
            "INTEGRATION_RECEIPT.md",
            "fixtures.json",
            "report.html"
          ]
        end

        def emit_operation_row(operation)
          decision = operation_decision(operation)
          line("<tr>")
          line("<td>#{badge(operation.direction, operation.direction == 'inbound' ? 'inbound' : 'outbound')}</td>")
          line("<td><code>#{h(operation.method)}</code></td>")
          line("<td class=\"mono\">#{h(operation.path)}</td>")
          line("<td class=\"mono\">#{h(operation.id)}</td>")
          line("<td>#{h(operation.role)}</td>")
          line("<td>#{h(CONTRACT_PROCEDURE.fetch(operation.role, 'not bound'))}</td>")
          line("<td>#{badge(decision, decision)}</td>")
          line("<td class=\"mono small\">#{h(operation_pointer(operation) || '—')}</td>")
          line("</tr>")
        end

        def operation_pointer(operation)
          pointer = Support.read(operation.source, :pointer, default: nil)
          pointer.to_s.empty? ? nil : pointer.to_s
        end

        def operation_decision(operation)
          pointer = operation_pointer(operation)
          records = document.provenance_records.select { |record| record[:pointer] == pointer }
          return "unresolved" if pointer && unresolved_pointer?(pointer)
          return "inferred" if records.any? { |record| record[:decision] == "inferred" }
          return "explicit" if records.any? { |record| record[:decision] == "explicit" }

          records.empty? ? "inferred" : records.first[:decision]
        end

        def unresolved_pointer?(pointer)
          context.diagnostics.any? do |diagnostic|
            next false unless diagnostic["code"].to_s.include?("UNRESOLVED")

            document.diagnostic_pointer(diagnostic).to_s.start_with?(pointer)
          end
        end

        def type_rows
          [money_row, id_row, status_row, instant_row]
        end

        def money_row
          currency = Support.read(context.money, :currency, default: nil) || "UNKNOWN"
          provider_scale = Support.read(context.money, :provider_scale, :scale, default: nil) || "unknown"
          provider_repr = Support.read(context.money, :provider_representation, default: nil) || context.money_representation
          platform_scale = Support.read(context.money, :platform_scale, default: nil) || "major"
          platform_repr = Support.read(context.money, :platform_representation, default: nil) || "decimal"
          {
            type: "Money",
            provider: "Money<#{currency},#{provider_scale},#{provider_repr}>",
            platform: "Money<#{currency},#{platform_scale},#{platform_repr}>",
            conversion: money_factor_text,
            representation: "emitted MONEY_REPRESENTATION = #{context.money_representation}",
            decision: money_decision
          }
        end

        def money_factor_text
          factor = Support.read(context.money, :factor, default: nil)
          return "unresolved (emitted fail-safe scale #{context.money_scale})" if factor.nil? || factor.to_s.empty?

          "× #{Support.decimal_string(factor)}"
        end

        def money_decision
          return "unresolved" if context.diagnostics.any? { |diagnostic| diagnostic["code"] == "MONEY-UNIT-UNRESOLVED" }

          record = document.provenance_records.find { |item| item[:rule].to_s.start_with?("MONEY-UNIT") }
          record ? record[:decision] : "inferred"
        end

        def id_row
          create = context.create_operation
          provider_path = context.response_provider_id_path(create) || "not observed"
          max_length = context.external_id_max_length
          {
            type: "Id",
            provider: "Id<provider> ← response #{provider_path}",
            platform: "Id<platform> → operation.id",
            conversion: max_length ? "opaque string, provider limit #{max_length} characters" : "opaque string, no length limit declared",
            representation: "string",
            decision: provider_path == "not observed" ? "unresolved" : "explicit"
          }
        end

        def status_row
          unresolved = context.status_map.count { |_source, target| target == "unresolved" }
          {
            type: "Status",
            provider: "Status<#{context.provider_slug}> #{context.status_map.length} values",
            platform: "Status<space> #{PLATFORM_STATUSES.join(' | ')}",
            conversion: "lookup table, #{context.status_map.length - unresolved} resolved / #{unresolved} unresolved; unknown values fall back to in_progress",
            representation: "string",
            decision: unresolved.positive? ? "unresolved" : "explicit"
          }
        end

        def instant_row
          fields = instant_fields
          {
            type: "Instant",
            provider: fields.empty? ? "no timestamp field observed" : fields.map { |name, format| "#{name} (#{format})" }.join(", "),
            platform: "Instant<iso8601>",
            conversion: fields.empty? ? "no conversion emitted" : "parsed on read; never re-serialized into a signed body",
            representation: fields.map { |_name, format| format }.uniq.join(", "),
            decision: fields.empty? ? "unresolved" : "explicit"
          }
        end

        def instant_fields
          found = {}
          context.operations.each do |operation|
            collect_instants(operation.request_schema, found)
            context.response_pairs(operation).each { |_status, response| collect_instants(response, found) }
          end
          found.sort.to_h
        end

        def collect_instants(node, found, depth = 0)
          return if depth > 8

          plain = Support.plain(node)
          case plain
          when Array
            plain.each { |item| collect_instants(item, found, depth + 1) }
          when Hash
            properties = plain["properties"]
            if properties.is_a?(Hash)
              properties.each do |name, schema|
                next unless schema.is_a?(Hash)

                format = schema["format"].to_s
                found[name.to_s] = "format: #{format}" if format == "date-time" || format == "date"
                if schema["type"].to_s == "integer" && name.to_s.match?(/_at\z|timestamp/) && !found.key?(name.to_s)
                  found[name.to_s] = "integer, see description"
                end
              end
            end
            plain.each_value { |value| collect_instants(value, found, depth + 1) }
          end
        end

        def emit_status_table
          line("<h3 class=\"sub-head\">Status vocabulary</h3>")
          if context.status_map.empty?
            line("<p class=\"empty\">No provider status vocabulary was resolved; the generated service rejects unknown statuses instead of guessing.</p>")
            return
          end

          line("<div class=\"scroll\">")
          line("<table class=\"compact\">")
          line("<thead><tr><th>Provider value</th><th>Platform value</th><th>Effect</th></tr></thead>")
          line("<tbody>")
          context.status_map.each do |source, target|
            effect = case target
                     when "approved" then "final success"
                     when "rejected" then "final failure"
                     when "in_progress" then "non final"
                     else "no safe mapping — the transition stops"
                     end
            klass = target == "unresolved" ? "unresolved" : "explicit"
            line("<tr><td class=\"mono\">#{h(source)}</td><td>#{badge(target, klass)}</td><td>#{h(effect)}</td></tr>")
          end
          line("</tbody></table></div>")
        end
      end
    end
  end
end
