# Runtime plugin fixtures

Plugin directories `test/platform/plugins/loader_test.exs` loads through the
real loader (ADR 0065). Never compiled by Mix: the loader compiles them at
test time. Each fixture is generic; core names no real plugin.

- `counter` — a good plugin: a live page, a rail item (with its own `icon_path` and a
  `permissions/0` rail entry), a version, one process, and `assets/` (`plugin.js`,
  `plugin.css`, an icon, and a `.txt` the asset route refuses).
- `summaries` — the authoring skill's worked example, byte for byte
  (`skill_contract_test.exs` checks it): a page that mints one background
  space per document, seats the agent the install chose and renders its reply,
  plus a bundled skill in `skills/summarising-documents.md`.
- `kit_probe` — a page rendering the plugin kit's markdown block
  (`Platform.Plugins.Kit.markdown/1`) in both densities, over beekeeping notes
  with every heading level, a wide table, a long URL, a long code line and a
  `<script>` line, plus a kit canvas block (`Platform.Plugins.Kit.canvas/1`)
  for each canvas id its query names (`?c1=<id>&c2=<id>&c3=<id>`).
  `test/platform_web/plugin_kit_isolation_test.exs`,
  `test/platform/plugins/kit_canvas_test.exs`.
- `tall_page` — a page taller than any viewport whose root has no scroll or
  height styling: 150 rows ending in `#tall-page-end`, and one 2000px-wide
  box inside an `overflow-x:auto;max-width:100%` wrapper (`#tall-page-wide`)
  that scrolls sideways inside itself. The page host scrolls it.
  `test/platform_web/plugin_page_scroll_test.exs`.
- `kit_stale_attr` — calls the kit markdown block with an attribute it does not
  declare (`tone`); the loader switches it off naming the markdown block.
  `test/platform/plugins/kit_change_test.exs`.
- `kit_no_text` — calls the kit markdown block without its required `text`.
- `kit_gone` — calls a kit component that does not exist (`gallery/1`); the
  reason says "a kit component".
- `warns_only` — compiles with an unused-variable warning and no kit use; it
  loads On, as any warning that does not name the kit.
- `kit_unused_import` — imports the kit and uses none of it; the compiler's
  `unused import Platform.Plugins.Kit` warning names the kit but is not a kit
  change, so it loads On.
- `core_gone` — calls a core function that does not exist
  (`Platform.RetiredForTest.gone/1`) and renders a core component that does
  not exist (`PlatformWeb.CoreComponents.retired_for_test_badge/1`); the
  loader switches it off naming the first call and "1 more".
  `test/platform/plugins/core_change_test.exs`.
- `own_missing` — calls a module of its own that does not exist
  (`Plugins.OwnMissing.Helper.f/1`) and nothing else; it loads On, never
  reported as a missing core call.
- `api_digest` — a generic Digest plugin that omits `plugin_api/0` (so it is
  treated as written for plugin API 1) and calls one core function
  (`Platform.Plugins.Api.current/0`), so a version note can name either a
  callback or a call. `test/platform/plugins/api_test.exs`.
- `api_future` — declares `plugin_api/0` = 99; the loader keeps it off with
  "Needs plugin API 99; this install has 1."
- `digest` — declares two scheduled jobs (`jobs/0`), `nightly_digest` and
  `fails` (timeout 1 s), both at 02:00 daily. Each run calls the function in
  `:digest_fixture_hook`, so a test decides what it returns. It also declares
  two inbox kinds, `digest_ready` and `digest_alert` (push, unless
  `:digest_fixture_alert_push` is false), and a page whose title, the
  plugin's display name, `:digest_fixture_title` sets.
  `test/platform/plugins/jobs_test.exs`, `test/platform/plugins/inbox_test.exs`.
- `clash` — claims a core tool name (`skill_list`).
- `crashing` — its `children/0` raises.
- `outside` — declares a core module outside its `Plugins.Outside` namespace.
- `tool_alpha` — declares tools (`plugin_tools/0`): `save` writes a record
  keyed by the calling space's key; `slow` (timeout 100 ms) sleeps past it,
  `boom` raises, `refuse` returns an error, `big` returns over 64 KB and
  `whoami` echoes its context. `test/platform/plugins/tool_calls_test.exs`.
- `tool_beta` — also declares a tool named `save`, writing its own records:
  calls are keyed by (plugin, tool).
- `tool_invalid` — a declaration with a blank description; the loader
  refuses it as "Invalid tool declaration".

The syntax-error case is written by the test into a temporary copy of
`counter`, so no unparseable file is committed (the formatter reads `test/`).
