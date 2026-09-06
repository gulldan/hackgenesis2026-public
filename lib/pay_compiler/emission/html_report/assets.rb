# frozen_string_literal: true

module PayCompiler
  module Emission
    module HtmlReport
      module Assets
        SCRIPT = <<~JAVASCRIPT
          (function () {
            function each(selector, fn) {
              Array.prototype.forEach.call(document.querySelectorAll(selector), fn);
            }
            each("[data-open]", function (button) {
              button.addEventListener("click", function () {
                each(button.getAttribute("data-open") + " details", function (d) { d.open = true; });
              });
            });
            each("[data-close]", function (button) {
              button.addEventListener("click", function () {
                each(button.getAttribute("data-close") + " details", function (d) { d.open = false; });
              });
            });
            each("[data-only]", function (button) {
              button.addEventListener("click", function () {
                var target = document.querySelector(button.getAttribute("data-only"));
                if (target) { target.classList.add("only-mapped"); }
              });
            });
            each("[data-all]", function (button) {
              button.addEventListener("click", function () {
                var target = document.querySelector(button.getAttribute("data-all"));
                if (target) { target.classList.remove("only-mapped"); }
              });
            });
            each(".prov-list article", function (card) {
              card.addEventListener("click", function () { card.classList.toggle("focused"); });
            });
            window.addEventListener("hashchange", function () {
              each(".flash", function (node) { node.classList.remove("flash"); });
              var target = document.querySelector(window.location.hash ? window.location.hash : "#nothing");
              if (target) { target.classList.add("flash"); }
            });
          })();
        JAVASCRIPT

        STYLESHEET = <<~CSS
          :root {
            color-scheme: light dark;
            --bg: #f7f7f4;
            --panel: #ffffff;
            --panel-2: #f1f1ec;
            --ink: #16181d;
            --ink-2: #565b66;
            --line: #dcdcd4;
            --accent: #1f5f4b;
            --explicit: #1f6f4a;
            --inferred: #8a5a00;
            --unresolved: #a32020;
            --info: #1c5b8c;
            --warning: #8a5a00;
            --error: #a32020;
            --fatal: #7a0f0f;
            --prov: #1f6f4a;
            --sect: #7c7c92;
            --provbg: rgba(31, 111, 74, 0.08);
          }
          @media (prefers-color-scheme: dark) {
            :root {
              --bg: #101216;
              --panel: #171a20;
              --panel-2: #1d2129;
              --ink: #e7e9ee;
              --ink-2: #9aa1ad;
              --line: #2b303a;
              --accent: #62c39b;
              --explicit: #5fb98c;
              --inferred: #d9a441;
              --unresolved: #e8756a;
              --info: #6cb0e0;
              --warning: #d9a441;
              --error: #e8756a;
              --fatal: #ff8f80;
              --prov: #5fb98c;
              --sect: #8b93a4;
              --provbg: rgba(95, 185, 140, 0.10);
            }
          }
          * { box-sizing: border-box; }
          html { background: var(--bg); }
          body {
            margin: 0;
            background: var(--bg);
            color: var(--ink);
            font: 15px/1.55 ui-sans-serif, -apple-system, "Segoe UI", Roboto, "Helvetica Neue", Arial, sans-serif;
            -webkit-text-size-adjust: 100%;
          }
          .wrap { max-width: 1240px; margin: 0 auto; padding: 0 20px; }
          code, .mono, .tx, .no, pre { font-family: ui-monospace, SFMono-Regular, "SF Mono", Menlo, Consolas, "Liberation Mono", monospace; }
          .small { font-size: 12px; }
          .muted { color: var(--ink-2); }
          .empty { color: var(--ink-2); font-style: italic; }

          .top { background: var(--panel); border-bottom: 1px solid var(--line); padding: 26px 0 20px; }
          .brand { display: flex; gap: 14px; align-items: center; }
          .logo {
            display: inline-flex; align-items: center; justify-content: center;
            width: 40px; height: 40px; border-radius: 10px;
            background: var(--accent); color: var(--panel);
            font-weight: 700; letter-spacing: 0.5px;
          }
          h1 { font-size: 22px; margin: 0; letter-spacing: -0.01em; }
          .sub { margin: 2px 0 0; color: var(--ink-2); font-size: 13px; }
          .identity {
            display: grid; gap: 10px 22px; margin: 18px 0 0;
            grid-template-columns: repeat(auto-fit, minmax(190px, 1fr));
          }
          .identity .meta { border-left: 2px solid var(--line); padding-left: 10px; }
          .identity dt { font-size: 11px; text-transform: uppercase; letter-spacing: 0.08em; color: var(--ink-2); }
          .identity dd { margin: 2px 0 0; font-size: 14px; word-break: break-all; }
          .identity .wide { grid-column: 1 / -1; }
          .repro { margin: 16px 0 0; color: var(--ink-2); font-size: 13px; max-width: 90ch; }

          .nav { position: sticky; top: 0; z-index: 5; background: var(--panel-2); border-bottom: 1px solid var(--line); }
          .nav .wrap { display: flex; flex-wrap: wrap; gap: 4px; }
          .nav a {
            color: var(--ink-2); text-decoration: none; font-size: 13px;
            padding: 10px 12px; border-bottom: 2px solid transparent;
          }
          .nav a:hover { color: var(--ink); border-bottom-color: var(--accent); }

          section { padding: 34px 0 6px; }
          h2 { font-size: 18px; margin: 0 0 4px; letter-spacing: -0.01em; }
          h2::before { content: ""; display: inline-block; width: 8px; height: 8px; margin-right: 9px; border-radius: 2px; background: var(--accent); vertical-align: middle; }
          .lede { margin: 0 0 16px; color: var(--ink-2); font-size: 13px; max-width: 95ch; }
          .sub-head { font-size: 13px; text-transform: uppercase; letter-spacing: 0.08em; color: var(--ink-2); margin: 22px 0 8px; }

          .stages { list-style: none; display: grid; gap: 12px; padding: 0; margin: 0; grid-template-columns: repeat(auto-fit, minmax(230px, 1fr)); }
          .stage { background: var(--panel); border: 1px solid var(--line); border-radius: 10px; padding: 14px; position: relative; }
          .stage-head { display: flex; align-items: center; gap: 9px; }
          .stage-head h3 { font-size: 14px; margin: 0; }
          .step { display: inline-flex; align-items: center; justify-content: center; width: 20px; height: 20px; border-radius: 50%; background: var(--panel-2); border: 1px solid var(--line); font-size: 11px; color: var(--ink-2); }
          .stage-note { color: var(--ink-2); font-size: 12px; margin: 8px 0 10px; }
          .counts { margin: 0; display: grid; gap: 4px; }
          .counts > div { display: flex; justify-content: space-between; gap: 10px; border-top: 1px dotted var(--line); padding-top: 4px; }
          .counts dt { color: var(--ink-2); font-size: 12px; }
          .counts dd { margin: 0; font-size: 13px; font-variant-numeric: tabular-nums; }

          .scroll { overflow-x: auto; }
          table { border-collapse: collapse; width: 100%; font-size: 13px; background: var(--panel); border: 1px solid var(--line); border-radius: 8px; }
          th, td { text-align: left; padding: 8px 10px; border-bottom: 1px solid var(--line); vertical-align: top; }
          th { font-size: 11px; text-transform: uppercase; letter-spacing: 0.06em; color: var(--ink-2); background: var(--panel-2); }
          tbody tr:last-child td { border-bottom: none; }
          table.compact td, table.compact th { padding: 6px 10px; }

          .badge { display: inline-block; padding: 1px 7px; border-radius: 999px; font-size: 11px; border: 1px solid; white-space: nowrap; }
          .b-explicit { color: var(--explicit); border-color: var(--explicit); }
          .b-inferred { color: var(--inferred); border-color: var(--inferred); }
          .b-unresolved { color: var(--unresolved); border-color: var(--unresolved); }
          .b-inbound { color: var(--info); border-color: var(--info); }
          .b-outbound { color: var(--ink-2); border-color: var(--line); }

          .sevbar { list-style: none; display: flex; flex-wrap: wrap; gap: 10px; padding: 0; margin: 0 0 16px; }
          .sevbar li { background: var(--panel); border: 1px solid var(--line); border-radius: 8px; padding: 8px 14px; min-width: 90px; }
          .sevbar .n { display: block; font-size: 20px; font-variant-numeric: tabular-nums; }
          .sevbar .l { font-size: 11px; text-transform: uppercase; letter-spacing: 0.07em; color: var(--ink-2); }
          .sevbar li.zero { opacity: 0.45; }
          .sevbar li.sev-fatal .n { color: var(--fatal); }
          .sevbar li.sev-error .n { color: var(--error); }
          .sevbar li.sev-warning .n { color: var(--warning); }
          .sevbar li.sev-info .n { color: var(--info); }

          .controls { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; margin: 0 0 10px; }
          .btn { font: inherit; font-size: 12px; padding: 4px 10px; border-radius: 6px; border: 1px solid var(--line); background: var(--panel); color: var(--ink); cursor: pointer; }
          .btn:hover { border-color: var(--accent); color: var(--accent); }
          .legend { font-size: 12px; color: var(--ink-2); display: inline-flex; align-items: center; gap: 5px; margin-left: 6px; }
          .sw { display: inline-block; width: 10px; height: 10px; border-radius: 2px; }
          .sw.prov { background: var(--prov); }
          .sw.sect { background: var(--sect); }

          .diag { background: var(--panel); border: 1px solid var(--line); border-left-width: 3px; border-radius: 8px; margin: 0 0 6px; }
          .diag.sev-fatal { border-left-color: var(--fatal); }
          .diag.sev-error { border-left-color: var(--error); }
          .diag.sev-warning { border-left-color: var(--warning); }
          .diag.sev-info { border-left-color: var(--info); }
          .diag > summary { cursor: pointer; padding: 8px 12px; display: flex; flex-wrap: wrap; gap: 10px; align-items: baseline; list-style: none; }
          .diag > summary::-webkit-details-marker { display: none; }
          .diag > summary::before { content: "▸"; color: var(--ink-2); font-size: 11px; }
          .diag[open] > summary::before { content: "▾"; }
          .diag .code { font-size: 12px; padding: 1px 6px; border-radius: 4px; background: var(--panel-2); border: 1px solid var(--line); white-space: nowrap; }
          .diag .msg { flex: 1 1 340px; font-size: 13px; }
          .diag .ptr { font-size: 11px; color: var(--ink-2); word-break: break-all; }
          .diag-body { padding: 0 12px 12px 12px; border-top: 1px solid var(--line); }
          .diag-body p { font-size: 13px; max-width: 95ch; }
          .diag-title { font-weight: 600; margin: 10px 0 4px; }
          .rem { color: var(--ink-2); }
          .hint { color: var(--ink-2); font-style: italic; }
          .kv { display: grid; gap: 3px; margin: 8px 0; }
          .kv > div { display: flex; gap: 10px; border-top: 1px dotted var(--line); padding-top: 3px; }
          .kv dt { font-size: 12px; color: var(--ink-2); min-width: 130px; }
          .kv dd { margin: 0; word-break: break-word; }

          .frag-head { font-size: 12px; color: var(--ink-2); margin: 10px 0 4px; }
          .frag { background: var(--panel-2); border: 1px solid var(--line); border-radius: 6px; padding: 6px 0; font-size: 12px; }
          .fl { display: flex; gap: 10px; padding: 0 10px; }
          .fl .no { color: var(--ink-2); text-align: right; min-width: 42px; user-select: none; }
          .fl .tx { white-space: pre; }
          .fl.elide .tx { color: var(--ink-2); font-style: italic; }

          .prov-list { display: grid; gap: 10px; }
          .prov { background: var(--panel); border: 1px solid var(--line); border-radius: 8px; padding: 12px; border-left: 3px solid var(--prov); }
          .prov.thin { border-left-color: var(--sect); }
          .prov > header { display: flex; flex-wrap: wrap; gap: 10px; align-items: baseline; }
          .prov .sym { font-size: 13px; font-weight: 600; }
          .prov .lines { font-size: 12px; color: var(--accent); text-decoration: none; border-bottom: 1px dotted var(--accent); }
          .prov .ptr { font-size: 11px; color: var(--ink-2); word-break: break-all; }
          .rel { margin: 8px 0 0; padding-left: 18px; font-size: 12px; }
          .rel li { margin: 2px 0; }
          .rel li code { font-size: 11px; }
          .rel li.sev-error, .rel li.sev-fatal { color: var(--error); }
          .rel li.sev-warning { color: var(--warning); }
          .rel li.sev-info { color: var(--info); }

          .listing { background: var(--panel); border: 1px solid var(--line); border-radius: 8px; padding: 8px 0; font-size: 12.5px; }
          .ln { display: flex; gap: 12px; padding: 0 10px; border-left: 3px solid transparent; }
          .ln .no { color: var(--ink-2); text-align: right; min-width: 44px; user-select: none; text-decoration: none; }
          .ln a.no:hover { color: var(--accent); text-decoration: underline; }
          .ln .tx { white-space: pre; }
          .ln.prov { border-left-color: var(--prov); background: var(--provbg); }
          .ln.sect { border-left-color: var(--sect); }
          #code.only-mapped .ln:not(.prov):not(.sect) { display: none; }

          .flash { outline: 2px solid var(--accent); outline-offset: 2px; }
          .focused { box-shadow: 0 0 0 2px var(--accent); }

          .foot { border-top: 1px solid var(--line); margin-top: 34px; padding: 18px 0 30px; color: var(--ink-2); font-size: 12px; }
          .foot p { margin: 4px 0; max-width: 95ch; }

          @media (max-width: 700px) {
            .identity { grid-template-columns: 1fr; }
            .nav .wrap { overflow-x: auto; flex-wrap: nowrap; }
          }
          @media print {
            .nav, .controls { display: none; }
            .diag[open] > summary { break-inside: avoid; }
          }
        CSS
      end
    end
  end
end
