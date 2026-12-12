# ADR 0065: Runtime Plugins

- **Status:** Proposed (task 01a241aa: stage 1 loader, failure rule, contract; stage 2 record store; stage 3 pages, assets, rail entry, admin status; stage 4 authoring tools and the seeded skill; stage 5 the Sheets example plugin, one path guard and the namespace guard's own module)
- **Date:** 2026-12-04
- **Amended:** 2026-12-05 (task 01a243c5): runtime plugins ON by default in prod releases; `PLATFORM_PLUGINS_DIR=off` switches them off (sections 1 and 10)
- **Amended:** 2026-12-05 (task 01a246e2): background spaces a plugin mints, and skills a plugin bundles (section 11); the seeded skill's update path (section 9)
- **Owners:** Team
- **Task:** 01a241aa-fa6a-7000-b41b-6162af9486a7
- **Extends:** [ADR 0055](0055-extension-contract-and-build-time-modules.md). The
  `Platform.Extension` contract is unchanged in shape. A second way to supply an
  implementation is added beside build-time modules; it does not replace them.

## Context

ADR 0055 made every module a build-time choice. A module is a Mix project
compiled into an image flavour, and `Platform.Extensions.list/0` reads
`config :platform, :extensions`. Adding a module therefore needs a new image.
This ADR lets an install load a module from its own data volume at boot,
with no rebuild. The module is written against the same contract.

### The three "already done?" checks (core `origin/main` 20de34b0, read through the ref)

They were re-run at the start of stage 1. None holds.

1. **Is there a loader that reads anything other than app env?** No.
   `git grep -n -E 'Code\.append_path|:code\.add_path|Code\.compile_file|Code\.compile_string|ParallelCompiler|Mix\.install|plugins_dir|PLUGINS_DIR' origin/main -- apps/platform/lib`
   returned zero hits. `git grep -n 'def list' origin/main -- apps/platform/lib/platform/extensions.ex`
   returned exactly one:
   `extensions.ex:27: def list, do: Application.get_env(:platform, :extensions, [])`.
2. **Is there a generic per-extension record store?** No.
   `git grep -l -i -E 'plugin|extension_name|create table\(:extension' origin/main -- 'apps/*/priv/repo/migrations'`
   returned zero files.
3. **Does a later ADR already decide runtime loading?** No. ADR 0055 is still
   titled "Extension Contract and Build-Time Modules", and its § 10 ("How to add
   a module") still builds the module into an image flavour. ADRs 0056 to 0064
   decide other things. `0065` was free on `origin/main`, on every remote branch
   (`git ls-tree` per ref) and in every open PR at the time of writing.

### The compiler is in the release (measured)

Both release Dockerfiles use the Elixir slim image as their runtime base. That
image puts a system Elixir on disk, but it runs in a different VM from the
release. What matters is that the release carries the compiler itself.
`elixir.app` declares `{applications, [kernel, stdlib, compiler]}`, so every
Mix release includes `:elixir`, `:eex` and `:compiler`. `:mix` is not in the
release: `apps/burrow_release/mix.exs` `releases/0` lists platform, game_stream,
social and goals, and nothing lists `:mix`. `Mix.install` and mix tasks are
therefore unavailable at runtime. `Kernel.ParallelCompiler` is available.

The measurement used the ordinary core image built from `main` 20de34b0
(`/app/lib` holds `compiler-9.0.6.4`, `eex-1.20.4`, `elixir-1.20.4` and
`phoenix_live_view-1.1.27`, and no `mix-*`). Two files were mounted read-only
at `/probe`:

- `lib/probe.ex` defines `Plugins.Probe.Page`, which has `use Phoenix.LiveView`
  and a `~H` template, and `Plugins.Probe.Extension`, which has
  `@behaviour Platform.Extension`.
- `eval.exs` compiles that file and renders the page.

The release was then evaluated with only placeholder values for the variables
`config/runtime.exs` requires, and with no network:

```
podman run --rm --network none -v "$PWD:/probe:ro,z" -e VAULT_MASTER_KEY=… \
  -e DATABASE_URL=… -e ATTACHMENT_SIGNING_KEY=… -e MEETING_GUEST_SIGNING_KEY=… \
  -e MEETING_CALENDAR_SIGNING_KEY=… -e SECRET_KEY_BASE=… --entrypoint "" \
  <core image> /app/bin/platform eval 'Code.eval_file("/probe/eval.exs")'
```

Output (exit 0):

```
elixir 1.20.4 otp 28 mix_loaded=false
elixir.app applications: [:kernel, :stdlib, :compiler]
compiled: [Plugins.Probe.Extension, Plugins.Probe.Page]
behaviour: [Platform.Extension]
rendered: <p id="probe">42</p>
live_pages: [%{module: :probe, prefix: "probe", live_view: Plugins.Probe.Page, permission: "probe.use"}]
```

**Decision:** plugins compile inside the running VM with
`Kernel.ParallelCompiler.compile/2`. There is no builder step and no Dockerfile
change, so how Play, Social and Goals are built and shipped does not change.

## Decision

### 1. Where plugins come from

`PLATFORM_PLUGINS_DIR` is read in `config/runtime.exs` into
`config :platform, :plugins_dir` (`Platform.Plugins.Config`).

**Runtime plugins are ON by default in prod releases.** The product owner
decided this on 2026-12-05 (task 01a243c5), superseding the original "off by
default" in this section. How the variable reads:

- `off` (any case, surrounding whitespace ignored) switches runtime plugins
  **off**: no directory is read and no status is recorded. It is the only way
  to switch them off on a prod release.
- Any other non-empty value is the plugins directory.
- Unset or empty means the default directory, `/data/platform/plugins`, a
  `plugins` subdirectory of the core data volume (already mounted at
  `/data/platform`). Core creates it; it starts empty, so being on loads
  nothing until a plugin is put there. Only prod releases have this default
  (`:plugins_default_dir`, set in the `:prod` branch of `config/runtime.exs`):
  **dev and test stay off.**

Empty is not off because systemd `Environment=X=` and compose `X: ""` are how
those tools write "unset"; reading empty as off would let a blank template line
switch an install off by accident. The off switch has to be a deliberate value.

The default lives in core, not in the installer or the hosted provisioning,
because an existing install cannot be pushed a config change, only an image
update. An install on an update channel gets plugins on at its next core
update (a core recreate, which the updater holds while a meeting is live). The
installer gained only the off switch: `[plugins] enabled = false` renders
`PLATFORM_PLUGINS_DIR: "off"` into core-platform's environment; absent or true
renders nothing (`deployment/schema/install-manifest.md`).

Trust, unchanged by the default: a plugin runs with core's full authority
(section 5), and only an agent owned by a root-org admin and holding
`plugins.manage` can write one (section 8). Every member sees every plugin
record: the store is not a boundary and has no scoping column (section 7).

Each subdirectory `<name>` is one plugin. Its sources are `lib/**/*.ex`, and
every module sits inside `Plugins.<CamelName>` (`counter` gives `Plugins.Counter`).

### 2. The loader (`Platform.Plugins.Loader`)

For each plugin, in name order:

1. `<name>` must match `^[a-z][a-z0-9_]{0,31}$`. A leading `_` is therefore
   impossible, which reserves `_core` for core's own records (stage 2).
2. **Namespace guard, before compiling** (§ 4).
3. `Kernel.ParallelCompiler.compile/2` with `return_diagnostics: true`.
   Diagnostics become text with paths **relative to the plugin folder**, never
   the volume path. Each module's bytecode is kept so a reload can be undone.
4. Exactly one compiled module declares `@behaviour Platform.Extension`. It must
   implement every callback in `Platform.Plugins.Contract.required_callbacks/0`.
   It must implement none of the build-time-only callbacks, except a
   `migrations_path/0` that returns `nil`.
5. `Platform.Extensions.validate/1` runs over the built-in modules, the plugins
   already on, and this plugin. `validate/0` was refactored to
   `validate(builtins())`, so the boot check `validate!/0` still covers only
   the built-in modules and still raises for them.
6. If the plugin implements the new optional `children/0`, those children start
   under one `:temporary` supervisor per plugin, below the
   `Platform.Plugins.Supervisor` DynamicSupervisor. The DynamicSupervisor keeps
   only the module name. A plugin's child specs can hold funs from its own
   code, and purging that code ends any process holding such a fun.
7. The plugin joins `Platform.Plugins.Registry`'s active list, which lives in
   `:persistent_term`.

`Platform.Extensions.list/0` is `builtins() ++ Registry.active()`, still read
on every call. The plugin list never goes through `Application.put_env/3`.
`migrations_paths/0` and `assets/0` read the built-in modules only.

The loader is a child of `Platform.Application`, placed after Repo and PubSub
and before the Endpoint. Its `init/1` does the work synchronously, so a page
a plugin contributes is served from the first request, and it always returns
`{:ok, state}`. It is listed in `Platform.Role`'s web children, because every
node serves plugin pages and so every node compiles the directory.

`Platform.Plugins.reload/1` and `unload/1` go through the loader process.
`reload` compiles the new version over the running one and keeps it only if
every step passes. A failed reload keeps the previous version on: its
bytecode is loaded back, and any of its processes the purge ended are started
again. On success the loader broadcasts `{:plugin_changed, name, :reloaded}`
on the PubSub topic `"plugins"`. `unload` broadcasts
`{:plugin_changed, name, :off}`.

### 3. The failure rule: a plugin can never stop the boot

Each step is wrapped against raise, throw and exit. When any step fails, the
loader:

- purges every module in the plugin's namespace (`:code.soft_purge`, then
  `:code.delete`; code still held by one of the plugin's own processes is
  purged hard);
- records the plugin **off** with a one-line reason and the full error text;
- moves on to the next plugin.

The reasons are:

- "Invalid name"
- "Module outside namespace"
- "Failed to compile"
- "No source files"
- "No extension module" / "More than one extension module"
- "Missing callbacks"
- "Uses a build-time callback"
- "Name clashes with core" / "Name clashes with <other plugin>"
- "Crashed while starting"
- "Failed to load", for anything else that raised

A missing directory, or a file where the directory should be, logs a warning
and loads nothing. Status (on or off, reason, error, version from the optional
`version/0`, `loaded_at`, the core build commit of the last good load,
`last_changed_by`) is kept behind `Registry.put_status/2` and
`Registry.statuses/0`. Stage 2 writes it through to the store under the
reserved plugin `_core`, collection `plugin_status` (§ 7), without touching
the loader.

### 4. Namespace guard

The guard lives in `Platform.Plugins.Namespace` (split out of the loader in
stage 5; the loader calls `Namespace.check/3`). Before anything compiles,
every file is parsed with `Code.string_to_quoted/2`
and every `defmodule` / `defprotocol` is resolved. Resolution covers nesting,
`alias` (including `as:` and multi-alias), `__MODULE__` and `Elixir.` prefixes.
A `defimpl` counts by its `for:` target. A module outside `Plugins.<CamelName>`,
or one whose name cannot be resolved without running code, refuses the whole
plugin before compilation. This is what stops a plugin from **redefining**
core modules such as `Platform.Extensions` by declaring them.

It is a guard against mistakes, not a security boundary (§ 5). Code that runs
at compile time (`Module.create/3`, `Code.eval_string/1`) can still define any
module, and no deny-list is attempted. A `defimpl` of a protocol has no effect
for protocols the release consolidated. The modules it defines
(`<Protocol>.Plugins.<CamelName>...`) are also outside the namespace, so a
purge does not remove them.

### 5. What a plugin can reach

**A runtime plugin is the install admin's code, running with the core
process's full authority.** It compiles into the core VM alongside every
release module. The namespace guard stops it from redefining core modules,
but nothing stops it from **calling** them: `Platform.Repo` and raw SQL, the
vault, `System.get_env/1` and therefore every secret in core's environment,
`apply/3`, ports and files. The plugin record store (§ 7) is a convenience a
well-behaved plugin uses instead of SQL. It is not a boundary, and no AST
deny-list is presented as enforcement, because `apply/3` and
`String.to_atom/1` get around any such list. Loading a plugin is the same
trust decision as deploying a core change.

### 6. Pages, assets, the rail entry and admin status (stage 3)

**Pages.** Pages reuse ADR 0055's compiled seam `live "/m/:prefix"` through
`ExtensionPageLive`, which reads `Extensions.live_page_for/1` per request. A
plugin's `live_pages/0` is therefore served with no new page route.
`Platform.Plugins.page_plugin/1` names the plugin behind a prefix. For a
plugin's page the host element carries `data-plugin` and `data-plugin-v` (the
plugin's last load time in unix seconds). When the plugin ships
`assets/plugin.css`, the host renders
`<link rel="stylesheet" href="/plugin-assets/<plugin>/plugin.css?v=<load time>">`.

**Live notices.** The page subscribes to `"plugins"`. On
`{:plugin_changed, name, :reloaded}` for its own plugin, it shows one sticky
full-width line above the nested view: "`<Title>` was updated. Reload to
keep editing." with a Reload button (a full page load, so the new script is
fetched). Since stage 6 the button dispatches `plugin:reload` and
`assets/js/lib/plugin_page_reload.js` calls `location.reload()`, so the page
reloads at its current URL. Until then it was a server redirect to
`/m/<prefix>`, which dropped any query the plugin's script had set with
`history.replaceState` (Sheets' `?sheet=`). The nested view keeps running. On `:off` the line reads
"`<Title>` is unavailable right now." and the host stops rendering the nested
view. Its module has been purged, so the next event could only crash it. The
host survives a nested view's crash: the nested view is its own process, and
LiveView monitors the parent rather than linking to it.

**Assets.** There is one generic route, `GET /plugin-assets/:plugin/*path`
(`PluginAssetController`, behind the same session, external-user and
app-surface plugs as `/proto/...`). It serves files only from
`<plugins_dir>/<plugin>/assets/` of a plugin that is **on**, and only `.js`,
`.mjs`, `.css` and `.svg`, with the matching content type and
`x-content-type-options: nosniff`. Since stage 5 the path rules below are
not written in the asset code: `Platform.Plugins.Assets.resolve/2` calls
`Platform.Plugins.Files.check_segments/1` and `Files.regular_file/3`, the
same guard the authoring tools use (§ 8), and adds only its extension
allow-list, the `assets/` prefix and the plugin-is-on check. It refuses
with a 404:

- a path segment that is empty, `.` or `..`, that carries a `/`, a
  backslash or NUL, that starts with `~`, or that is not UTF-8;
- a symbolic link anywhere between the plugin folder and the file, including
  `assets/` itself (every level is `lstat`ed and none is followed);
- anything that is not a regular file.

Responses carry `cache-control: no-cache` and an ETag from the file's mtime
and size, and a matching `If-None-Match` answers 304. Every URL core builds
also carries `?v=<load time>`. These refusals limit what a request path can
read. They are not a boundary around the plugin, which runs with core's full
authority (§ 5).

**JavaScript.** Core's hooks are compiled into `app.js`. Core adds one hook,
`PluginHook` (`assets/js/hooks/plugin_hook.js`). On `mounted` it reads
`data-plugin` and `data-hook` and `import()`s
`/plugin-assets/<plugin>/plugin.js?v=<data-plugin-v>`. It then delegates
`mounted`, `updated`, `destroyed`, `disconnected` and `reconnected` to
`module.hooks[data-hook]`, with `this` bound to the LiveView hook context. A
plugin's markup is
`phx-hook="PluginHook" data-plugin="<name>" data-hook="<Hook>"`. If the
import fails, or the module has no such hook, the element gets
`data-plugin-js="failed"`. The plugin's own CSS keys its read-only state
(canvas G9) on that attribute. On success the attribute is `"loaded"`.
Since stage 5 the hook re-applies the attribute on `updated` and
`reconnected`, because a LiveView patch of the element clears it. The
import URL is built only from a name matching the loader's
`^[a-z][a-z0-9_]{0,31}$`. `app.js` grows by the hook alone, and the bundle cap
test is unchanged.

**CSS custom properties core exposes.** Measured on the compiled
`priv/static/assets/css/app.css` of this branch. A plugin styles itself only
with these ("rule zero"). They follow light/dark and every theme preset.

- Theme slots, declared per theme and per preset:
  - grounds: `--color-base-100`, `--color-base-200`, `--color-base-300`;
  - ink: `--color-base-content`;
  - every hued slot and its `-content` pair: `--color-primary`,
    `--color-secondary`, `--color-accent`, `--color-neutral`, `--color-info`,
    `--color-success`, `--color-warning`, `--color-error`.
- Core's own slots: `--edge` for borders and gridlines, `--subtle` for quiet
  text, `--color-focus-ring`, and `--color-interactive`. `--color-edge` and
  `--color-subtle` also exist on `:root`, but app.css says to read the bare
  names.
- Radii: `--radius-box` (cards), `--radius-field` (inputs and buttons),
  `--radius-selector` (pills), plus the fixed `--radius-sm`, `--radius-md`,
  `--radius-lg` and `--radius-xl`.
- Fonts: `--font-sans` (Public Sans unless a preset overrides it) and
  `--font-mono` (JetBrains Mono). Weights: `--font-weight-normal`, `-medium`,
  `-semibold` and `-bold`.
- Border width: `--border`.

Tailwind palette variables such as `--color-zinc-*` appear only because core
happens to use them. They are not a contract. Core's utility classes are not a
contract either: Tailwind emits only the classes it scanned in core's source.

**The rail entry.** `IconRail`'s More rows already place every
`Extensions.rail_items/0` item after Voice and Tasks, so a plugin's item
needs no change there. Two findings were measured and fixed:

1. *Visibility.* With a Scope, `IconRail.destinations/1` keeps a key only
   when `Access.module_access?/3` finds a registry rail entry for it, so it
   fails closed. A plugin that declares `rail_items/0` alone is invisible to
   everyone. Social's rail entry works because a migration
   (`20261016190000_grant_social_use_to_builtin_roles`) granted `social.use`
   to the built-in roles, and a runtime plugin ships no migration. A plugin
   therefore declares `permissions/0` with a `rail:` entry that names a
   permission every internal built-in role already carries. `inbox.read` is
   the one the access registry documents as such. Guests never see the entry,
   because `guest_admissible` defaults to false.
2. *Icons.* A plugin's `hero_icon` class may be missing from core's compiled
   CSS. A plugin item may name `icon_path`, an `.svg` under its `assets/`
   matching `[A-Za-z0-9_-]+(/...)*.svg`. `Extensions.rail_items/0` then adds
   `:icon_url`, and the rail paints it as a `currentColor` CSS mask
   (`.plugin-icon`), in the same box as a heroicon. Without one, a plugin's
   `hero_icon` is kept only if core's own destinations use that class.
   Anything else falls back to `hero-puzzle-piece`
   (`IconRail.dest_hero_icon/1`). Runtime items also carry `:plugin`. Their
   `:key`, `:path` and `:label` pass through unchanged, so a later native
   placement can read them. The row markup is Play's and Social's, with no
   badge.

**Admin status.** `/admin/plugins` (`AdminPluginsLive`) is read-only: it has
no upload, edit, install or toggle control. It shows:

- A1: runtime plugins are off, with the variable's name and never a path.
- A2: the directory is empty.
- A3: on, with the version or load time.
- A4: off, with the reason, the first three error lines in mono and a "Show
  full error" expander. The loader already makes every path relative. Since
  stage 6 the expander shows for every error, however short, and a file that
  does not parse is reported with the compiler's whole diagnostic (the
  message, the source snippet and its markers, as `mix compile` prints it,
  with the file named relative to the plugin folder) rather than one
  summary line. `plugin_load` returns the same text in `errors`.
- A5: "Worked on the previous version", shown when the stored last-good
  `core_commit` differs from the running build.
- A6: "Data upgrade failed: `<collection>` version N -> N+1", plus "Its
  records are unchanged at version N."

Two lines go beyond the canvas:

- "The last change didn't load (`<reason>`); the previous version is still
  on." This covers a failed reload that kept the running version.
- "Its background processes have stopped." This covers an on plugin whose
  supervisor died past its restart limit (this node only).

`last_changed_by` is read as `%{agent, for, at}`, with string or atom keys,
or as a plain line. Stage 4 should write that shape. `/admin` shows one notice
while any plugin is off ("1 plugin is off. See Plugins." or "N plugins are
off. See Plugins."), and a Plugins card only on an install with plugins on.
Neither adds a byte to `/admin` on an install without plugins
(`rollup_unlinked_pages_identical_test.exs`). Members never see an off
plugin: it is simply absent from `Extensions.list/0` and so from More.

### 7. Store and versioning (stage 2)

Plugins ship no SQL migrations, and nothing from a plugin enters
`schema_migrations`. A runtime plugin whose `migrations_path/0` is not `nil`
is refused by the loader (§ 2). The task's one core migration,
`20261204170000_create_plugin_records.exs`, adds `plugin_records`:

| column | type |
| --- | --- |
| `plugin`, `collection`, `record_id` | text, not null; unique together |
| `body` | jsonb, not null, default `{}`; GIN index |
| `schema_version` | integer, not null |
| `inserted_at`, `updated_at` | timestamps (usec) |

plus an index on `(plugin, collection)`. No row-level security, like every
other core table. The same migration then calls `Platform.Skills.seed_defaults/0`,
so the plugin skill (stage 4) is seeded without a second migration. Its
`down` drops the table only.

**The API.** `Platform.Plugins.Store`: `get/3`, `put/4`, `delete/3` and
`list/3` (`where:` equality on top-level body keys via jsonb `@>`, `limit:`,
`order_by:` inserted/updated time). Bodies are plain JSON with string keys. A
plugin declares its collections with the optional `collections/0` callback:
a name, a current `version`, an optional JSON Schema (checked with
`ExJsonSchema` on every write; a failure is `{:error, {:invalid, messages}}`)
and `upgrades`, where `upgrades[n]` turns a body at version `n` into one at
`n + 1`. Writes stamp the collection's current version. An unknown plugin or
collection is an error, never a silent write.

**Decision: upgrade eagerly on load, and again on read.**

- **On load.** The loader calls `Store.upgrade_collections/2` after
  validation and before the plugin is switched on. Each collection is
  upgraded in **one transaction**: every record below the current version is
  walked step by step (v -> v+1 -> ...) and rewritten at the current version.
  Each record carries its own version, so a rerun starts where each record
  is. An upgrade does not change `updated_at`, because it is not an edit.
- **On read.** A record below the current version can still appear, written
  by an older node after this one loaded. `get/3` and `list/3` upgrade it in
  a transaction of its own before returning it.

The cost is a load that walks every stale record before the plugin comes
up. That is accepted: the alternative (on-read only) leaves old shapes in the
table indefinitely, and a step that fails would then fail on a member's
click rather than in the admin's status page.

**Rollback rule.** A step that raises, throws or returns a non-map, a
missing step, or an upgraded body that fails the schema **rolls back that
collection's whole transaction**. No record of it changes, none is
half-upgraded, and the rows stay byte-for-byte as they were at their old
version. The plugin is switched off with the reason
`Data upgrade failed: <collection> version N -> N+1` plus the error text.
Collections upgraded before the failing one stay upgraded, since each is its
own transaction. On a **reload** of a plugin that is already on, the swap
rule (§ 3) still holds: the running version stays on and the failure is kept
as its last error. If an earlier collection did upgrade, the running
version then sees those records as newer and refuses them (below), which is
safe but visible. A plugin can never stop the boot through this path: the
upgrade runs inside the loader's guards, and a database error is a failed
upgrade like any other.

**Refusal rule: a newer record is never silently read.** A record whose
`schema_version` is ABOVE the collection's current version was written by a
newer version of the plugin (a rollback, or a mixed-version cluster).
`get/3` returns `{:error, {:newer_version, v}}`. `list/3` returns it as
`%{id, schema_version, newer_version?: true}` with **no body** (the body is
not decoded at all), so a plugin can list it as "saved by a newer version".
`put/4` over it is refused with the same error. `delete/3` is allowed.

**Plugin status.** The loader's status (`Platform.Plugins.Registry`) is
written through to this store under the reserved plugin name `_core`,
collection `plugin_status` (version 1), one record per plugin. No plugin can
take `_core`: plugin names start with a letter. The next boot therefore
knows a plugin's last successful load (time, version, core commit) even when
the plugin now fails, which is what the admin page's "Worked on the previous
version" needs. Persisting is best-effort: a database error is logged and
never reaches the loader.

**Scoping.** `plugin_records` has **no org, space or owner column**, so every
member sees every record a plugin stores. That fits the example plugin on a
single-org install. A per-user or per-space plugin would need a second
migration later, or would have to put the scope into `record_id`.

**Not a boundary.** The store is a convenience, not a security boundary
(§ 5). A runtime plugin runs with core's full authority and can reach
`Platform.Repo` directly. Nothing stops it reading another plugin's records
or `_core`'s.

### 8. Authoring path and authority (stage 4)

**Why tools and not a mount.** The installer's compose gives core-platform
`core-data:/data/platform` and the agent host only `agent-homes:/home`
(re-read at stage 4 in
`deployment/installer/tests/golden/single-host-agents-contained/compose.yaml`).
Agents therefore cannot reach the plugins directory on disk, and must not:
core is its only writer. The authoring path is a core MCP bundle.

**The `plugins` bundle.** Definitions in `Platform.Federation.PluginTools`,
behaviour in `Platform.Plugins.Tools.execute/3`, file handling in
`Platform.Plugins.Files`:

- `plugin_list`: every plugin folder with on/off, reason, version, a kept
  reload's last error, `last_changed_by` and its files.
- `plugin_read_file`, `plugin_write_file`, `plugin_delete_file`: paths
  relative to the plugin folder; no leading `/`, no empty, `.` or `..`
  segment, no backslash or NUL, no segment starting with `~`, UTF-8 only
  (since stage 5, when this became the one guard the asset route also
  calls; `test/platform/plugins/path_guard_test.exs` runs one table of
  cases against the guard and both callers); no symbolic link at any level from the
  plugin folder down (each level is `lstat`ed, none followed); extensions
  `.ex .exs .js .mjs .css .svg .md .json`; UTF-8 text; 256 KB per file and
  2 MB per plugin. The first write creates the plugin folder (and the
  plugins directory itself if the install named one that does not exist).
  A write lands through a temporary file and a rename.
- `plugin_load`: `Platform.Plugins.reload/1`. Returns `status` (on or off),
  `reason`, `errors` (the full text, paths relative) and
  `previous_version_kept`. A failing load of a plugin that is on keeps the
  running version (§ 3), and the tool description says so.
- `plugin_unload`: `Platform.Plugins.unload/1`.

While runtime plugins are off every tool but `plugin_list` refuses with
`plugins_off`.

**Authority.** Agents acting for an install admin, through the normal
`Access.can?(Scope.for_runtime(runtime), "plugins.manage")` check and
nothing else. `plugins.manage` is a module-admin permission declared beside
`admin.use` (module `plugins`): no role carries it, root-org admins hold it
through `Scope.grant_root_admin/3`, and an agent holds it only through an
owner who does (the owner cap), and only while its own runtime profile does
not restrict it away. The bundle maps to `mcp.plugins`. The tool surface
checks the permission and `Platform.Plugins.Tools` checks it again. The
tools are reachable through code mode (`burrow_run`) like every other core
tool, because code mode binds the runtime's effective tools.

Holding `plugins.manage` is as strong as holding `admin.use`: a plugin
runs with core's full authority (§ 5), so an agent that can write and load
one can run any code in core and read core's environment. That is the
hosted-install risk in § 10.

**Audit.** One `platform.plugins.call` row per call, refusals included,
with the agent as actor, the plugin name as `resource_id`, the owner id,
the redacted args (a file's `content` becomes its byte size and SHA-256)
and the result (`ok`, `load_failed`, `error`, `forbidden`).

**Who changed it.** Every successful write, delete, load (failed or not)
and unload records `last_changed_by` as
`%{"agent", "agent_id", "for", "owner_id", "at"}` through the loader
process, so it cannot race a load. The admin page's "Last changed by
<agent>, for <admin>" line reads it. A plugin whose files were written but
never loaded this boot is recorded off with the reason "Not loaded yet".

**The seeded skill.** "Writing a runtime plugin" (`Platform.Plugins.Skill.body/0`)
is appended to `Platform.Skills.do_default_skills/0` and inserted by the
plugin-records migration's `seed_defaults()` call; there is no second
migration. It lists every callback of `Contract.plugin_callbacks/0`, the
store's version rules, the More rail pattern, the forbidden list (stated as
convention, not boundary) and the six visual rules with rule zero's
variables from § 6. `test/platform/plugins/skill_contract_test.exs` fails
when the callbacks section drifts from the behaviour, loads the skill's
worked example through the real loader, and checks the six headings.

### 8a. The example plugin (stage 5)

`examples/plugins/sheets` is a complete runtime plugin: a grid (A to H, 1 to
20) with `=SUM(<range>)` evaluated in Elixir, two store collections
(`sheets` at version 2 with a real 1 -> 2 step, `cells` at version 1), its
own `plugin.js` hook and `plugin.css`, and its own ExUnit and node tests.
It lives outside `apps/`, so the extension boundary test never treats it
as a module, and no Dockerfile copies it:
`test/platform/plugins/images_exclude_examples_test.exs` walks every
Dockerfile and Containerfile in the repo and fails on a `COPY` or `ADD`
of the whole build context (`.`, `./`, `*`) or of anything under
`examples`. Core never names the plugin.

`test/platform/plugins/plugin_dir_test.exs` is the generic runner for a
plugin's own tests. Tagged `:plugin_dir` and excluded by default, it loads
the folder named by the `PLUGIN_DIR` env var through the real loader while
the test files are being required, then requires that folder's
`test/*_test.exs`:

```
PLUGIN_DIR=/abs/path/examples/plugins/sheets \
  mix test --include plugin_dir test/platform/plugins/plugin_dir_test.exs
```

### 9. Contract stability

The callbacks of `Platform.Extension` now have dependents outside the repo,
plus a seeded skill that lists them (`Platform.Plugins.Contract.plugin_callbacks/0`,
which is the behaviour's callbacks minus `@build_time_only`:
`assets/0` and `migrations_path/0`). These changes are now **breaking** and
need a deprecation window:

- removing or renaming a callback;
- changing the shape a callback returns;
- turning an optional callback into a required one.

Adding a new optional callback is not breaking. The plugin skill's drift test
(stage 4) fails until the skill covers it. Seeded skills are insert-only
(`Platform.Skills.seed_defaults/0`), so changing the skill after it ships
needs an update path. That is a recorded follow-up.

*Resolved 2026-12-05 (task 01a246e2, section 11):* seeded rows are owned by
`core` while nobody has edited them, and `Platform.Skills.refresh_core_defaults/0`
rewrites a `core` row whose body differs from the code's. An edited row is
the org's and keeps its text.

*Convention, 2026-12-05 (task 01a246ee stage 2), closing the insert-only
follow-up above:* both plugin skills, "Writing a runtime plugin"
(`Platform.Plugins.Skill`) and "Turning a prototype into a plugin"
(`Platform.Plugins.PrototypeSkill`), are `core`-owned defaults on that one
refresh; there is no second update path. The refresh runs only from
migrations. Changing a seeded default's name, description or content
therefore takes two things in the same change: a new migration, sorting after
every existing one, whose `up/0` calls `Platform.Skills.refresh_core_defaults()`,
and an updated entry in `test/platform/skills/seeded_refresh_test.exs`, which
holds `%{slug => {sha256 of the shipped text, version of the migration that
last refreshed it}}` for every default. That test fails, naming the slug, the
new hash and what to add, when a body changes without its entry; it also
fails when an entry names a migration file that does not exist or does not
call the refresh. Migration `20261205220000` claims the prototype skill on
installs that ran `20261205210000` before stage 1's seed migration. An org
edit (`update_skill/2`, `skill_upsert`) makes any row the org's, `core` rows
included, and the refresh never touches it again; `skill_list` and
`skill_get` report such a row as `seeded_update_available: true` when its
body differs from the shipped one, computed at read time with no column.

This stage added two optional callbacks for runtime plugins:

- `version/0`;
- `children/0`, which ADR 0055 stage 3 had retired for built-in modules.
  Built-in modules still start their own processes, and `Platform.Extensions`
  still starts none.

Task 01a249a1 added one more optional callback for runtime plugins,
`plugin_tools/0` (section 12). A built-in module that implements it is
ignored. Its declaration shape (`name`, `description`, `input_schema`, `run`,
`timeout_ms`) is now part of the contract: removing a key or changing what
`run` receives (`args`, `ctx`) is breaking under the rules above.

The plugin kit (`Platform.Plugins.Kit`, section 13) is exempt from this
window: a kit change switches its callers off with the component named, and
the install's agents fix the call. See section 13, "How a kit change reaches
plugins".

### 10. Where a trust tier would hook in

A signature or review check would sit **in the loader, between reading the
source and compiling it**, next to the namespace guard. A plugin that fails it
would be switched off like any other failure. **None of this is built here.**
There is no sandboxing, signing, review flow, marketplace or upload page.

**The hosted case.** On a hosted install, core's environment holds credentials
that the customer's admin does not otherwise see. With plugins on, that admin
could read them through a plugin, and so could an agent acting for that admin
through the stage-4 tools. This section originally kept `PLATFORM_PLUGINS_DIR`
off by default for that reason. On 2026-12-05 the product owner decided
otherwise (task 01a243c5): plugins are ON by default in prod releases, hosted
installs included, and the credentials in core's environment on a hosted
install are an **accepted known risk**. Scoping credentials away from core's
process is no longer a precondition. The mitigations are the ones above: only
an agent owned by a root-org admin and holding `plugins.manage` can write a
plugin, every write is audited, and an owner can switch plugins off with
`PLATFORM_PLUGINS_DIR=off`.

Signing, a review flow, a marketplace and an upload page remain "eventually".
Turning the default on precludes none of them: the hook above (a check in the
loader between reading the source and compiling it) is unchanged, and an
unsigned plugin would be switched off there like any other failure.

### 11. Background spaces and bundled skills (task 01a246e2, 2026-12-05)

**The full-authority statement still holds, unchanged.** A runtime plugin
runs with core's full authority; the namespace check only stops
redefinition; `plugin_records` has no org scoping, and neither does
`skills`. Nothing in this section is a security boundary: the owner columns
below are bookkeeping for get-or-create, listing, precedence, display and
removal.

#### Background spaces

- **Kind.** `chat_spaces.kind` gains `background`: a space a plugin mints
  for its own work, usually one per item it handles.
- **Owner and key.** Two nullable columns, `owner` and `owner_key`
  (migration `20261205200000_add_owner_to_chat_spaces.exs`, additive, `up/0`
  only), with the partial unique index `chat_spaces_owner_key_index` on
  `(owner, owner_key) WHERE owner IS NOT NULL`. A background space must carry
  both (key 1 to 200 bytes); every other kind leaves both nil. A plugin's
  owner is `plugin:<folder name>`, so a later owner that is not a plugin
  needs no new column.
- **The boundary.** Owner-keyed storage lives in Chat:
  `Platform.Chat.OwnedSpaces` holds every query on `chat_spaces` and
  `chat_participants` for an owned space (get-or-create as one
  `INSERT ... ON CONFLICT DO NOTHING` then a read, keyset `list`, `archive`,
  `archive_all`, counts, the per-space system author). `Platform.Plugins.Spaces`
  is the plugin-facing API: it maps a plugin (folder name or a module under
  its namespace) to its owner string and delegates every read and write to
  `OwnedSpaces`, running no query of its own. It adds the agent helpers
  `add_agent/2`, `post/3`, `messages/2` and `subscribe/1` over Chat's
  existing functions. The authoring skill teaches `Platform.Plugins.Spaces`
  only.
- **Removal.** `plugin_unload` archives (never deletes) every live space the
  plugin owns, through `Platform.Plugins.Removal`, and returns
  `archived_spaces`. A failed load that ends a plugin Off archives nothing.
  `get_or_create` on an archived key revives the same space with its
  messages.
- **The one people-visible rule.** `Platform.Chat.PeopleVisible` is the
  single allow-list of conversation kinds a person's surfaces may show
  (`channel`, `dm`, `group`, plus the kinds people reach elsewhere:
  `execution`, `meeting`, `guest_meeting`, `system`). Any other kind,
  `background` today and any kind added later, is hidden. It governs the
  Chat sidebar (channels and conversations), the rail unread badge and Mark
  all read, per-row unread counts, the shell's subscribe set, Chat search
  (messages and canvases), the command palette, the mobile Recent widget,
  the app API's spaces, agents and people lists, notifications (chat mention
  inbox items, inbox chat-message rows, pushes), a person's org memory
  search, and briefings and digests. `Platform.Chat.chat_surface_kinds/0`
  and `rail_visible?/1` delegate to it. A link to a background space lands
  on a notice that names the plugin and opens it (or says the plugin is not
  available), never a chat view; a viewer who cannot use the plugin gets the
  missing-conversation behaviour, with the plugin's name withheld.
- **Agents.** An agent seated with `add_agent/2` hears every message
  (`attention_mode: "all"`; `background` sits beside `execution` in the
  dispatch and attention defaults). **Two agents seated in one background
  space cannot hand work to each other.** The attention router's background
  clause (`route_awake_no_mention/5`) routes plugin- and person-authored
  messages to every seated agent and drops agent-authored messages, so a
  reply never wakes another seated agent and two agents cannot loop.
  Plugins that need a chain must relay through their own code: read the
  first reply and post the next request.
- **Scope.** Core defines no agent role, no assignment and no results
  format. Which agent a plugin uses, what it asks and how the reply becomes
  data are the plugin's choice.
- **Not a boundary.** "Hidden" is a people-surface rule only. No filter was
  added to what an agent seated in a background space can read, and any code
  in core, any plugin included, can read or write any background space.

#### Bundled skills

- **Files.** A plugin ships `skills/*.md`, each opening with front matter
  (`name:` required, `description:` optional). `Platform.Plugins.BundledSkills`
  parses them after a successful load and syncs them in one transaction; a
  reload updates changed files and removes rows for files that are gone; a
  bad file is reported on the admin's Plugins row and never fails the load.
  `plugin_unload`, and a load that ends a plugin Off, remove the plugin's
  skills.
- **Owner column.** `skills.owner` (migration
  `20261205210000_add_owner_to_skills.exs`, additive, `up/0` only): NULL for
  the org's own skill, `plugin:<name>` for a bundled one, `core` for a seeded
  default nobody has edited.
- **Precedence: org > first-loaded plugin.** A plugin never overwrites a
  skill the org holds: the plugin's skill is skipped and reported, and the
  org's row is kept byte for byte. When two plugins ship the same name, the
  first one loaded keeps it. An org write onto a plugin's skill makes the row
  the org's.
- **The `core` refresh.** Seeded defaults used to be insert-only, so an
  install kept a skill's first body forever (section 9).
  `Platform.Skills.refresh_core_defaults/0` claims every seeded row nobody
  edited (`updated_at == inserted_at`) as `core` and rewrites a `core` row
  whose body differs from the code's; an edited row stays the org's. It runs
  from migration `20261205210000`, so the body of "Writing a runtime plugin"
  shipped with that migration (background spaces, agents, bundled skills,
  visual rule 6 and the Summaries worked example) reaches every install
  whose row was never edited. A later change to a seeded body needs a new
  migration that calls `refresh_core_defaults/0`.
- **Fixture.** The generic Summaries plugin
  (`apps/platform/test/fixtures/plugins/summaries/`) is the skill's worked
  example byte for byte (`skill_contract_test.exs` checks it, loads it and
  checks the skill names every public function of `Platform.Plugins.Spaces`).

### 12. Plugin tools (task 01a249a1, 2026-12-06)

**Decision.** A runtime plugin declares tools in code with the optional
callback `plugin_tools/0`. Agents reach them through ONE generic core tool,
`plugin_call`, and its code-mode forms, and only from inside that plugin's
background spaces. `Platform.Plugins.ToolCalls` (`describe/2`, `invoke/4`,
`subscribe/1`) is the one place a declared tool runs. The full-authority
statement (section 5) is unchanged: this section decides which AGENTS may
call a plugin's functions, not what those functions may do.

**Why not an MCP server per plugin.** A second connection per plugin would
need its own sign-in and its own permissions, a second authorization path
beside the one every core tool uses. Agent harnesses read the tool list once
when they connect, so a plugin loaded mid-session would be invisible until
every agent reconnected. And every plugin's tools would land in every agent's
list, whether or not the agent ever works for that plugin.

**Why not `mcp_tool_bundles/0`.** A runtime plugin's bundle is honoured
today: `Platform.Extensions.list/0` is the built-in modules plus the active
runtime plugins, and the tool surface lists every bundle a runtime's profile
holds. But such a bundle is listed for every runtime whose profile holds it,
all the time, in every space. That is the cost this design removes.

**The tool list grows by one.** `plugin_call` is one entry in the
`messaging` bundle however many plugins exist. No plugin's declared tool
names ever appear in `tools/list` or `burrow_run_describe`. Its permission
is `agents.manage_own`, NOT `chat.write`: a guest holds `chat.read` and
`chat.write`, so a `chat.write` tool reaches every guest-owned runtime, and
an external principal must never get `plugin_call`. Members and admins hold
`agents.manage_own`, and the default `space` and `federation` bundles already
translate it, so a default-profile agent needs no grant change. A side
effect: an admin who locks the Agents module also hides `plugin_call`.
`plugin_call`'s `execute/3` clause sits above the `plugin_*` clause that
sends the authoring tools to `Platform.Plugins.Tools` (which demands
`plugins.manage`); neither `ToolAuthorization` nor that gate changed. An
agent's call goes through `Platform.Federation.ToolCall.invoke/4` like every
core tool: the same authorization, argument gate and ledger.

**The seat rule.** An agent's call names a `space_id`. It must be a
background space whose owner is the plugin, and the agent must hold a seat
there (a participant row; leaving a space deletes the row). Anywhere else
the call is refused `not_in_plugin_space` with ONE identical message,
whether the space is missing, malformed, another plugin's, an ordinary
channel or one the agent does not sit in, so a refusal tells nothing about
which spaces exist. An archived space passes the seat step, so after an
unload the refusal is the next one, `plugin_off`. **Describe is scoped like
a call:** an unseated agent learns no tool name or shape.

**Which space.** Always explicit: `space_id` on `plugin_call`, and
`inputs.space_id` of the `burrow_run` for the code-mode forms
(`burrow.plugin.<name>.<tool>(args)` and `burrow.plugin_call({...})`). It is
never inferred, not from "the agent's only background space" and not from
the most recent message. The function learns which item it serves from
`ctx.owner_key`, the key of exactly that space. Code mode binds a
`burrow.plugin.<name>` node only for an active plugin with a live background
space that seats the runtime's agent, without changing the pinned prelude.

**The numbers.** Arguments at most 256 KB of JSON (`arguments_too_large`);
results at most 64 KB (`result_too_large`, after the function ran: core rolls
nothing back, so declared functions should be idempotent per item); a timeout
per tool of 100 ms to 30 s, default 10 s (`plugin_tool_timeout`); error text
capped at 2 KB and scrubbed. Arguments are validated against the declared
`input_schema` BEFORE the function runs; a mismatch is `invalid_arguments`
with `fields`, one `"<path>: <message>"` per problem, and the function is
never called. Declarations are read on every call, so a reload or unload
takes effect on the next call with no reconnect. A bad declaration refuses
the load ("Invalid tool declaration"), and the previous version keeps
running.

**Shared error wording.** `Platform.Plugins.SchemaErrors` formats JSON
Schema errors for both `Platform.Plugins.Store` and `ToolCalls`, so the two
read alike. A missing required property is now reported at its own path
(`#/<field>: Required property <field> was not present.`) instead of at the
object holding it (`#`); this changed the text of `Store`'s error for a
missing field too.

**Audit and ledger, never values.** Every `describe/2` and `invoke/4`, ok or
refused, writes exactly one `Platform.Audit.record/1` row
(`platform.plugins.tool_call`: plugin, tool, space, key, outcome, duration,
argument bytes and SHA-256, result bytes). An agent's call also writes its
`dispatch_tool_calls` ledger row through `ToolCall.invoke/4`. Neither stores
an argument or result value.

**The person path.** A plugin's own page calls the same function for a
person: `ToolCalls.invoke/4` with `%{kind: :person, user_id, owner_key}`.
Validation, bounds and audit are the same; there is no seat check (a person
is never seated, and the page has already applied its own `live_pages`
permission). This grants nothing a plugin cannot already do; the seat rule
governs agents only.

**Same name, different plugins.** Tool names are unique within a plugin
only. Calls are keyed by (plugin, tool), so two plugins may both declare
`save` and each call reaches its own plugin's function.

**ReplyPath.** `plugin_call` is not a posting tool, so a runtime whose
harness owns the reply path can make plugin calls from a script; the posting
set (`send_media`, `meeting_say`) and its predicate are unchanged. A declared
function that posts uses `Platform.Plugins.Spaces.post/3`, as the plugin's
own per-space system participant, never as the agent, so it cannot become a
second agent reply.

**The outcome event.** After every `invoke/4`, ToolCalls broadcasts
`{:plugin_tool_outcome, %{plugin, tool, space_id, owner_key, outcome,
fields, caller_kind}}` on `"plugin_tools:<name>"` (`subscribe/1`). When an
agent's call is refused the function never runs, so without this event a
plugin page would wait forever. It carries no values.

**Strangers' plugins stay possible.** Review and signing are unchanged by
this section: the section 10 trust tier is where a gate on which plugins may
declare tools, or which agents a plugin may seat, would hook in.

**Examples.** The generic fixtures `tool_alpha` and `tool_beta` (both
declare `save`) and `tool_invalid`; the Summaries and Practice worked
examples save through declared tools; `examples/plugins/briefs` shows the
whole loop (ask, research in a background space, save through `save_brief`,
render, and a person's edit through the same tool).

### 13. Plugin kit (task 01a24f2c, 2026-12-07)

A plugin used to have no supported way to draw agent-written text or a
canvas the way core does, so each one built a lookalike. The plugin kit is
the one named front door for that: core's own blocks, for a plugin's page.

**Module and placement.** `Platform.Plugins.Kit` (`lib/platform/plugins/kit.ex`)
sits beside `Platform.Plugins.Store` and `Platform.Plugins.Spaces`. Its canvas
block is a nested LiveView, `Platform.Plugins.Kit.CanvasLive`
(`lib/platform/plugins/kit/canvas_live.ex`). Both live under
`lib/platform/plugins/` on purpose. Core's main stylesheet is built by
Tailwind from the paths `assets/css/app.css` names with `@source`
(`lib/platform_web`, the canvas kinds, one access component, and
`assets/css` and `assets/js`). Nothing written under `lib/platform/plugins/`,
whether classes or words, can reach that build and change the stylesheet's
digest. This is a deliberate exception, from the architecture review: a
`Phoenix.Component` and a LiveView outside `lib/platform_web/`, and a
`lib/platform` module that depends on `PlatformWeb.Chat.CanvasRenderer`.
What does not render stays callable without `PlatformWeb`: the fetch seam
and `Kit.component_label/1`. `test/platform_web/plugin_kit_isolation_test.exs`
pins the placement: no `@source` may cover the kit's source file.

**Components and attributes.**

- `markdown/1`: `text` (required, string or nil), `density` (`:compact`
  default, or `:reading`), `heading_level` (1 to 5, default 1), `class`,
  `id`.
  - It renders through `ContentRenderer.render_message/2`, the chat
    pipeline, with a new `headings: :keep` option. Chat caps every heading
    at `h3`, so without the option an agent's `#` would arrive as `h3`.
    Chat's default (`:chat`) is unchanged.
  - Blank text renders no element.
  - Every heading tag, opening and closing, moves down by `heading_level`,
    capped at `h6`. Escaped text inside code is never touched.
  - Each table is wrapped in a focusable `.pk-scroll` region, and each
    `pre` is focusable and labelled.
  - `:compact` carries core's chat wrapper classes exactly as the canvas
    markdown kind renders them. `:reading` is styled only by the kit
    stylesheet: base size, full ink, line height 1.6, `max-width: 68ch`.
- `canvas/1`: `socket`, `id`, `canvas_id`, `user_id` (all required),
  `min_height` (default 240), `class`. It `live_render`s `CanvasLive` as
  `pk-canvas-<id>`. The states follow design canvas 01a24f33:
  - C1: `Loading canvas…`. The disconnected render reads nothing.
  - C1b: `Still loading.` with a `Try again` link to the current page. The
    kit stylesheet reveals it after 10 s, so it shows with no socket and no
    script.
  - C2: core's renderer, with action and form events as logged read-only
    no-ops, and no click-to-open.
  - C3: subscribed, so `canvas_updated` and `canvas_patched` re-assign in
    place.
  - C4: `This canvas isn't available.` for a missing canvas and a denied one
    alike.
  - C4b: `Couldn't load this canvas.` with a `Try again` button.
  - The read is audited only on the first connected mount (`_mounts` 0).
  - `:plugin_kit_canvas_fetch` is a test seam.
  - The second copy of the read-only `canvas_action_click` and
    `canvas_form_submit` heads (the first is
    `PlatformWeb.Tasks.SteeringComponent`) is noted: a third copy should
    pull them into one helper.

**The plugin-only stylesheet, and why `/admin` stays byte-identical.**

- The kit stylesheet is `priv/plugin_kit/kit.css`, embedded at compile time
  (`Kit.stylesheet/0`, `Kit.stylesheet_version/0`, the first 12 hex
  characters of its sha256).
- It is served at `GET /plugin-kit/kit.css` by
  `PlatformWeb.PluginAssetController.kit_css/2`, with the same rules as a
  plugin's files:
  - `:require_auth`;
  - 404 for an external user;
  - `no-cache` with an ETag;
  - 304 on a match;
  - `nosniff`.
- `ExtensionPageLive` links it only when a plugin owns the page, ahead of
  the plugin's own `plugin.css`.
- Every kit rule is scoped under `.pk-markdown` or `.pk-canvas` and uses
  only core's CSS custom properties.
- Anything added to app.css would change its digest, and with it the
  `<link>` tag on every page. The kit adds nothing there. Measured
  (section "Measured (stage 1)"): the built app.css sha256 is identical on
  main 0b6a5a7f and on the branch:
  - unminified `b466f40158eeff8a048c599d72971742c964957f5b60dd830819211e7104f866`;
  - minified `f1f7bd25cd539ee8a4f1971b23c3b82166fb05872a99f6b645d4781c1a36119e`.
- Stage 2's branch measured the same pair.
- `plugin_kit_isolation_test.exs` pins the rest: `/admin` and a page with no
  plugin carry no kit link, no `pk-` class and no `pk-canvas`.

**Browser helpers and C5.** Neither was built. Every kit block is
core-rendered and carries core's own hooks from `app.js`. Both hooks that
could have failed inside a plugin page attach there: CodeBlock (stage 1) and
MermaidDiagram (stage 2). So nothing is exported to plugin scripts, and the
`Read-only here.` state has no cause to show. If a hook ever fails inside a
plugin page, the fix belongs in core (the hook or the markup). If a plugin
script itself must drive a kit block, the place for a helper is the existing
`PluginHook` import path.

**C6 deviation.** On `:off`, ExtensionPageLive stops rendering the whole
nested plugin view, so a kit block disappears with it rather than freezing.

**Compact ink: premise found false.** The design canvas says `compact` is
core's chat wrapper at 80% ink. On main, chat (`chat_message.ex`) and the
canvas markdown kind both use full `text-base-content`. `compact` matches
main, so it is full ink, and the 80% opacity exception is not needed.
Measured: both densities compute the same `color` in light and in dark.

**Who uses it.** Briefs draws its summary with
`<Platform.Plugins.Kit.markdown density={:reading} heading_level={2}>`, under
its provenance stamp. Both seeded skills teach the kit:

- "Writing a runtime plugin" has a `## Kit components` section, with every
  attribute, its default and an example per component. The six usage lines
  come from the design. Rule zero gains its clause: plugin CSS never reaches
  inside a kit block.
- "Turning a prototype into a plugin" turns a prototype's mocked AI text
  into the kit markdown block in `reading`.

Migration `20261207120000` refreshes both skills.
`test/platform/plugins/kit_contract_test.exs` loads every kit example
through the real loader, and checks that the section names every component
and attribute, and no attribute a component lacks.

#### Measured (stage 1, 2026-12-07)

Measured on a dev server running the branch with `PLATFORM_PLUGINS_DIR`
holding a copy of `kit_probe`, in headless Chrome, signed in as an org
member, at `/m/kit_probe`.

- CodeBlock hook inside the nested plugin page: **mounted**. On both kit
  blocks the wrapper `[phx-hook=CodeBlock]` carries `data-enhanced="true"`.
  Its `.code-block-header` is present, with the language label `elixir` and
  a `.copy-btn`. The `pre` keeps `tabindex="0"`.
- Sideways scroll at 360px: `document.documentElement.scrollWidth -
  clientWidth` = **0**. `body` = 0. Every ancestor of the block up to the
  shell root reads 0. The wide content scrolls inside itself: reading table
  region 242px, reading `pre` 860px, compact table region 113px, compact
  `pre` 696px.
- Reading column at 1280px: computed `max-width` 665.669px (68ch at 16px),
  rendered width **665.66px**, from a parent 1028px wide. A run of 100 `0`
  glyphs in the block measures 9.685px each, so 68.73 of them fit.
  `font-size` 16px, `line-height` 25.6px (1.6).
- At 360px the reading block is 328px wide, so the 68ch cap is not reached.
- `<script>` in the agent text: no `script` element in the page, and
  `window.kitProbeScriptRan` stays unset. The page has one `h1` (the
  plugin's). The agent's headings render `h2` to `h6`, and `######` stays
  `h6`.
- Built `app.css` (Tailwind, as `assets.build` and `assets.deploy` run it),
  sha256 on main 0b6a5a7f and on the branch:
  - unminified: `b466f40158eeff8a048c599d72971742c964957f5b60dd830819211e7104f866`
    on both (790585 bytes);
  - minified: `f1f7bd25cd539ee8a4f1971b23c3b82166fb05872a99f6b645d4781c1a36119e`
    on both (676439 bytes).

#### Measured (stage 2, 2026-12-07)

`Kit.canvas/1` nests `Platform.Plugins.Kit.CanvasLive` inside the plugin's
nested page, so the view chain is ExtensionPageLive > plugin page > kit
canvas view. Measured on the same kind of dev server and headless Chrome,
with `kit_probe` showing three canvases: one the member can read (markdown
and a table), one in a space they are not in, and one holding a `mermaid`
node.

- MermaidDiagram inside the doubly nested view: **draws**. The hook element
  holds an `svg` 442.875 x 70px with 3 `g.node` groups, and the loading
  spinner is gone.
- An edit from a second writer (three `Canvas.Server.apply_patches/3`
  calls, revision 7 to 10, while the page was open with the block mid
  viewport):
  - the text updated in place, and the `.pk-canvas` element is the same DOM
    node before and after;
  - the page's scroll container `scrollTop` stayed at 994;
  - the block's viewport top stayed at 280.30px, and `window.scrollY` stayed
    at 0;
  - no visible `role=alert` element appeared.
- C1b with the socket blocked: `.pk-still` is `visibility: hidden` at about
  2 to 3 s after load and `visible` at 11 s. The three blocks carry
  `aria-busy="true"`, and the line reads `Still loading. Try again`.
  `Network.setBlockedURLs` on `*/live/websocket*` did not stop the socket in
  this Chrome (it still connected). The run therefore also replaced
  `window.WebSocket` before any page script with one that never opens, and
  blocked `*/live/longpoll*`.
- C5 (`Read-only here.`) is not built, because no core hook failed.
  CodeBlock (stage 1) and MermaidDiagram both attach inside a plugin page.
- No browser-side helpers are exported to plugin scripts, because no
  measurement showed a need.
- C6 deviation from the canvas: on `:off`, ExtensionPageLive stops
  rendering the whole nested plugin view. The block disappears with the view
  rather than freezing.

Premise corrections found while building stage 2:

- `CanvasAccess.fetch_for_viewer/3` does NOT answer `:not_found` for a
  denied canvas. It answers `{:error, :forbidden}` (`resolve_grant/3`),
  and `:not_found` only for a missing or soft-deleted one. The block maps
  both to the same C4 markup. The test pins that the two are byte-identical.
- LiveView renders a nested view's container with `display: contents`. A
  class on the container would style nothing, so `class` lands on the
  block's `.pk-canvas` element instead.
- A plugin page taller than the viewport does not scroll on main. The
  shell's `main` is `overflow: hidden`, and the ExtensionPageLive host is
  not a scroll container. A mouse wheel over `kit_probe` moved nothing: the
  compact section stayed at top 832px in an 800px viewport. `kit_probe`
  scrolls itself (`position: absolute; inset: 0; overflow-y: auto` on its
  root). The same limit applies to any plugin page, Briefs included, and is
  left for a follow-up.
  **Fixed 2026-12-07 (task 01a24fcc):** a runtime plugin's page now scrolls
  in the ExtensionPageLive host, which carries `overflow-y-auto
  overflow-x-hidden overscroll-contain clears-tab-bar` on plugin pages only.
  A plugin needs no scrolling root of its own. A plugin that still has one
  (`kit_probe`) does not double-scroll: the host's scrollHeight equals its
  clientHeight and only the plugin's root moves. Compiled extension pages
  keep the host class `flex h-full min-h-0 flex-col` byte for byte.
- The `:audit` flag uses LiveView's `_mounts` connect param. Each view sends
  its own join count, nested views included. LiveViewTest always joins with
  `_mounts` 0, so the reconnect case is tested against `mount/3` directly.

#### How a kit change reaches plugins

The kit is deliberately NOT under section 9's deprecation window. The
sponsor's stated premise is that updating a plugin when a component changes
is cheap: the install's own agents write and fix its plugins.

A component that changes shape does not stop a caller compiling. An
undefined kit function, or an unknown or missing attribute, is only a
compiler warning. So `Platform.Plugins.Loader.Checks.compile/1` (stage 3)
reads every diagnostic for one that names `Platform.Plugins.Kit`:

- it reads errors, compile-time warnings and runtime (verification)
  warnings;
- an undefined remote function arrives as a runtime warning.

When one does, the plugin is switched off. The reason names the component
in words:

- `Uses the markdown block, which changed in this update.`
- `Uses the canvas block, which changed in this update.`
- `Uses a kit component that changed in this update.`, when the diagnostic
  names a kit function with no words, such as one that no longer exists.

The words come from `Kit.component_label/1`. The matching diagnostics, with
paths relative to the plugin folder, stay in the expandable error text on
Admin > Plugins. Warnings that do not name the kit change nothing: such a
plugin loads On, as before.

The fix is the agents': update the call to the shape in the refreshed skill,
and load again. A fixed plugin returns to On with no extra badge (K2,
today's behaviour). Fixtures `kit_stale_attr`, `kit_no_text`, `kit_gone` and
`warns_only` and `test/platform/plugins/kit_change_test.exs` cover it.

#### How a missing core call reaches plugins (task 01a25096)

The same gap exists outside the kit. A plugin that calls a core function or
component this version of core does not have (`Platform.*` or
`PlatformWeb.*`, say one removed in an update) still compiles: the undefined
remote function is only a runtime (verification) warning. Before this check
such a plugin loaded On and crashed the first time the call ran.

`Platform.Plugins.Loader.Checks.core_change/1` runs after the kit check. A
plugin whose compile warns that a core function or component is undefined is
switched off with:

- `Calls Platform.Something.gone/1, which this version of core does not have.`
  for one distinct call;
- `Calls Platform.Something.gone/1 and N more core functions this version of
  core does not have.` for more, naming the first by file, then line.

The reason names the exact call (`Module.fun/arity`, never a file path):
there are no words for an arbitrary core function, and the agent that
maintains the plugin needs the call to replace. Every matching diagnostic,
with paths relative to the plugin folder, is in the error text.

The match rule: a diagnostic whose message STARTS with
`<Module>.<fun>/<arity> is undefined` (`is undefined or private`, or `is
undefined (module ... is not available ...)`) where the module is
`Platform` or `PlatformWeb` or under them. Not matched:

- the plugin's own modules (`Plugins.*`; the namespace check keeps a
  plugin's modules out of `Platform`), stdlib or dependency calls (`Enum.*`,
  `Phoenix.*`). These still crash only when used;
- deprecations, and unused variable, import or alias warnings;
- behaviour-callback warnings that only mention `Platform.Extension`
  mid-sentence. The start anchor is what keeps these out;
- `Platform.Plugins.Kit` and its submodules, which stay with the kit check,
  so a kit change keeps its kit reason.

A compile error keeps the reason `Failed to compile`; any missing core calls
follow the errors in the text, since the error is the first thing to fix.

Off, not On with a flag: the page would crash when opened, and Off is how
the kit check already reports the same class of failure, so Admin > Plugins
and `plugin_list` / `plugin_load` carry the reason and the text with no new
status, UI or tool change. The plugin goes through the loader's existing
failure path: a first load is purged and recorded Off; a failed reload over
a running version keeps that version running with `last_error` set, so an
agent iterating on a plugin never takes a working one down.

The fix is the agents': replace the call with what core has now and load
again. Fixtures `core_gone` and `own_missing` and
`test/platform/plugins/core_change_test.exs` cover it.

#### Plugin pages scroll in the host (2026-12-07, task 01a24fcc)

The limit found in stage 2 is fixed. The shell's `main` stays
`overflow-hidden` and no core page changed. The ExtensionPageLive host is the
page root for every plugin, so for a runtime plugin it is the scroller, as
every core page root is: `overflow-y-auto overflow-x-hidden
overscroll-contain clears-tab-bar`. It is never `relative`, so a plugin root
positioned absolutely keeps `main` as its containing block. The class is an
inline if/else rather than a class list: a list renders a trailing space for
pages that are not a plugin's, which would change compiled extension pages.

Measured in headless Chrome with real mouse-wheel events (deltaY 600):

- `/m/tall_page` (fixture `tall_page`: 150 plain rows, no scroll styling).
  At 1280x800 the host is 3648/800 (scrollHeight/clientHeight). Its
  scrollTop goes 600, 1200, 1800, 2400, 2848, and `#tall-page-end` ends at
  776/800. At 375x812 the host is 3732/768 (`clears-tab-bar` adds 84px)
  and its scrollTop reaches 2964. `#tall-page-end` ends with its bottom at
  728, above the tab bar's top at 736. The sidebar, the phone top bar and
  the tab bar do not move, and main's scrollTop stays 0. Sideways overflow
  is 0 for the document, the body and the host, and a horizontal wheel moves
  nothing. `#tall-page-wide` scrolls inside itself (2000 > 375). On main
  d513a1dd the same wheels leave the host's scrollTop at 0, with
  `#tall-page-end` at 3624/3648 (desktop) and 3668/3692 (375px).
- `/m/kit_probe` (a root that scrolls itself). The host is 800/800 at
  desktop and 768/768 at 375px, and its scrollTop stays 0. Only
  `#kit-probe-root` moves (to 490 and 976).
- Briefs, with 12 briefs. At desktop the host is 6819/800 and scrolls to
  6019, and the last brief ends at 768 of 800. At 375px it is 8726/768 and
  scrolls to 7958, and the last brief ends at 696, above the tab bar.
- Byte-identical. The compiled app CSS has the same sha256 on main and on
  the branch, both plain and with `--minify`, because every utility the
  host adds was already in the stylesheet. `/admin`, `/more` and
  `/m/fixture` (a compiled, non-plugin extension page) match after
  normalisation, from servers with plugins loaded and with an empty plugins
  folder. Normalisation covers csrf tokens, LiveView session and static
  values and ids, asset digests, plugin load stamps and dev-only HEEx
  annotations.

### 14. Plugin API version

Task 01a25b38 (2026-12-11/12). Code: `Platform.Plugins.Api`,
`Platform.Plugins.Loader.Checks.check_api/2`, the optional
`plugin_api/0` callback of `Platform.Extension`.

Decided:

- The plugin API carries ONE integer, `Platform.Plugins.Api.current/0`
  (1 as of this task, including scheduled jobs and the inbox publish API).
  A plugin declares the version it was written for with `plugin_api/0`; a
  plugin that omits it is treated as written for 1, so every plugin that
  loaded before the callback existed keeps loading.
- The check is one comparison at load, keyed on the declared number alone,
  never on who wrote the plugin or how it arrived:
  - declared above current: the plugin stays off with
    `Needs plugin API N; this install has M.`;
  - declared below current, and a version note between the two removes a
    callback the plugin implements or a core function it calls (read from its
    compiled modules' imports): off with
    `Off since the update to <version>: <what breaks>`;
  - a deprecated use only adds an `:api_warnings` line to the plugin's status
    (`Uses <thing>, which the next plugin API removes.`), shown on
    Admin > Plugins.
- `Platform.Plugins.Api.notes/0` lists, per version, what was removed and
  deprecated and one plain-words `what_breaks` line for an agent and an
  owner ("the inbox call changed"), never a signature. Version 1 has none.
- A missing core call after a core update also names the update
  (`Off since the update to <version>: Calls <Module.fun/arity>, ...`) when
  the plugin's last good load ran on a different core build.
- A core update always goes ahead: nothing here can block boot, an update or a
  migration on a plugin. A plugin that no longer fits is switched off with a
  one-line reason, under the failure rule.

Not built, and why: no warning before a pending update applies (canvas
V1/V1b). The host updater reports only image digests, so core cannot read the
next release's plugin API before it applies; the Off reason after the update
is the owner's signal. Semver ranges and per-callback manifests were not
chosen: one integer is one comparison and works unchanged wherever a plugin
comes from, and the notes carry the per-change detail.

Must not be ruled out: headquarters-to-location push, plugins declaring the
API version they require, and a future marketplace. Because the check keys on
the declared integer and not on authorship, a plugin pushed from headquarters,
or taken from a marketplace, is checked exactly like one written on the
install; a plugin that needs a newer API than a location has stays off with a
reason a later "not installed yet" state can reuse.

### 15. Scheduled jobs

Task 01a25b38 (2026-12-11/12). Code: `Platform.Plugins.Jobs`,
`Platform.Plugins.Jobs.Ticker`, the optional `jobs/0` callback, table
`plugin_job_runs`.

Decided:

- A plugin declares jobs with `jobs/0`: a name, a 5-field cron schedule read
  in the install's timezone, a plain-words label for the owner (the cron
  string is never shown), a function, and a timeout (default 5 minutes, at
  most 30). A bad declaration refuses the load with
  `Invalid job declaration: <job>: <why>`.
- Each scheduled time runs ONCE per install. A ticker on every node finds a
  job's latest due time from the database and claims it with an insert that
  does nothing on conflict (unique on plugin, job and scheduled time); only
  the node whose insert wins runs it. No leader election, no node-local
  clock, and no new dependency (no Oban, no Quantum): one table and one ticker
  are enough.
- The schedule survives a restart because it is read from the database. After
  a restart only the most recent missed time runs, once, marked late; older
  missed times are neither run nor written.
- While a plugin is off its times are not run and not replayed; Admin >
  Plugins shows `Missed N runs while <Plugin> was off` until the next run.
- A run that fails, raises, exits or passes its timeout is recorded and shown
  to the owner on the plugin's row (and counted in the `/admin` notice); it
  never switches the plugin off and never reaches the node. No retry within a
  time: the next try is the next scheduled time. A run whose node died is
  timed out by any node after its timeout plus a minute. The latest 50 runs
  per job are kept.
- Runs happen under a task supervisor of their own, `:brutal_kill` on
  shutdown, so a job never holds up a shutdown, an update or a migration.

Not built, and why: durable events (a later part of the same ticket) and a
"Run now" button. Events will claim through the same table rather than add a
second runner; a rerun button only helps transient faults and the row cannot
tell which.

Must not be ruled out: headquarters-to-location push, plugins declaring the
API version they require, and a future marketplace. Jobs are part of plugin
API 1 and are declared by the plugin itself, so a plugin from any source
schedules work the same way, and nothing assumes a person installed it.

### 16. Publishing to the inbox

Task 01a25b38 (2026-12-11/12). Code: `Platform.Plugins.Inbox`,
`Platform.Inbox.push_kinds/0`, `PlatformWeb.Components.PluginSourceTag`.

Decided:

- A plugin publishes only through `Platform.Plugins.Inbox`: `publish/2`,
  `update/4`, `dismiss/4` and `delete/4`, by a string key the plugin chooses.
  It passes its own extension module; core resolves the plugin's registered
  name from the plugins that are on and refuses anything else. Plugins never
  subscribe to core's internal PubSub topics.
- Only kinds the plugin's own `inbox_kinds/0` declares; core stamps their
  `source_type` as `"plugin:<name>"`, so an item still names its plugin after
  the plugin goes off. The row's `source_id` stays a UUID: core derives a
  UUIDv5 from the plugin, kind and key. The 255-character title cap stays: a
  longer title is cut by core, not refused.
- Recipients: a person, a list of people, or an Access role's current holders
  in the install's root org (one row each; someone who gains the role later
  does not get it). External users never receive a plugin's item; agents are
  not recipients; at most 500 per call.
- Push is per kind and opt-in (`push: true`), titled with the plugin's name.
  Mobile's approvals stay core's own list.
- Every item a plugin puts in front of a person carries the source tag,
  drawn by core from the registered name; the plugin cannot set, restyle or
  hide it. Publishing is refused while the plugin's display name is over 24
  characters or matches a core surface's name or the install's own name, so
  the tag cannot pose as core. That is checked at publish, not at load, so no
  plugin already on an install is switched off by it.
- When a plugin is switched off its items stay, readable, with
  `<Plugin> is off, so this can't be acted on.`

Not built, and why: actions on items and agent recipients. An action is the
plugin's code acting with core's full authority in a member's name, and
Mobile's approval actions cannot act on it; it needs its own decision.
Per-user plugin permissions (and so the Access panel) and Goals or Social on
the plugin API are later parts of the ticket.

Must not be ruled out: headquarters-to-location push, plugins declaring the
API version they require, and a future marketplace. Fan-out resolves a role
in the root org today; a later `{:role, key, org_id}` for an item pushed from
headquarters to one location stays possible. The source tag and the
reserved-name rule are what let a member tell a stranger's plugin from core.

### Limits of stages 1 to 4

- Each node loads plugins on its own at boot. Since task 01a243c5 stage 2,
  `plugin_load` and `plugin_unload` act on the answering node, then ask every
  connected node over `:erpc` (`Platform.Plugins.Cluster`, per-node timeout
  `:plugins_peer_timeout_ms`, default 30 s) and report one outcome per node:
  on, off (a failed load keeps a running previous version), unchanged (same
  folder fingerprint as that node's last successful load), skipped (no files
  there, or plugins off there) or unreachable. A node without the files
  keeps its state and records nothing. The `"plugins"` broadcast reaches
  every node through PubSub, so an open page on a peer shows its notice
  before that node's own loader has acted, while it still serves the
  previous version. `Platform.Plugins.reload/1` and the boot loader still
  act on one node only.
- (task 01a243c5 follow-up) Only nodes connected at the time of the call are
  asked or listed (`Node.list/0`); there is no persistent peer registry. A
  node that left the cluster cleanly (for example a stopped node) is omitted
  from `nodes` and `peers` and is not reported at all, so a missing node has
  not acted; the tool limitations say so. A frozen or partitioned node is
  still in `Node.list/0` until net_tick drops it, so it is reported
  unreachable after the per-node timeout. A node that was away catches up at
  its next boot by loading every plugin folder it has: that includes a
  plugin unloaded while it was away, because unload leaves the files in
  place. Who last changed a plugin is stored by the answering node and given
  to every connected peer's in-memory status
  (`Platform.Plugins.Cluster.mark_changed_on_peers/3`), then announced once
  as `{:plugin_changed, name, :changed_by}` so open admin pages re-read it.
  The peers' marks and the announcement run in a supervised task after the
  tool has replied, and skip a peer the same call found unreachable, so a
  frozen node costs a call one per-node timeout.
- A plugin whose processes crash past their restart limit stops quietly. Its
  temporary supervisor is not restarted and its status stays "on". Since
  stage 3, the admin page adds "Its background processes have stopped." for
  such a plugin, but only on the node that serves the page.
- (Stage 2) Because each node loads on its own, each node also runs the
  on-load upgrade. The rows are locked (`FOR UPDATE`) inside each
  collection's transaction, so two nodes upgrading at once serialise, and the
  second finds nothing left below the version. A node still on the older
  plugin version then sees the upgraded records as newer and refuses them
  until it reloads too.
- (Stage 2) The on-load upgrade reads a collection's stale records into
  memory in one transaction. A very large collection makes the load slow;
  batching is a later change if a plugin needs it.
- (Stage 3) A plugin's rail entry borrows a core permission (`inbox.read`),
  so a module lock on the Inbox module also hides the plugin. A plugin of its
  own permission needs a grant, and that takes a migration or an admin.
- (Stage 3) The plugin stylesheet is a `<link>` inside the LiveView body,
  so it loads after first paint and can show a brief unstyled flash.
- (Stage 3) When a plugin goes off under an open page, the nested view is
  removed, so its values do not stay on screen (canvas G12 left this to the
  plan). The command palette shows a plugin's row with the heroicon
  fallback, not its SVG.
- (Stage 3, seen on the evidence rig; narrowed in stage 4) The loader's
  path relativizing was a plain text replace of `<plugins_dir>/`, so a
  root-level `/plugins` mangled core's own frame paths
  (`lib/platform/plugins/store.ex`). Since stage 4 a path is replaced only
  where no path character (`[A-Za-z0-9_./-]`) precedes it, so core's
  frames survive. A plugins directory path that core's frame paths also
  START with would still be stripped from them.
- (Stage 4; per-node since task 01a243c5 stage 2) A write lands on the
  answering node's volume only; `plugin_write_file` reports for every other
  node whether it sees the file (present, differs, absent, plugins off,
  unreachable). A load or unload reaches every connected node (see the first
  bullet). On a node-local, unshared plugins folder the other nodes report
  `absent` and skip the load: their files still have to be copied there.
- (Stage 4) Seeded skills are insert-only, so an install that already has
  "Writing a runtime plugin" keeps its old body when the skill changes
  (§ 9). Task 01a243c5 stage 2 changed the skill's "Load and unload reach
  only the core node that answers the call" to the per-node behaviour;
  existing installs keep the old sentence. There is no migration.
- (Stage 3) The ETag reads mtime at one-second resolution. An edit that
  keeps the same size within the same second keeps the same ETag, until a
  reload changes the `?v=` on every URL core builds.

### Limits found in stage 5

- A runtime plugin's page has no URL of its own below `/m/<prefix>` and a
  nested LiveView gets no `handle_params/3`, so Sheets keeps the open
  sheet in the query (`?sheet=<id>`, set by its script with
  `history.replaceState`) and reads it from the forwarded `"query"` on
  mount.
- Attributes a plugin's script sets on server-rendered elements are
  reset by the next LiveView patch of that element, and a focused element
  whose `tabindex` is removed loses focus. A plugin keeps script-owned
  state on `phx-update="ignore"` elements, renders `tabindex="-1"` on
  what it focuses, and repaints the rest in `updated`; the seeded skill
  says so since stage 5. `PluginHook`'s own `data-plugin-js` was cleared
  the same way (measured on the evidence rig: "loaded" became absent after
  the first commit's patch), so since stage 5 the hook puts it back on
  every `updated` and `reconnected`.
- `PluginHook` binds `this` to the LiveView hook context, so helper
  methods defined beside a plugin's `mounted` are not reachable through
  `this`; the skill now says to copy them on in `mounted`.
- A record of a newer version is listed with no body, so a plugin cannot
  show its name: Sheets lists such a sheet as "Name unavailable".
- The stage 5 `plugin_dir` run loads the plugin node-wide for the rest of
  that `mix test` process; run it on its own, not beside the other plugin
  tests, which expect only their fixtures.

### Limits found in stage 6

- A deep link to `/m/<prefix>` while that plugin is off answers core's
  plain "Not Found", like any unclaimed prefix. Core has no styled 404 page
  to reuse, and once a plugin is off its module is purged, so the host no
  longer knows which plugin claimed the prefix or its title. An open page
  still shows "`<Title>` is unavailable right now." when its plugin goes off.
- The seeded skill gained the store's return shapes, the rail `cluster`
  values, where core checks a page's permission, and `phx-disable-with`.
  Seeded skills are insert-only (§ 9), so an install that already has the
  skill keeps the old body: check the new text on a fresh database.

## The strongest claim, and what would falsify it

**Claim:** a broken plugin cannot stop core from booting or from serving.
Whatever is in the plugins directory, `Platform.Plugins.Loader.init/1` returns
`{:ok, _}`, the built-in modules and the other plugins stay listed, and the
broken plugin is off with its error text.

**Falsifying measurement:** put a plugin in the directory that fails at each
step (a syntax error, a compile error, a raising compiler, a core tool name, a
raising `children/0`, a core module name, an invalid directory name), plus a
missing directory and a file in its place. Then boot. Any raise out of
`init/1`, any built-in module missing from `Platform.Extensions.list/0`, any
other plugin switched off, or any change to the bytecode of a core module the
plugin named falsifies the claim. `apps/platform/test/platform/plugins/loader_test.exs`
runs each of these. On the image, the task's end-to-end check does the same
by deleting an `end` from a plugin file and restarting the container.
`/health` must answer, and every core page must load.
