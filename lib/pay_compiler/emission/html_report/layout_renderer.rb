# frozen_string_literal: true

module PayCompiler
  module Emission
    module HtmlReport
      class LayoutRenderer
        def initialize(document)
          @document = document
        end

        def emit_head
          document.line("<head>")
          document.line("<meta charset=\"utf-8\">")
          document.line("<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">")
          document.line("<title>PayCompiler report — #{document.h(context.provider_name)}</title>")
          document.line("<style>")
          document.line(Assets::STYLESHEET)
          document.line("</style>")
          document.line("</head>")
        end

        def emit_header
          document.line("<header class=\"top\">")
          document.line("<div class=\"wrap\">")
          document.line("<div class=\"brand\">")
          document.line("<span class=\"logo\">PC</span>")
          document.line("<div>")
          document.line("<h1>#{document.h(context.provider_name)} → Space Payments</h1>")
          document.line("<p class=\"sub\">Deterministic compilation report · #{document.h(document.spec_name)} → #{document.h(context.service_filename)}</p>")
          document.line("</div>")
          document.line("</div>")
          document.line("<dl class=\"identity\">")
          document.meta("Provider", context.provider_name)
          document.meta("OpenAPI", Support.read(context.metadata, :openapi, default: nil) || "not recorded")
          document.meta("Target profile", Support.read(context.metadata, :profile, default: nil) || "space_payments")
          document.meta("Compiler", document.compiler_version)
          document.meta("Optimization", Support.read(context.metadata, :optimization, default: nil) || "not recorded")
          document.meta(
            "Specification SHA-256",
            context.spec_digest.to_s.empty? ? "not recorded" : context.spec_digest,
            klass: "wide mono"
          )
          document.line("</dl>")
          document.line("<p class=\"repro\">Reproducible by construction: the report contains no timestamps, no host paths and no random identifiers. " \
                        "The same specification digest and the same compiler version always produce a byte-identical file.</p>")
          document.line("</div>")
          document.line("</header>")
        end

        def emit_nav
          document.line("<nav class=\"nav\"><div class=\"wrap\">")
          [
            ["pipeline", "Pipeline"],
            ["verification", "Verification"],
            ["operations", "Operations"],
            ["types", "Type map"],
            ["diagnostics", "Diagnostics (#{context.diagnostics.length})"],
            ["provenance", "Provenance"],
            ["code", "Generated Ruby"]
          ].each do |anchor, label|
            document.line("<a href=\"##{document.h(anchor)}\">#{document.h(label)}</a>")
          end
          document.line("</div></nav>")
        end

        def emit_footer
          document.line("<footer class=\"foot\"><div class=\"wrap\">")
          document.line("<p>PayCompiler #{document.h(document.compiler_version)} · profile #{document.h(Support.read(context.metadata, :profile, default: nil) || 'space_payments')} · " \
                        "specification #{document.h(document.spec_name)} · SHA-256 #{document.h(document.short_digest)}</p>")
          document.line("<p class=\"muted\">Every decision on this page is either taken from the specification (explicit), derived from stated evidence (inferred) " \
                        "or explicitly left open (unresolved). The compiler never reports a confidence score it cannot justify.</p>")
          document.line("</div></footer>")
        end

        def emit_script
          document.line("<script>")
          document.line(Assets::SCRIPT)
          document.line("</script>")
        end

        private

        attr_reader :document

        def context
          document.context
        end
      end
    end
  end
end
