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
- `clash` — claims a core tool name (`skill_list`).
- `crashing` — its `children/0` raises.
- `outside` — declares a core module outside its `Plugins.Outside` namespace.

The syntax-error case is written by the test into a temporary copy of
`counter`, so no unparseable file is committed (the formatter reads `test/`).
