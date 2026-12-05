# Sheets: an example runtime plugin

A small grid of numbers (columns A to H, rows 1 to 20) with one formula,
`=SUM(<range>)`, written as a runtime plugin
(`docs/decisions/0065-runtime-plugins.md`). It is the worked example the
seeded skill "Writing a runtime plugin" points to.

This folder is **not** part of any image. Nothing under `examples/` is
copied by a Dockerfile (`apps/platform/test/platform/plugins/images_exclude_examples_test.exs`
fails if one ever does), so an install has Sheets only after its admin puts
it in the plugins directory.

## What you are trusting

A runtime plugin is the install admin's code running with **core's full
authority**. It compiles into the core VM and can call anything core can:
`Platform.Repo`, the vault, `System.get_env/1`. The record store Sheets
uses is a convenience, not a boundary, and nothing here is sandboxed.
Loading it is the same trust decision as deploying a core change.

Runtime plugins are off unless the install sets `PLATFORM_PLUGINS_DIR`, and
they stay off by default. Turning them on for a hosted install is a separate
product decision (ADR 0065, "Where a trust tier would hook in").

**Every member sees every sheet.** `plugin_records` has no org, space or
owner column, so Sheets keeps one shared set of sheets per install.

## Install it

1. Set `PLATFORM_PLUGINS_DIR` in core's environment, for example to
   `/data/platform/plugins` (a `plugins` folder on the core data volume).
2. Copy this folder to `<PLATFORM_PLUGINS_DIR>/sheets`. The folder name must
   be `sheets`: the modules live in `Plugins.Sheets`.
3. Restart core, or call the `plugin_load` tool with `name: "sheets"`.
4. The admin page `/admin/plugins` shows Sheets as On; members find it in
   More.

## Layout

```
sheets/
  lib/sheets/extension.ex   the Platform.Extension implementation
  lib/sheets/page.ex        the LiveView at /m/sheets (list and grid)
  lib/sheets/formula.ex     cell values and =SUM, evaluated on the server
  lib/sheets/naming.ex      "Sheet <n>" names and the rename rule
  lib/sheets/data.ex        collections and every store call
  assets/plugin.js          hook Grid: selection, editing, saving, the live wire
  assets/plugin.css         styled only with core's CSS custom properties
  assets/icons/sheets.svg   the icon in More
  test/*_test.exs           ExUnit tests, run through core's loader
  test/*_test.mjs           node tests for plugin.js and plugin.css
```

## Data

Two collections in `Platform.Plugins.Store`, no SQL:

- `sheets`, version 2: `{"name", "cols", "rows"}`. Version 1 was
  `{"title"}`; the step 1 -> 2 turns it into
  `{"name" => title, "cols" => 8, "rows" => 20}` when the plugin loads.
- `cells`, version 1: one record per non-empty cell, id
  `<sheet id>:<address>`, body `{"sheet", "addr", "raw"}`.

A sheet written by a newer version of Sheets is listed greyed as
"Saved by a newer version of Sheets. It can't be opened here." (the store
never decodes its body, so its name is shown as "Name unavailable").

To try the upgrade: copy the folder, set the `sheets` collection in
`lib/sheets/data.ex` to `version: 1` with `upgrades: %{}`, load it, create
some sheets, then load the shipped version. To try a failing upgrade, make
the step raise instead.

## Formula rules

- `=SUM(B2:B6)` or `=SUM(B2)`; a range may be written either way round.
- Text and empty cells inside the range are skipped.
- `1,200` is the number 1200 (comma thousands separators, groups of three).
  Numbers are shown with the viewer's own separators.
- Errors: `Range B2:Z99 is outside the sheet (A1 to H20).`,
  `B7 can't include itself.`, `This formula isn't complete.`,
  `Only SUM works in this version.`, and `C1 can't be computed.` when an
  Error cell is inside the range.

## Tests

From core's `apps/platform`:

```
PLUGIN_DIR=/absolute/path/to/examples/plugins/sheets \
  mix test --include plugin_dir test/platform/plugins/plugin_dir_test.exs
```

loads this folder through the real loader and runs `test/*_test.exs`.
From this folder, `node --test test/*_test.mjs` runs the script and
stylesheet tests (the stylesheet test fails on any raw hex colour).
