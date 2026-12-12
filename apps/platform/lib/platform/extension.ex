defmodule Platform.Extension do
  @moduledoc """
  The contract a build-time module implements so core can load it without
  naming it (ADR 0055, task 01a0ee08).

  A module ships one implementation of this behaviour and is listed in app
  env:

      config :platform, :extensions, [SomeModule.Extension]

  Core never sets that key; an unset key means no modules. Core reads it only
  through `Platform.Extensions`, per call.

  ## Required callbacks

  Each returns data, and an empty list (or `nil` for `migrations_path/0`) is
  a valid answer. A module whose own processes are not running must still
  answer every callback without raising: at boot the Endpoint can accept a
  runtime socket before a module's supervision tree is up, and at shutdown a
  runtime channel can terminate after it is gone
  (`0055-extension-contract-and-build-time-modules.md § 3. Supervision is the module's own`).

  ## Optional callbacks with no reader yet

  `telemetry_handlers/0` is declared so a module may implement it, but NO
  reader exists in core for it yet. Implementing it has no effect until its
  first consumer builds the reader, with a fixture as its positive control.
  This is a deliberate deferral (ADR 0055, "Optional callbacks, deferred to
  their first consumer"), not an omission. `rail_items/0` is optional and
  DOES have a reader (`PlatformWeb.Components.IconRail`).

  ## roles/0, responsibility_providers/0 and prompt_templates/0 have readers

  Together they let a module contribute an agent role (task 01a22de1
  stage 4). With the module registered, its role is in
  `Platform.Roles.Role.valid_keys/0` and the role list, it can be assigned,
  and its responsibilities register and fire. With the module removed, none
  of that exists, although its rows stay in the database.

    * `roles/0` — `[%{key, name, description, icon, responsibilities}]`.
      `responsibilities` is the role's bundle of responsibility keys.
      `Platform.Roles.ExtensionSync.sync/0` inserts the role row and its
      bundle at boot (insert-if-missing, never deletes).
    * `responsibility_providers/0` — `[%{feature, provider, handlers}]`.
      `handlers` are `Platform.Responsibilities.Provider` modules whose
      `register/0` rows the Registry upserts at boot, stamped
      `metadata["contributed_by"] = inspect(extension)`. `provider` is the
      feature's dispatch shim, resolved by
      `Platform.Responsibilities.Providers.feature_provider/1` after the
      override seam and before core's compiled map.
    * `prompt_templates/0` — descriptors in the shape of
      `Platform.Orchestration.PromptTemplates.default_templates/0`.
      `ExtensionSync.sync/0` inserts each one whose slug has no row.

  The Router skips any responsibility whose `contributed_by` names a module
  that is no longer registered. `contributed_by` is the extension module's
  name, so the Registry re-stamps a row by its responsibility key at every
  boot: renaming the module re-stamps its rows on the next boot, and until
  that boot the rows do not fire. `Platform.Extensions.validate/0` refuses a
  role key, feature or prompt slug that core or another extension already
  owns.

  `permissions/0` is optional and DOES have a reader:
  `Platform.Extensions.permissions/0`, which `Platform.Access.Registry` merges
  after core's own declarations (task `01a1386d-cb5c`). A module that omits it
  contributes no permission, rail requirement or bundle mapping.

  `inbox_kinds/0` is optional and DOES have a reader
  (`Platform.Extensions.inbox_kinds/0`, read per call by `Platform.Inbox.Item`,
  `Platform.Inbox` and `PlatformWeb.Components.InboxItem`).

  ## briefing_sections/0 has a reader

  Each section has a unique lowercase path-segment key. Core calls prepare
  once per internal reader per delivery run, after the insights pass; it
  records membership on the extension's own tables, returns the new item
  count, and must be idempotent for the same reader and date. Summary is a
  pure read on every view; nil or total zero omits the section entirely.
  Core mounts its Phoenix.LiveComponent with id, user_id, date, today and
  refresh. The component owns its heading and targeted events. It receives
  only a user id and must re-read and authorise every read and write itself,
  as with live_pages/0. After writing it calls
  Platform.Memory.Insights.BriefingSections.changed/2.

  ## claims_space_goal?/1 has a reader

  A module that drives the goal of a chat space answers `true` for that
  space's id, and core's own goal heartbeat then does not fire for it. Core
  does not learn which module claimed the space, or why. The module must
  answer without raising when its own processes are not running. Its reader
  is `Platform.Extensions.space_goal_claimed?/1`, which counts only an exact
  `true` and treats a raise as `false`, so a broken module leaves core's
  behaviour as it is with no module at all.

  ## routes/0 has a reader: runtime dispatch under /api/ext

  `routes/0` returns `[%{prefix: String.t(), plug: module(), opts: term()}]`,
  `prefix` being ONE lowercase path segment. Its reader is runtime dispatch
  through one generic core route, NOT router macros compiled in: in a
  with-modules build the module apps depend on `:platform`, so core's router
  compiles before any module and cannot call `routes/0` at compile time
  (ADR 0055's `Application.compile_env` sketch cannot work for that reason).
  `/api/ext/<prefix>/rest...` reaches the claiming extension's plug with
  `path_info` = `rest...` (`PlatformWeb.Plugs.ExtensionRoutes`, looked up per
  request through `Platform.Extensions.route_for/1`). `Platform.Extensions.validate/0`
  refuses two extensions claiming one prefix.

  **A routes/0 plug gets NO session and NO authentication from core.** The
  `:extension_api` pipeline only accepts JSON: no `fetch_session`, no CSRF,
  no current user, and params are not logged. The plug owns its auth (a
  webhook signature, a bearer token) and must halt on failure.

  ## live_pages/0 has a reader: one LiveView page under /m/<prefix>

  `live_pages/0` returns `[%{prefix: String.t(), live_view: module()}]`
  (optional `:title`, the browser title; the prefix otherwise), `prefix`
  being ONE lowercase path segment. As with `routes/0`, core's router
  compiles before any module, so the reader is one generic route,
  `live "/m/:prefix"` in the `:authenticated` live_session, served by
  `PlatformWeb.ExtensionPageLive`. That page runs core's shell and auth
  (`ShellLive`, `LiveAuth`), answers 404 for an unclaimed prefix or an
  external user, and otherwise nests the claiming module's LiveView with
  `live_render/3`, id `"ext-page-<prefix>"`.

  **The nested LiveView gets ONLY `%{"user_id" => id}` as its session** and
  runs no live_session `on_mount` hook. It must re-read the user itself and
  authorize every read and write on its own; it inherits nothing from the
  parent page. `Platform.Extensions.validate/0` refuses two extensions
  claiming one page prefix.

  ## Runtime plugins (ADR 0065)

  The same behaviour is implemented by a RUNTIME plugin: source under
  `<plugins dir>/<name>/lib/`, compiled into the running release at boot by
  `Platform.Plugins.Loader`, with every module inside `Plugins.<CamelName>`.
  A runtime plugin may implement every callback in
  `Platform.Plugins.Contract.plugin_callbacks/0`, which is this behaviour's
  callbacks minus the build-time-only ones:

    * `migrations_path/0` — a runtime plugin ships no migrations. It may
      omit the callback; if it implements it, it must return `nil`;
    * `assets/0` — read at image build time only, so a runtime plugin must
      not implement it; it ships its own front-end files instead.

  Six optional callbacks exist for runtime plugins, and built-in modules
  keep using their own `Application` instead:

    * `version/0` — a version string shown in the plugin's status;
    * `plugin_api/0` — the plugin API version (an integer) the plugin was
      written for; omitted means 1. A plugin that needs a newer version than
      core implements stays off with `Needs plugin API N; this install has
      M.`, and one that uses something a later version removed is switched
      off saying what broke (`Platform.Plugins.Api`). Neither stops the boot
      or a core update;
    * `jobs/0` — scheduled jobs, each a cron schedule, a plain-words label
      and a function. Core runs each once per install per scheduled time,
      bounded by a timeout, and records the result on the plugin's row
      (`Platform.Plugins.Jobs`). A process timer in `children/0` would run on
      every node and lose its clock on restart; use this instead;
    * `children/0` — child specs core starts under one supervisor per
      plugin, below `Platform.Plugins.Supervisor`, after the plugin passes
      validation. A raise or a failed start switches the plugin off.
    * `collections/0` — the record collections the plugin keeps in
      `Platform.Plugins.Store`, each with a version, an optional JSON Schema
      and upgrade steps. Records below the current version are upgraded when
      the plugin loads; a failing step switches the plugin off and leaves
      every record of that collection as it was.
    * `plugin_tools/0` — the tools the plugin declares for agents seated in
      its background spaces (and for its own pages). Core checks every
      declaration at load, validates each call's arguments against the
      declared schema before the function runs, bounds the run by a timeout
      and size limits, and audits every call; `Platform.Plugins.ToolCalls`
      is the one place a declared tool runs. A built-in module that
      implements it is ignored.

  A runtime plugin runs with the core process's full authority (ADR 0065,
  "What a plugin can reach"): this contract is a convenience, not a boundary.
  """

  @typedoc """
  One MCP tool bundle a module contributes.

    * `:name` — the bundle name a runtime is granted in `tool_profile`;
    * `:definitions` — the tool definitions `tools/list` shows for it, in the
      `Platform.Federation.ToolSurface` rubric shape (may be `[]`);
    * `:tool_names` — every tool name the bundle OWNS, listed or not. A call
      to one of these names is dispatched to `:execute` even while
      `:definitions` is empty;
    * `:execute` — `(tool_name, args, context) -> result`, the same contract
      as `ToolSurface.execute/3`. The context also carries `:agent_home_org`,
      the calling agent's home org by core's rule (`:root` for an unpinned
      or root-pinned agent or no agent, `{:tenant, org_id}` otherwise), so a
      module scopes by the agent and never by a client-supplied org id;
    * `:deny_message` (optional) — `(tool_name) -> String.t() | nil`, the
      text a transport reports when it denies one of `:tool_names`; `nil`
      keeps core's own wording;
    * `:delegated_permissions` (optional) — a map from tool name to a narrower
      permission. Discovery admits a non-guest runtime when its own cap holds
      that permission and its owner holds either it or the primary permission.
      This only controls discovery; handlers must authorize their resource;
    * `:owns_tool?` (optional) — `(tool_name) -> boolean()`, a name space the
      module reserves beyond `:tool_names`, asked only after the exact-name
      lookup misses. It may not cover a core tool name
      (`Platform.Extensions.validate/0`).
  """
  @type tool_bundle :: %{
          required(:name) => String.t(),
          required(:definitions) => [map()],
          required(:tool_names) => [String.t()],
          required(:execute) => (String.t(), map(), map() -> term()),
          optional(:permissions) => %{String.t() => String.t()},
          optional(:delegated_permissions) => %{String.t() => String.t()},
          optional(:deny_message) => (String.t() -> String.t() | nil),
          optional(:owns_tool?) => (String.t() -> boolean())
        }

  @typedoc """
  What `handle_runtime_event/3` answers.

  `{:inert, text}` means the module owns the event but is switched off on
  this install; the channel logs `text` once per socket and drops the frame,
  the same as for an event no module owns.
  """
  @type runtime_event_result :: :ok | {:error, term()} | {:inert, String.t()}

  @doc "Canvas kind modules (each implements `Platform.Chat.Canvas.Kind`)."
  @callback canvas_kinds() :: [module()]

  @doc "MCP tool bundles this module contributes."
  @callback mcp_tool_bundles() :: [tool_bundle()]

  @doc "Runtime-channel event names this module owns."
  @callback runtime_channel_events() :: [String.t()]

  @doc "Handles one owned runtime-channel event from `runtime_id`. Must not raise."
  @callback handle_runtime_event(event :: String.t(), runtime_id :: String.t(), payload :: map()) ::
              runtime_event_result()

  @doc "A runtime's socket went away. Must return `:ok` and never raise."
  @callback runtime_disconnected(runtime_id :: String.t()) :: :ok

  @doc "LiveView lifecycle hooks, each `{module, function}` called as `(socket) -> socket`."
  @callback live_hooks() :: [{module(), atom()}]

  @doc "Experiment surface modules (each implements `Platform.Experiments.Surface`)."
  @callback experiment_surfaces() :: [module()]

  @doc "Experiment metrics, `%{slug => %{module:, label:, description:, direction:}}`."
  @callback experiment_metrics() :: %{String.t() => map()}

  @doc "Absolute path of this module's migrations, or `nil`."
  @callback migrations_path() :: String.t() | nil

  @doc """
  The module's front-end assets, read at BUILD time by a release host's
  `mix platform.extensions.assets`: `:js_hooks`, a JS file whose default
  export is a map of LiveView hooks; `:css`, a stylesheet the host imports;
  `:tailwind_sources`, paths Tailwind scans for classes. Any may be `nil`/`[]`.
  Optional; a module with no front end omits it.
  """
  @callback assets() :: %{
              optional(:js_hooks) => String.t() | nil,
              optional(:css) => String.t() | nil,
              optional(:tailwind_sources) => [String.t()]
            }

  @typedoc """
  One module's permission declaration, in `Platform.Access.Registry`'s shape.

    * `:module` — the module's permission prefix, e.g. `"play"`. It may not
      reuse another module's prefix;
    * `:permissions` — `module.action` strings, or
      `%{name: String.t(), install_level: boolean(), module_admin: boolean()}`;
    * `:rail` (optional) — `[%{key: atom(), permission: String.t()}]`, one per
      destination this module's `rail_items/0` contributes;
    * `:bundles` (optional) — `%{bundle_name => permission}`, one entry per
      bundle this module's `mcp_tool_bundles/0` contributes.
  """
  @type permission_declaration :: %{
          required(:module) => String.t(),
          required(:permissions) => [String.t() | map()],
          optional(:rail) => [%{key: atom(), permission: String.t()}],
          optional(:bundles) => %{String.t() => String.t()}
        }

  @doc "Permission declarations for `Platform.Access.Registry` (optional)."
  @callback permissions() :: [permission_declaration()]

  @doc "Rail destinations in `IconRail.canonical_destinations/0`'s shape."
  @callback rail_items() :: [map()]

  @typedoc "One HTTP route a module contributes (see the moduledoc)."
  @type route :: %{
          required(:prefix) => String.t(),
          required(:plug) => module(),
          optional(:opts) => term()
        }

  @doc """
  HTTP routes, served at `/api/ext/<prefix>/...` with no session and no auth
  from core (see the moduledoc). Read by `Platform.Extensions.routes/0`.
  """
  @callback routes() :: [route()]

  @typedoc "One LiveView page a module contributes (see the moduledoc)."
  @type live_page :: %{
          required(:prefix) => String.t(),
          required(:live_view) => module(),
          required(:module) => atom(),
          required(:permission) => String.t(),
          optional(:title) => String.t()
        }

  @doc """
  LiveView pages, served at `/m/<prefix>` inside core's authenticated shell
  (see the moduledoc). Read by `Platform.Extensions.live_pages/0`.
  """
  @callback live_pages() :: [live_page()]

  @typedoc "One inbox kind a module contributes (see `c:inbox_kinds/0`)."
  @type inbox_kind :: %{
          required(:kind) => String.t(),
          required(:source_type) => String.t(),
          required(:label) => String.t(),
          required(:icon) => String.t(),
          required(:stays_listed_on_open) => boolean(),
          optional(:push) => boolean()
        }

  @doc """
  Inbox kinds this module emits rows of, each with the `source_type` its rows
  point at, the label and icon the inbox renders, and whether opening a row
  leaves it listed (an action kind) or acknowledges it. Optional. Read per
  call by `Platform.Extensions.inbox_kinds/0`, so `Platform.Inbox.Item`
  accepts the kind only while the module is registered.

  A RUNTIME plugin publishes rows of its kinds through
  `Platform.Plugins.Inbox` only; core sets each of its kinds' `source_type`
  to `"plugin:<name>"`. A runtime plugin kind MAY push when it declares
  `push: true` (default false): the push is titled with the plugin's name.
  A build-time module's kind never pushes. No extension kind is ever shown
  to an external user or appears in Mobile's approvals: those lists stay
  core's own.
  """
  @callback inbox_kinds() :: [inbox_kind()]

  @doc "Deferred: no reader yet (see the moduledoc)."
  @callback telemetry_handlers() :: [term()]

  @typedoc "One role a module contributes (see `c:roles/0`)."
  @type role :: %{
          required(:key) => String.t(),
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:icon) => String.t(),
          required(:responsibilities) => [String.t()]
        }

  @doc """
  Agent roles this module contributes, each with its bundle of
  responsibility keys. Optional. Read per call by
  `Platform.Extensions.roles/0` (see the moduledoc).
  """
  @callback roles() :: [role()]

  @typedoc "One responsibility feature a module contributes."
  @type responsibility_provider :: %{
          required(:feature) => String.t(),
          required(:provider) => module(),
          required(:handlers) => [module()]
        }

  @doc """
  Responsibility features this module contributes: the feature's dispatch
  shim (`provider`) and the `Platform.Responsibilities.Provider` modules
  that declare its rows (`handlers`). Optional. Read per call by
  `Platform.Extensions.responsibility_providers/0` (see the moduledoc).
  """
  @callback responsibility_providers() :: [responsibility_provider()]

  @doc """
  Prompt template descriptors, in the shape of
  `Platform.Orchestration.PromptTemplates.default_templates/0`. Optional.
  Inserted at boot when their slug has no row (see the moduledoc).
  """
  @callback prompt_templates() :: [map()]

  @type briefing_section :: %{
          required(:key) => String.t(),
          required(:prepare) => (binary(), Date.t() -> non_neg_integer()),
          required(:summary) => (binary(), Date.t() ->
                                   %{
                                     total: non_neg_integer(),
                                     open: non_neg_integer(),
                                     calls: non_neg_integer()
                                   }
                                   | nil),
          required(:component) => module()
        }

  @doc """
  Sections contributed to the daily briefing. Keys are unique lowercase path segments.
  Prepare records membership on the extension's tables and returns the new item count;
  it must be idempotent per reader and date. Summary is a pure read; nil or total zero
  hides the section. Core mounts the component with id, user_id, date, today and refresh.
  The component owns its heading and targeted events and must authorise every operation.
  After a write call Platform.Memory.Insights.BriefingSections.changed/2.
  """
  @callback briefing_sections() :: [briefing_section()]

  @type calendar_day_entry :: %{
          required(:key) => String.t(),
          required(:label) => String.t(),
          required(:day) => Date.t(),
          required(:heading) => String.t(),
          required(:aria) => String.t(),
          required(:items) => [
            %{
              required(:text) => String.t(),
              required(:href) => String.t(),
              required(:link_label) => String.t()
            }
          ]
        }

  @doc """
  Page-only day contributions for the current human and visible UTC window.
  The callback must authorize every returned item before it is counted. `day`
  and item text use the calendar viewer's supplied zone. This callback is not
  used by shared calendar entries, feeds, agents or booking.
  """
  @callback calendar_day_entries(binary() | nil, DateTime.t(), DateTime.t(), String.t()) :: [
              calendar_day_entry()
            ]

  @doc """
  Whether this module drives the goal of the chat space `space_id`. `true`
  makes core's goal heartbeat skip that space. Must not raise. Read by
  `Platform.Extensions.space_goal_claimed?/1`.
  """
  @callback claims_space_goal?(space_id :: String.t()) :: boolean()

  @doc """
  The plugin's version, shown in its status (runtime plugins, optional).
  Built-in modules do not need it.
  """
  @callback version() :: String.t()

  @doc """
  The plugin API version this RUNTIME plugin was written for (optional), a
  positive integer (`Platform.Plugins.Api`). A plugin that omits it is
  treated as written for version 1. Checked at load by
  `Platform.Plugins.Loader.Checks.check_api/2`. Built-in modules do not
  need it.
  """
  @callback plugin_api() :: pos_integer()

  @doc """
  Child specs core supervises for a RUNTIME plugin (optional), started under
  one supervisor per plugin below `Platform.Plugins.Supervisor`. Built-in
  modules start their processes from their own `Application` and do not
  implement it.
  """
  @callback children() :: [Supervisor.child_spec() | module() | {module(), term()}]

  @typedoc """
  One collection a runtime plugin stores records in (`collections/0`).

    * `:name` — the collection name, unique within the plugin;
    * `:version` — the collection's current version (a positive integer).
      Every record written is stamped with it;
    * `:schema` — a JSON Schema every written body must satisfy, or `nil`;
    * `:upgrades` — `%{n => fun}` where `fun` turns a body at version `n`
      into a body at version `n + 1`. Steps must not have side effects:
      a failing step rolls the whole collection back.
  """
  @type collection :: %{
          required(:name) => String.t(),
          required(:version) => pos_integer(),
          optional(:schema) => map() | nil,
          optional(:upgrades) => %{pos_integer() => (map() -> map())}
        }

  @doc """
  The collections a RUNTIME plugin keeps records in through
  `Platform.Plugins.Store` (optional). Records below a collection's version
  are upgraded when the plugin loads (ADR 0065, section 7).
  """
  @callback collections() :: [collection()]

  @typedoc """
  One tool a runtime plugin declares (`plugin_tools/0`).

    * `:name` — matches `^[a-z][a-z0-9_]{0,47}$`, unique within the plugin
      (two plugins may both declare `save`: a call names the plugin too).
      `describe` is reserved;
    * `:description` — what the tool does, for the agent (1 to 2000
      characters, not blank);
    * `:input_schema` — a JSON Schema map whose root `"type"` is
      `"object"`. Every call's arguments are validated against it before
      `:run` is called; a call that fails validation never runs;
    * `:run` — `(args, ctx) -> {:ok, json_term} | {:error, String.t()}`.
      `args` is the validated map with string keys; `ctx` is
      `%{plugin, tool, space, owner_key, caller, call_id}` (see
      `Platform.Plugins.ToolCalls`). `owner_key` is the key of the
      background space the call came from, so the function knows which
      item it serves;
    * `:timeout_ms` — optional, 100 to 30_000, default 10_000.
  """
  @type plugin_tool :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          required(:input_schema) => map(),
          required(:run) => (map(), map() -> {:ok, term()} | {:error, String.t()}),
          optional(:timeout_ms) => pos_integer()
        }

  @doc """
  The tools a RUNTIME plugin declares (optional). Read per call through
  `Platform.Plugins.Registry.active_module/1`, so a reload or unload takes
  effect on the next call. Checked at load by
  `Platform.Plugins.Loader.Checks.check_tools/1`; a bad declaration refuses
  the load with "Invalid tool declaration".
  """
  @callback plugin_tools() :: [plugin_tool()]

  @typedoc """
  One scheduled job a runtime plugin declares (`jobs/0`).

    * `:name` — matches `^[a-z][a-z0-9_]{0,47}$`, unique within the plugin;
    * `:schedule` — a 5-field cron expression (`"0 2 * * *"`), read in the
      install's timezone (`Platform.Plugins.Jobs.timezone/0`). It is never
      shown to people;
    * `:label` — the schedule in plain words for the owner (`"every day at
      02:00"`), 1 to 120 characters;
    * `:run` — `(ctx) -> :ok | {:error, String.t()}`, where `ctx` is
      `%{plugin, job, scheduled_for, late?}`. `late?` is true when the run
      catches up a time that passed while core was restarting;
    * `:timeout_ms` — optional, 1_000 to 1_800_000, default 300_000. A run
      past it is stopped and recorded as timed out.
  """
  @type job :: %{
          required(:name) => String.t(),
          required(:schedule) => String.t(),
          required(:label) => String.t(),
          required(:run) => (map() -> :ok | {:error, String.t()}),
          optional(:timeout_ms) => pos_integer()
        }

  @doc """
  The scheduled jobs a RUNTIME plugin declares (optional, plugin API 1).
  Core runs each job once per install at each time its schedule names, on
  whichever node claims that time first in the database
  (`Platform.Plugins.Jobs`), and records every run. A failing, raising or
  slow run is recorded and never switches the plugin off. Checked at load by
  `Platform.Plugins.Loader.Checks.check_jobs/1`; a bad declaration refuses the
  load with "Invalid job declaration".
  """
  @callback jobs() :: [job()]

  @optional_callbacks version: 0,
                      plugin_api: 0,
                      jobs: 0,
                      children: 0,
                      collections: 0,
                      plugin_tools: 0,
                      calendar_day_entries: 4,
                      briefing_sections: 0,
                      claims_space_goal?: 1,
                      rail_items: 0,
                      permissions: 0,
                      assets: 0,
                      routes: 0,
                      live_pages: 0,
                      inbox_kinds: 0,
                      telemetry_handlers: 0,
                      roles: 0,
                      responsibility_providers: 0,
                      prompt_templates: 0
end
