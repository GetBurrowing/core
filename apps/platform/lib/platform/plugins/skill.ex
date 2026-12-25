defmodule Platform.Plugins.Skill do
  @moduledoc """
  The body of the seeded skill "Writing a runtime plugin" (`0065-runtime-plugins.md § 8. Authoring path and authority (stage 4)`).

  `Platform.Skills.seed_defaults/0` inserts it (insert-only) from
  `do_default_skills/0`; the plugin-records migration already calls
  `seed_defaults/0`, which is the only seeding path. It lives in a module so
  `test/platform/plugins/skill_contract_test.exs` can read it: that test
  fails when the `## Callbacks` section names a callback the behaviour does
  not have or omits one `Platform.Plugins.Contract.plugin_callbacks/0`
  lists, loads the worked example through the real loader, and checks the
  seven visual-rule headings, and checks that the background-space sections
  name every public function of `Platform.Plugins.Spaces`.

  The seeded row is owned by `core` (task 01a246e2 stage 3): while nobody has
  edited it, `Platform.Skills.refresh_core_defaults/0` brings it up to this
  body; an edited row is the org's and keeps its text.

  A changed body reaches existing installs only through a migration that
  calls `Platform.Skills.refresh_core_defaults/0`;
  `test/platform/skills/seeded_refresh_test.exs` holds the hash of the
  shipped text and the version of the migration that last refreshed it, and
  fails when the body changes without both.
  """

  @doc "The skill's name."
  @spec name() :: String.t()
  def name, do: "Writing a runtime plugin"

  @doc "The skill's one-line description."
  @spec description() :: String.t()
  def description,
    do:
      "How to write, load and fix a runtime plugin with the plugins tools: folder layout, " <>
        "the Plugins.<CamelName> namespace, every callback, the record store and its " <>
        "versions, background spaces and agents, declared tools, bundled skills, shipping JS " <>
        "and CSS, the kit components, " <>
        "what is forbidden, and the seven visual rules."

  @doc "The skill's markdown body."
  @spec body() :: String.t()
  def body do
    ~S'''
    # Writing a runtime plugin

    A runtime plugin is a `Platform.Extension` implementation that core compiles
    from the install's plugins directory into the running app, with no image
    rebuild. It can add a page in More, store records, ship its own JavaScript
    and CSS, and contribute anything else the extension contract allows.

    **A plugin runs with core's full authority.** It compiles into the same VM
    as core. Nothing stops it from calling `Platform.Repo`, the vault,
    `System.get_env/1` (and so every secret in core's environment), `apply/3`,
    files or ports. The namespace check only stops a plugin from *redefining*
    core modules; the record store is a convenience, not a boundary. Loading
    a plugin is the same trust decision as deploying a core change, so write
    only what the install admin asked for.

    ## Before you start

    - Runtime plugins are **on by default**; an owner can turn them off with
      `PLATFORM_PLUGINS_DIR=off`. While they are off every plugins tool except
      `plugin_list` refuses with `plugins_off`. Switching them back on is the
      install owner's decision, never yours.
    - You author plugins only through the `plugins` tools: `plugin_list`,
      `plugin_read_file`, `plugin_write_file`, `plugin_delete_file`,
      `plugin_load` and `plugin_unload`. You cannot reach the plugins folder on
      disk, and there is no upload page.
    - The tools need `plugins.manage`, which an agent holds only while its owner
      is an admin of the root org. Every call writes an audit row, and every
      write or load records you (and the admin you act for) as the plugin's last
      changer, which the admin's Plugins page shows.

    ## Directory layout

    One folder per plugin, named with `^[a-z][a-z0-9_]{0,31}$` (a lowercase
    letter, then lowercase letters, digits or `_`). Paths are always relative
    to that folder:

    ```
    <name>/
      lib/                 every .ex file here is compiled (lib/**/*.ex)
        <name>/extension.ex
        <name>/page.ex
      assets/
        plugin.js          optional: your LiveView hooks
        plugin.css         optional: your stylesheet
        icons/<name>.svg   optional: your icon in More
      skills/              optional: skills for agents, one .md file each (see "Bundling skills")
      test/                optional: tests you keep beside the code (not run by core)
      README.md            optional
    ```

    Allowed file extensions: `.ex .exs .js .mjs .css .svg .md .json`. A file is
    at most 256 KB and a plugin at most 2 MB. Only `.js`, `.mjs`, `.css` and
    `.svg` under `assets/` are served to browsers, at
    `/plugin-assets/<name>/<path>`.

    ## Namespace rule

    Every module sits inside `Plugins.<CamelName>`, where `<CamelName>` is the
    folder name camelized: folder `hello` gives `Plugins.Hello`, folder
    `team_notes` gives `Plugins.TeamNotes`. Every file is parsed before anything
    compiles, and a module outside the namespace (or one whose name cannot be
    worked out without running code) refuses the whole plugin with
    "Module outside namespace".

    Exactly one module implements `@behaviour Platform.Extension`. By
    convention it is `Plugins.<CamelName>.Extension`.

    ## Callbacks

    Every callback a plugin may implement, as `name/arity`. The ones marked
    **required** must be implemented (an empty answer is fine); the rest are
    optional. Each line gives the purpose and a minimal implementation.

    - `canvas_kinds/0` (**required**): canvas kind modules the plugin adds. `def canvas_kinds, do: []`
    - `mcp_tool_bundles/0` (**required**): MCP tool bundles the plugin adds, with definitions, owned tool names and an execute function. `def mcp_tool_bundles, do: []`
    - `runtime_channel_events/0` (**required**): runtime-channel event names the plugin owns. `def runtime_channel_events, do: []`
    - `handle_runtime_event/3` (**required**): handles one owned runtime-channel event; must not raise. `def handle_runtime_event(_event, _runtime_id, _payload), do: :ok`
    - `runtime_disconnected/1` (**required**): a runtime's socket went away; returns `:ok`, never raises. `def runtime_disconnected(_runtime_id), do: :ok`
    - `live_hooks/0` (**required**): `{module, function}` LiveView lifecycle hooks, each `(socket) -> socket`. `def live_hooks, do: []`
    - `experiment_surfaces/0` (**required**): experiment surface modules. `def experiment_surfaces, do: []`
    - `experiment_metrics/0` (**required**): experiment metrics keyed by slug. `def experiment_metrics, do: %{}`
    - `permissions/0`: permission declarations, including the rail entry that makes the plugin visible in More (see "Showing up in More"). `def permissions, do: [%{module: "hello", permissions: [], rail: [%{key: :hello, permission: "inbox.read"}]}]`
    - `rail_items/0`: destinations in More. `def rail_items, do: [%{key: :hello, label: "Hello", path: "/m/hello", hero_icon: "hero-puzzle-piece", cluster: :working, root_only?: false}]`
    - `routes/0`: HTTP routes under `/api/ext/<prefix>/`, with NO session and NO authentication from core; your plug authenticates and halts. `def routes, do: []`
    - `live_pages/0`: LiveView pages under `/m/<prefix>`, inside core's signed-in shell. `def live_pages, do: [%{prefix: "hello", live_view: Plugins.Hello.Page, title: "Hello", module: :hello, permission: "inbox.read"}]`
    - `inbox_kinds/0`: inbox item kinds the plugin emits, each `%{kind, source_type, label, icon, stays_listed_on_open}` plus optional `push: true` to also send a push titled with the plugin's name. Publish items only through `Platform.Plugins.Inbox.publish/2` (`%{kind, key, to, title}`, `to` being `{:user, id}`, `{:role, key}` or a list of user ids), and change them with `update/4`, `dismiss/4` and `delete/4` by the same key; never call `Platform.Inbox` or subscribe to its topics. External users never receive a plugin's items, and publishing is refused while the plugin's name (its first page's title) is over 24 characters or a core name such as Inbox or Chat. `def inbox_kinds, do: []`
    - `telemetry_handlers/0`: declared but no reader exists yet; implementing it has no effect. `def telemetry_handlers, do: []`
    - `roles/0`: agent roles with their responsibility keys. `def roles, do: []`
    - `responsibility_providers/0`: responsibility features and their handler modules. `def responsibility_providers, do: []`
    - `prompt_templates/0`: prompt template descriptors, inserted when their slug has no row. `def prompt_templates, do: []`
    - `briefing_sections/0`: sections of the daily briefing. `def briefing_sections, do: []`
    - `calendar_day_entries/4`: page-only entries on the calendar for the viewer's window. `def calendar_day_entries(_user_id, _from, _to, _zone), do: []`
    - `claims_space_goal?/1`: `true` for a chat space whose goal the plugin drives; must not raise. `def claims_space_goal?(_space_id), do: false`
    - `version/0`: the version string the admin's Plugins page shows. `def version, do: "1.0.0"`
    - `plugin_api/0`: the plugin API version (an integer) the plugin was written for; omit it and core treats the plugin as written for 1. A plugin that needs a newer version than the install has stays off with "Needs plugin API N; this install has M."; one that uses something a later version removed is switched off with "Off since the update to <version>: <what broke>", and a deprecated use shows "Uses <thing>, which the next plugin API removes." while it stays on. `def plugin_api, do: 1`
    - `jobs/0`: scheduled jobs, each `%{name, schedule, label, run}` (optional `timeout_ms`, 1000 to 1800000, default 300000): `schedule` is a 5-field cron expression read in the install's timezone, `label` the schedule in plain words for the owner ("every day at 02:00"), `run.(ctx)` returns `:ok` or `{:error, message}` with `ctx` `%{plugin, job, scheduled_for, late?}`. Core runs each scheduled time once per install, even on a clustered install, and records every run on the plugin's row; a failing or slow run never switches the plugin off. After a restart only the latest missed time runs (with `late?: true`), and times missed while the plugin was off are not replayed. Never keep a timer in a `children/0` process instead: it runs on every node and loses its clock on restart. `def jobs, do: []`
    - `children/0`: child specs core supervises for the plugin (one supervisor per plugin); a raise or failed start switches the plugin off. `def children, do: []`
    - `collections/0`: the record collections the plugin keeps in `Platform.Plugins.Store` (see below). `def collections, do: []`
    - `plugin_tools/0`: tools the plugin declares, each `%{name, description, input_schema, run}` (optional `timeout_ms`, 100 to 30000, default 10000); only agents seated in the plugin's background spaces (and the plugin's own pages, through `Platform.Plugins.ToolCalls.invoke/4`) can call them, and core validates the arguments against `input_schema` before `run.(args, ctx)` is called. `def plugin_tools, do: []`

    Two callbacks of the behaviour are for build-time modules only and are left
    out on purpose: `assets/0` (read when an image is built) must not be
    implemented, and `migrations_path/0` may only return `nil`.

    A live page's session is ONLY `%{"user_id" => id}`. Re-read the user and
    check every read and write yourself; the page inherits nothing else.

    Core checks a live page's `module:` and `permission:` once, when the page
    mounts (including a live navigation to it): a member without them is sent
    to the access-denied page and your view never starts. Core does not
    re-check them on each event of your view, and any finer rule (an owner, a
    space) is yours to enforce in every `handle_event/3`.

    A rail item's `cluster:` is one of `:live`, `:working`, `:admin` or
    `:sheet`. It is descriptive only: nothing core renders reads it, so
    `:working` is the usual choice.

    `phx-disable-with` works in your page: the nested view is a full LiveView
    with its own client view, which swaps in the text on the button or form it
    owns while that event is in flight, as on any core page.

    ## Scheduled jobs, the inbox and the plugin API version

    **Declare `plugin_api/0`.** `def plugin_api, do: 1` says which plugin API
    your plugin was written for. A plugin that needs a newer one than the
    install has stays off with "Needs plugin API N; this install has M.", and a
    core update that removes something you use switches it off saying what
    broke. Neither stops core.

    **Work on a schedule with `jobs/0`.** Each job is
    `%{name: "nightly_digest", schedule: "0 2 * * *", label: "every day at 02:00", run: &MyPlugin.Digest.run/1}`.
    Core runs each scheduled time once per install, even when the install has
    several nodes, and reads the schedule from the database, so it survives a
    restart. After a restart only the latest missed time runs, once, with
    `ctx.late?` true; older missed times are skipped. Times missed while your
    plugin was off are not replayed: the owner sees "Missed N runs while
    <Plugin> was off". Return `:ok` or `{:error, "what went wrong"}`; a raise,
    an exit or a run past `timeout_ms` is recorded too. Every failure is shown
    to the owner on Admin > Plugins and counted on `/admin`, and it never
    switches your plugin off. There is no retry within a time: the next try is
    the next scheduled time. Never keep a timer in a `children/0` process
    instead.

    **Put items in people's inboxes with `Platform.Plugins.Inbox`.**
    `Platform.Plugins.Inbox.publish(__MODULE__, %{kind: "digest_ready", key: digest.id, to: {:role, "member"}, title: "Last night's digest is ready"})`
    returns `{:ok, %{delivered: n}}` or `{:error, reason}`. The kind must be
    one of your own `inbox_kinds/0`; `key` is your id for the item, and
    `Platform.Plugins.Inbox.update/4`, `dismiss/4` and `delete/4` find it
    again by the same key. Core draws your plugin's name on every item; you
    cannot change it.

    **Never subscribe to core's PubSub topics.** Everything a plugin may
    consume is a named function in `Platform.Plugins.*`
    (`Platform.Plugins.Spaces.subscribe/1`, `Platform.Plugins.ToolCalls.subscribe/1`).
    Core's own topics are not part of the plugin API and change without notice.

    ## Showing up in More

    A plugin that declares only `rail_items/0` is invisible to everyone: the
    rail hides any key that has no permission entry, and a plugin ships no
    migration that could grant a new permission to the built-in roles. So:

    - `permissions/0` declares a `rail:` entry for each rail key, naming
      `inbox.read`, which every internal member already holds. Guests never see
      the entry.
    - Use the same key and permission as the `module:` and `permission:` of
      your `live_pages/0` entry, so the page opens for exactly the people who
      see the row.
    - Side effect: an admin who locks the Inbox module also hides your plugin.
    - For your own icon, set `icon_path: "icons/<name>.svg"` on the rail item
      (an `.svg` under `assets/`). Core paints it as a `currentColor` CSS mask
      in the same box as its own icons, so draw it as a single-colour shape.
      Without `icon_path`, your `hero_icon` is used only if core already uses
      that class; anything else falls back to a puzzle piece.

    ## Collections, schemas, versions and upgrade steps

    Plugins ship no SQL and no migrations. They keep data in
    `Platform.Plugins.Store`, as JSON bodies with string keys:

    - `Platform.Plugins.Store.put(plugin, collection, id, body)`
    - `Platform.Plugins.Store.get(plugin, collection, id)`
    - `Platform.Plugins.Store.list(plugin, collection, where: %{"key" => value}, limit: 50, order_by: {:desc, :updated_at})`
    - `Platform.Plugins.Store.delete(plugin, collection, id)`

    `plugin` is your folder name. A record is the map
    `%{id: id, body: body, schema_version: v, inserted_at: at, updated_at: at, newer_version?: false}`;
    `body` comes back with string keys. What each call returns:

    - `put/4`: `{:ok, record}` for the record as written (it replaces any
      record with that id). `{:error, {:invalid, messages}}` when the body is
      not a map, is not JSON or fails the schema; `{:error, {:newer_version, v}}`
      when the stored record was written by a newer version of your plugin.
    - `get/3`: `{:ok, record}`; `{:error, :not_found}` when there is no such
      id; `{:error, {:newer_version, v}}`; `{:error, {:upgrade_failed, text}}`
      when an upgrade step failed while reading an older record (the record is
      unchanged).
    - `list/3`: `{:ok, entries}`, oldest first unless `order_by:` says
      otherwise. Each entry is a record, except one written by a newer version,
      which is `%{id: id, schema_version: v, newer_version?: true}` with no
      body. `{:error, {:invalid, messages}}` for a bad `where:`, `order_by:` or
      `limit:`; `{:error, {:upgrade_failed, text}}` as for `get/3`.
    - `delete/3`: `:ok`, or `{:error, :not_found}`.
    - Every call: `{:error, :unknown_collection}` for a collection
      `collections/0` does not declare, `{:error, :unknown_plugin}` when the
      plugin is not on, and `{:error, {:invalid_collections, text}}` when
      `collections/0` itself is malformed or raises.

    There is no atomic update. A read followed by a write can lose a change
    made in between: two people adding 1 to the same counter can leave it one
    higher, not two. Keep each record small and owned by one writer, or
    accept the last write winning.

    Declare each collection in `collections/0`:

    ```
    %{
      name: "notes",
      version: 2,
      schema: %{"type" => "object", "required" => ["text"]},
      upgrades: %{1 => fn body -> Map.put(body, "pinned", false) end}
    }
    ```

    - Every write is stamped with the collection's current `version`. A body
      that fails the JSON Schema is refused with `{:error, {:invalid, messages}}`.
      An unknown collection is an error, never a silent write.
    - `upgrades[n]` turns a body at version `n` into one at `n + 1`. To change a
      body's shape, bump `version` and add the step. Steps must be pure: no
      side effects.
    - **On load**, every record below the current version is upgraded step by
      step, one transaction per collection. **The failure rule:** a step that
      raises, returns a non-map, is missing, or produces a body that fails the
      schema rolls back that collection's whole transaction. No record changes,
      and the plugin is switched off with
      `Data upgrade failed: <collection> version N -> N+1`. If the plugin was
      already on, the running version stays on and the failure is its last
      error.
    - **The newer-version rule:** a record whose version is ABOVE the
      collection's (written by a newer version of your plugin) is never
      silently read. `get/3` returns `{:error, {:newer_version, v}}`; `list/3`
      returns it as `%{id: id, schema_version: v, newer_version?: true}` with no
      body; `put/4` over it is refused; `delete/3` is allowed. Show such a
      record as "Saved by a newer version", never as a half-read one.
    - **No scoping.** `plugin_records` has no org, space or owner column:
      **every member sees every record** your plugin stores. If records belong
      to one person or one space, put that scope into the record id and check it
      on every read and write yourself.
    - The store is not a boundary: any plugin could read another plugin's
      records. That is a reason to keep secrets out of records, not a feature.

    ## Shipping JavaScript and CSS

    Core's own hooks are compiled into its bundle; yours load at runtime. Mark
    an element with:

    ```
    <div id="hello-root" phx-hook="PluginHook" data-plugin="hello" data-hook="Hello">
    ```

    Core's `PluginHook` imports `/plugin-assets/<name>/plugin.js` and calls
    `mounted`, `updated`, `destroyed`, `disconnected` and `reconnected` on
    `hooks[data-hook]` from that module, with `this` bound to the LiveView hook
    context. The element needs a unique `id`. If the script fails to load or has
    no such hook, the element gets `data-plugin-js="failed"`, otherwise
    `"loaded"`: style a read-only state on `[data-plugin-js="failed"]`.

    `assets/plugin.css` is linked on your pages automatically. Both files are
    fetched again after every load, so a reload never serves a stale copy.

    Three things the server and your script share, each of which broke the
    example plugin until it was handled:

    - **`this` is the LiveView hook context, not your hook object.** Core
      calls your `mounted`, `updated` and so on with `this` bound to its own
      hook, so a helper you define beside them (`this.paint()`) is
      `undefined`, the call throws, and the element is marked
      `data-plugin-js="failed"`. Copy the helpers on first:
      `mounted() { Object.assign(this, helpers); this.init() }`, or call
      plain module functions.
    - **A server patch resets what your script set.** When LiveView patches
      an element it puts back exactly the attributes and text the server
      rendered, so a class, `tabindex`, `aria-selected` or text your script
      added is gone after the next event. Keep script-owned state on
      elements marked `phx-update="ignore"` (each with a unique `id`), and
      repaint the rest in `updated()`. If your script focuses an element,
      render `tabindex="-1"` on it from the server: a focused element whose
      `tabindex` a patch removes loses focus.
    - **Your page is nested, so it gets no `handle_params/3`.** The URL's
      query string arrives once, in the session, as
      `session["query"]` (string keys and values only, bounded). To keep
      state in the URL (an open record, say), set it from your script with
      `history.replaceState` and read `session["query"]` in `mount/3`.

    ## Kit components

    `Platform.Plugins.Kit` is core's own blocks for your page. Use them, and
    agent-written text and canvases in your plugin look and behave exactly as
    they do in core. Call them from your page's HEEx like any function
    component. The kit's stylesheet is linked on your pages automatically,
    ahead of your `plugin.css`.

    ### `markdown/1`

    Agent-written markdown, drawn by core's chat pipeline (sanitised as in
    chat, code blocks and links as in chat). Empty or missing text draws
    nothing at all: show your own empty state.

    - `text` (required): the markdown, a string or `nil`.
    - `density` (default `:compact`): `:compact` is core's chat look, for a
      short note; `:reading` is base size, full ink and a 68ch measure, for a
      document.
    - `heading_level` (default `1`, 1 to 5): the level of the heading your
      block sits under. Every heading in the text moves down by it, capped at
      `h6`: at the default an agent's `#` becomes `h2`.
    - `class` (default `nil`): added to the block's root element only.
    - `id` (default `nil`): the root element's id.

    ```elixir
    defmodule Plugins.Notes.Page do
      @moduledoc false
      use Phoenix.LiveView

      alias Platform.Plugins.Store

      @impl true
      def mount(_params, _session, socket) do
        note =
          case Store.get("notes", "notes", "latest") do
            {:ok, %{body: %{"text" => text}}} -> text
            _ -> nil
          end

        {:ok, assign(socket, :note, note)}
      end

      @impl true
      def render(assigns) do
        ~H"""
        <div class="notes-page">
          <h1 class="notes-title">Notes</h1>
          <p :if={is_nil(@note)} class="notes-empty">No note yet. Ask an agent to write one.</p>
          <Platform.Plugins.Kit.markdown text={@note} density={:reading} class="notes-body" />
        </div>
        """
      end
    end
    ```

    ### `canvas/1`

    One canvas, live, read with the viewer's own access: it shows
    `Loading canvas…` until it connects (and `Still loading.` with `Try
    again` after 10 seconds), the canvas once it loads, and keeps it current
    as people edit it. A canvas that is missing or that the viewer cannot open
    shows `This canvas isn't available.`; a failed load shows `Couldn't load
    this canvas.` with `Try again`.

    Show at most 50 canvases at once on a page, and more only when the viewer
    opens them; a page shows 200 live, and each one after that as a card
    with its title and an `Open canvas` link.

    - `socket` (required): your page's `@socket`.
    - `id` (required): unique on your page.
    - `canvas_id` (required): the canvas to show.
    - `user_id` (required): the viewer, `session["user_id"]` from your
      page's `mount/3`.
    - `min_height` (default `240`): pixels reserved while it loads or cannot
      show.
    - `class` (default `nil`): added to the block's root element only.

    ```elixir
    defmodule Plugins.Boards.Page do
      @moduledoc false
      use Phoenix.LiveView

      @impl true
      def mount(_params, session, socket) do
        query = session["query"] || %{}
        {:ok, assign(socket, user_id: session["user_id"], canvas_id: query["canvas"])}
      end

      @impl true
      def render(assigns) do
        ~H"""
        <div class="boards-page">
          <h1 class="boards-title">Board</h1>
          <p :if={is_nil(@canvas_id)} class="boards-empty">Open a board from its link.</p>
          <Platform.Plugins.Kit.canvas
            :if={@canvas_id}
            socket={@socket}
            id="board"
            canvas_id={@canvas_id}
            user_id={@user_id}
            min_height={320}
            class="boards-canvas"
          />
        </div>
        """
      end
    end
    ```

    ### Using the kit

    1. Use the kit's markdown block for any agent-written text, and its canvas
       block for any canvas. Never build a lookalike.
    2. Choose `reading` for a document and `compact` for a note.
    3. Pass `heading_level` if your page title isn't `h1` (or the block sits
       under a section heading), so agent text never adds a second `h1`.
    4. Give a canvas a minimum height (`min_height`) that fits your layout.
    5. Style the block's outside only: its width and margin through `class`.
       Never write rules that reach inside it (rule zero).
    6. A kit change can switch your plugin off with `Uses the markdown block,
       which changed in this update.` (or the canvas block, or a kit
       component). The fix is to update your call to the shape in this
       section and load the plugin again.
    7. An update can also switch your plugin off with a reason such as
       "Calls Platform.Something.gone/1, which this version of core does not
       have." (or "... and N more core functions ..."). Your plugin calls a
       core function or component that core no longer has. `plugin_load`'s
       `errors` lists each call with its file and line: replace each with
       what core has now, then load the plugin again.

    ## Background spaces

    A plugin can hold as many **background spaces** as it needs: chat spaces of
    kind `background` that it mints for its own work, usually one per item it
    handles (a document to summarise, say). Each one is keyed by the plugin's
    folder name and a key the plugin chooses (1 to 200 bytes), so the same key
    always finds the same space. Use `Platform.Plugins.Spaces`:

    - `get_or_create/3`: `get_or_create(plugin, key, name: ..., org_id: ..., metadata: ...)`
      returns `{:ok, space}`, creating the space the first time and returning the
      same one after that. Concurrent calls for one key all get one space. An
      archived space for the key is revived and returned: get-or-create means "a
      live space for this key". The options apply only when the space is created.
      `{:error, :archived_with_org}` when the space was archived with its org.
    - `get/2`: `get(plugin, key)` returns the space, archived or not, or `nil`.
    - `list/2`: `list(plugin, limit: 50, after: cursor, archived: false)` returns
      `%{spaces: [...], next: cursor | nil}`, one page ordered by key (`limit`
      at most 200). Pass `next` back as `after:` for the next page. It never
      loads every space at once, so page through them.
    - `archive/2`: `archive(plugin, key)` archives the space (its messages are
      kept) and returns `{:ok, space}` or `{:error, :not_found}`.
    - `count/1`: `count(plugin)` counts its live spaces; `count_by_plugin/0`
      counts every plugin's in one query (the admin's Plugins page shows it).
    - `owner/1`, `owner_plugin/1`, `plugin_name/1` and `humanize/1` map between a
      plugin's folder name, a module under its namespace, the `"plugin:<name>"`
      owner stored on the space, and the name people read (`"Summaries"`).

    `plugin` is your folder name (`"summaries"`) or any module under your
    namespace. `plugin_unload` archives every live space the plugin holds (it
    never deletes one) and returns `archived_spaces`; the next `get_or_create/3`
    for a key revives that space with its messages.

    Background spaces never appear to people: not in the Chat sidebar, unread
    badges, search, the command palette, notifications or the mobile Recent
    widget. Someone who follows a link to one gets a page that names your plugin
    and opens it, never a chat view. **Never link into Chat** from your page:
    show what you need inside your own UI.

    **Hidden is not a security boundary.** "Hidden" spaces are hidden from people
    surfaces only. Your plugin runs with core's full authority and the namespace
    check only stops redefinition, so any code in core, including any other
    plugin, can read or write any background space. `plugin_records` has no org
    scoping either. Keep nothing in a background space that every plugin may not
    read.

    ## Working with agents

    A background space becomes useful when an agent sits in it:

    - `add_agent/2`: `add_agent(space, agent_id)` seats the agent so it hears
      every message in the space, mentioned or not. Returns `{:ok, seat}`; the
      seat's `id` is the `participant_id` on every message the agent writes.
    - `post/3`: `post(space, text, metadata: %{...})` posts as your plugin and
      returns `{:ok, message}`, or `{:error, :space_archived}`.
    - `messages/2`: `messages(space, limit: 50)` returns the newest messages,
      oldest first (`limit` at most 200).
    - `subscribe/1`: `subscribe(space)` sends the calling process
      `{:new_message, message}`, `{:message_updated, message}`,
      `{:message_deleted, message}` and `{:participant_joined, participant}` for
      the space. Ignore any other message you receive.

    Which agent to use, what to ask it and how its reply becomes your data are
    your plugin's choice; core defines no agent role, assignment or reply format.
    Store the result in your own records so your page never has to re-read the
    conversation.

    Two agents seated in one background space cannot hand work to each other: a
    message an agent writes reaches no other agent there. To chain agents, read
    the first reply in your plugin's code and post the next request yourself.

    To get structured results back, do not parse the agent's reply: declare a
    tool the agent calls with the result (section "Declared tools"). Core checks
    the result's shape before your code sees it.

    ## Declared tools

    A plugin declares tools with `plugin_tools/0`. An agent seated in one of
    your background spaces calls them through one generic core tool,
    `plugin_call`; your own page calls the same functions for a person. Each
    declaration is a map:

    ```elixir
    @impl true
    def plugin_tools do
      [
        %{
          name: "save_summary",
          description: "Save the summary of the document this background space is for.",
          input_schema: %{
            "type" => "object",
            "required" => ["summary"],
            "properties" => %{"summary" => %{"type" => "string", "minLength" => 1}}
          },
          run: &__MODULE__.save_summary/2,
          timeout_ms: 10_000
        }
      ]
    end
    ```

    - `name`: a lowercase letter, then up to 47 lowercase letters, digits or
      `_`, unique within your plugin (another plugin may use the same name:
      every call names the plugin too). `describe` is reserved.
    - `description`: what the tool does, for the agent (1 to 2000 characters).
    - `input_schema`: a JSON Schema whose root `"type"` is `"object"`.
    - `run`: a function of two arguments, `(args, ctx)`, returning
      `{:ok, json}` or `{:error, message}`.
    - `timeout_ms`: optional, 100 to 30000, default 10000.

    A bad declaration refuses the load with "Invalid tool declaration" and the
    tool and problem named; a plugin already on keeps its previous version.
    Declarations are read on every call, so a reload takes effect on the next
    call with no agent reconnect, and an unloaded plugin's tools stop at once.

    **Arguments are validated before your function runs.** A call whose
    arguments do not match `input_schema` never reaches `run`; the caller gets
    `invalid_arguments` with `fields`, one `"<path>: <message>"` per problem
    (`#/summary: Type mismatch. ...`, `#/key_points: Required property
    key_points was not present.`). `args` reaches `run` with string keys.
    `ctx` is `%{plugin, tool, space, owner_key, caller, call_id}`: `owner_key`
    is the key of the background space the call came from, which is how your
    function knows which item it serves; `caller` is `%{kind: :agent,
    agent_id}` or `%{kind: :person, user_id}`.

    The bounds: arguments at most 256 KB of JSON, results at most 64 KB, and
    the run stopped at its `timeout_ms`. Refusal codes: `plugins_off`,
    `invalid_plugin`, `not_in_plugin_space`, `plugin_off`,
    `unknown_plugin_tool`, `arguments_too_large`, `invalid_arguments`,
    `plugin_tool_timeout`, `plugin_tool_failed` (a raise; the message is
    scrubbed), `plugin_tool_error` (your `{:error, message}`) and
    `result_too_large`. With `result_too_large` your function HAS run and core
    rolls nothing back, so make each function idempotent per item.

    **Who may call: only agents seated in your background spaces.** An agent
    calls with the `space_id` of a background space your plugin owns where it
    holds a seat (`add_agent/2`). Anywhere else, every call is refused
    `not_in_plugin_space` with one identical message, whether the space is
    missing, another plugin's, an ordinary channel or one the agent does not
    sit in. Describing your tools (a call with no tool) is scoped the same
    way, so an agent you never seated learns no tool name. `plugin_call` is
    held by the agents of members and admins (permission `agents.manage_own`,
    in the default profile), never by a guest's agent; locking the Agents
    module hides it too. The space is never inferred: the agent always names
    it.

    How an agent calls:

    - `plugin_call` with `space_id`, `plugin` (your folder name), `tool` and
      `args`; without `tool` it describes your tools and their input shapes.
    - In code mode, inside one `burrow_run` whose `inputs.space_id` is the
      background space: `burrow.plugin.<name>.<tool>(args)` and
      `burrow.plugin.<name>.describe()`, or the explicit
      `burrow.plugin_call({space_id, plugin, tool, args})`. A script without
      `inputs.space_id` is refused, never guessed.

    Your declared tool names never appear in any agent's tool list: the list
    holds `plugin_call` once however many plugins exist. Tell the agent your
    tool names and shapes in your bundled skill.

    **The person path.** Your page calls the SAME function for a person, so
    validation and logic live in one place: `Platform.Plugins.ToolCalls.invoke/4`,
    as `invoke(plugin, tool, args, %{kind: :person, user_id: id, owner_key: key})`
    (and `Platform.Plugins.ToolCalls.describe/2` with the same caller). There
    is no seat check for a person: your page has already applied its own
    permission. This grants nothing new, since your code already runs with
    core's full authority; the seat rule decides which AGENTS may call.

    **Outcome events.** `Platform.Plugins.ToolCalls.subscribe/1` (topic
    `Platform.Plugins.ToolCalls.topic/1`) sends your page
    `{:plugin_tool_outcome, %{plugin, tool, space_id, owner_key, outcome,
    fields, caller_kind}}` after every call, ok or refused. When an agent's
    call is refused, your function never ran, so this event is the only way
    your page learns of it: map `invalid_arguments` to the answer that
    couldn't be used, and `plugin_tool_failed` or `plugin_tool_timeout` to the
    agent that couldn't finish (section "Rule 6: agent work stays visible, and
    conversations stay background"). The event carries no argument or result
    values.

    Every call writes one audit row (who, which tool, which space, the
    outcome, sizes and a hash of the arguments, never their values), and an
    agent's call also writes one tool-call ledger row.

    **Results go into your records; your page renders from records.** Your
    function writes the result to `Platform.Plugins.Store`; your page reads
    the record, on mount and when an outcome event arrives. Never draw a page
    from the conversation. The Briefs example in the repository,
    `examples/plugins/briefs`, shows the whole loop.

    ## Bundling skills

    A plugin can ship skills for agents in `skills/*.md`. Each file starts with
    a front-matter block, then the skill's text:

    ```
    ---
    name: Summarising documents
    description: How to answer a "Summarise this doc" request.
    ---
    The text agents read.
    ```

    `name` is required and `description` optional. A successful load adds or
    updates each skill, a reload with changed files updates them and drops any
    file that is gone, and `plugin_unload` (or a load that ends the plugin Off)
    removes them. A bad file is reported on the admin's Plugins row and never
    fails the load. **An org skill with the same name always wins**: the plugin's
    skill is skipped and the org's is kept as it is. When two plugins ship the
    same name, the first one loaded keeps it. Agents see a bundled skill in
    `skill_list` with `plugin: "<name>"`, and people see it read-only.

    ## Loading and reading the error

    1. Write the files with `plugin_write_file`.
    2. Call `plugin_load(name)`. It returns `status` (`on` or `off`), a one-line
       `reason` and `errors`: the full compile, validation or upgrade error text,
       with paths relative to your plugin folder (`lib/hello/extension.ex:12`).
    3. Fix the files the errors name and load again.

    A failing load of a plugin that is already on **keeps the previous version
    running**: the result says `status: "on"`, `previous_version_kept: true`, and
    still carries the new version's errors. Pages open on the old version show
    "<Title> was updated. Reload to keep editing." after a successful load, and
    "<Title> is unavailable right now." after `plugin_unload`.

    The reasons you can get: Invalid name, Module outside namespace, Failed to
    compile, No source files, No extension module, More than one extension
    module, Missing callbacks, Uses a build-time callback, Name clashes with
    core, Name clashes with <other plugin>, Crashed while starting, Data upgrade
    failed, Failed to load.

    On a clustered install, `plugin_load` and `plugin_unload` act on every core
    node and return `nodes`, one outcome per node (`on`, `off`, `unchanged`,
    `skipped`, `unreachable`; the answering node has `local: true`). A node
    without the plugin's files is `skipped` and keeps its state. A write lands
    only on the answering node: read `peers` in `plugin_write_file`'s result,
    and if a node says `absent` its plugins folder is node-local.

    ## What is forbidden

    These are the contract plugins are written to. They are **conventions, not
    a security boundary**: a plugin runs with core's full authority, and core
    checks only some of them (marked *refused*). Break one and you break the
    install, not a sandbox.

    - `migrations_path/0` returning anything but `nil` (*refused*). No SQL, no
      migrations: use collections.
    - `assets/0` (*refused*). Ship `assets/plugin.js` and `assets/plugin.css`.
    - Modules outside `Plugins.<CamelName>` (*refused*), including creating them
      at compile time with `Module.create/3` or `Code.eval_string/1`.
    - Writing anywhere but your own store records and background spaces: no
      `Platform.Repo` writes, no raw SQL, no other plugin's records or spaces,
      no files outside your folder.
    - Reading secrets: no `System.get_env/1`, no vault reads.
    - Raw hex colours, and relying on core's utility classes (see rule zero).

    ## Visual rules

    A plugin's page sits inside core's app and must look like it belongs there.

    ### Rule zero: style only with core CSS custom properties

    Your stylesheet ships separately from core's, and core's utility classes are
    not a contract (only the classes core itself uses exist). Style only with
    these variables, which follow light and dark mode and every theme preset.
    Never write a raw hex colour.

    - Grounds: `--color-base-100` (the page), `--color-base-200` (headers,
      wells), `--color-base-300`.
    - Ink: `--color-base-content`.
    - Hued slots, each with its `-content` pair for text on it:
      `--color-primary`, `--color-secondary`, `--color-accent`,
      `--color-neutral`, `--color-info`, `--color-success`, `--color-warning`,
      `--color-error` (`--color-primary-content`, and so on).
    - Core's own: `--edge` for borders and gridlines, `--subtle` for quiet text,
      `--color-focus-ring`, `--color-interactive`.
    - Radii: `--radius-box` (cards), `--radius-field` (inputs, buttons),
      `--radius-selector` (pills), and `--radius-sm`, `--radius-md`,
      `--radius-lg`, `--radius-xl`.
    - Fonts: `--font-sans`, `--font-mono`; weights `--font-weight-normal`,
      `--font-weight-medium`, `--font-weight-semibold`, `--font-weight-bold`.
    - Border width: `--border`.

    Tailwind palette variables such as `--color-zinc-500` exist only because
    core happens to use them today: do not use them.

    Plugin CSS is scoped to your plugin's own classes and never reaches inside
    a kit block: no `h2`, `p`, `table` or `pre` rules under it (section "Kit
    components").

    ### Rule 1: use the slots by meaning

    `primary` for actions, `info` for information, `error`, `success` and
    `warning` for status, and each slot's `-content` pair for text on it.
    Never choose a text colour by eye.

    ### Rule 2: status is never colour-only

    Every coloured status carries a word: "On" and "Off", "Saved",
    "Not saved", "Error". A dot or a tint alone is not a status.

    ### Rule 3: truncation order, in plain CSS

    The most meaningful text truncates last. Text that may truncate gets
    `min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap;`.
    Text that must never truncate (a status, a time, a button label) gets
    `flex-shrink: 0; white-space: nowrap;`. Explanations and reasons wrap.

    ### Rule 4: the state checklist

    Decide what each of these looks like before you draw anything, and handle
    every one:

    - empty (nothing saved yet: one plain line and the primary action);
    - loading;
    - can't load ("Couldn't load ... Reload to try again.");
    - saving;
    - saved;
    - save failed (keep what the person typed; say "Not saved" with a retry;
      never silently revert);
    - plugin updated while open (core shows the reload line; never drop an
      edit already typed);
    - plugin off while open (core shows the unavailable line);
    - phone width: at 375px the page never scrolls sideways (wide content
      scrolls inside its own box) and every target is at least 44px.

    ### Rule 5: look first-class in More

    Your row in More looks exactly like core's own: a plain descriptive name,
    your own single-colour icon, and no "plugin" badge. People should not have
    to know how a feature was installed.

    ### Rule 6: agent work stays visible, and conversations stay background

    For a page where an agent works for the plugin (core enforces none of it;
    `<agent>` is whichever agent the plugin uses):

    - The ask control (`Summarise this doc`, in `primary`) turns into the status:
      `Asked <agent> · waiting to start`, then `<agent> is working · 2 min` in
      `info`, naming the agent and showing the minutes elapsed. It stays
      focusable with `aria-busy`, ignores further presses, and never becomes an
      endless spinner.
    - Results arrive through a declared tool (section "Declared tools"):
      the agent saves them, and your page renders the record it wrote.
    - Every outcome has a state:
      - results back: your own rendering, headed by the provenance stamp;
      - the agent couldn't finish: `<agent> couldn't finish.` in `error`, the
        reason if you have one, and `Ask again`;
      - the answer couldn't be used: `<agent>'s answer couldn't be used. Ask again.`
        in `error`, when the agent's call came back `invalid_arguments`;
      - no agent to ask: `This needs an agent, and none is set up yet.` Hide the
        ask control (never disable it with no reason), and if a person picks the
        agent, link to where your plugin keeps that choice;
      - earlier results while a new ask runs: keep them at full contrast under
        the working line, and replace their stamp with `Showing earlier results
        from <time>` in `secondary` until the new results land.
    - **The provenance stamp.** Agent-made results open with one line: the
      agent's avatar (decorative, `alt=""`), a plain past-tense verb your plugin
      chooses (`Summarised by`, `Drafted by`), the agent's name and the time, as
      `Summarised by <agent> · 14:02`. If people can edit results, each edit
      extends the trail: `· edited by <person> · 14:20`.
    - A background conversation's content may appear in your UI as plain
      content (an admin reading a raw reply, say). Never style it as a chat, and
      never link into Chat.

    ## Worked example: a minimal plugin

    Folder `hello`. One file, `lib/hello/extension.ex`, gives a page in More
    that saves short notes:

    ```elixir
    defmodule Plugins.Hello.Extension do
      @moduledoc "A minimal runtime plugin: one page in More that keeps notes."
      @behaviour Platform.Extension

      # Required callbacks: each answers, even with nothing to contribute.
      @impl true
      def canvas_kinds, do: []
      @impl true
      def mcp_tool_bundles, do: []
      @impl true
      def runtime_channel_events, do: []
      @impl true
      def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
      @impl true
      def runtime_disconnected(_runtime_id), do: :ok
      @impl true
      def live_hooks, do: []
      @impl true
      def experiment_surfaces, do: []
      @impl true
      def experiment_metrics, do: %{}
      # Build-time only: a runtime plugin may answer nil, nothing else.
      @impl true
      def migrations_path, do: nil

      @impl true
      def version, do: "1.0.0"

      # Visible in More: a rail entry naming a permission every member holds.
      @impl true
      def permissions do
        [%{module: "hello", permissions: [], rail: [%{key: :hello, permission: "inbox.read"}]}]
      end

      @impl true
      def rail_items do
        [
          %{
            key: :hello,
            label: "Hello",
            path: "/m/hello",
            hero_icon: "hero-puzzle-piece",
            cluster: :working,
            root_only?: false
          }
        ]
      end

      @impl true
      def live_pages do
        [
          %{
            prefix: "hello",
            live_view: Plugins.Hello.Page,
            title: "Hello",
            module: :hello,
            permission: "inbox.read"
          }
        ]
      end

      @impl true
      def collections do
        [
          %{
            name: "notes",
            version: 2,
            schema: %{
              "type" => "object",
              "required" => ["text", "pinned"],
              "properties" => %{
                "text" => %{"type" => "string"},
                "pinned" => %{"type" => "boolean"}
              }
            },
            upgrades: %{1 => fn body -> Map.put(body, "pinned", false) end}
          }
        ]
      end
    end

    defmodule Plugins.Hello.Page do
      @moduledoc false
      use Phoenix.LiveView

      alias Platform.Plugins.Store

      @impl true
      def mount(_params, %{"user_id" => user_id}, socket) do
        # The session carries only the user id: re-read the user yourself.
        case Platform.Accounts.get_user(user_id) do
          nil -> {:ok, assign(socket, notes: [], state: :cant_load)}
          _user -> {:ok, load(socket)}
        end
      end

      @impl true
      def handle_event("add", %{"text" => text}, socket) do
        id = Integer.to_string(System.system_time(:millisecond))

        case Store.put("hello", "notes", id, %{"text" => text, "pinned" => false}) do
          {:ok, _} -> {:noreply, socket |> load() |> assign(:state, :saved)}
          {:error, _} -> {:noreply, assign(socket, :state, :save_failed)}
        end
      end

      defp load(socket) do
        case Store.list("hello", "notes", order_by: {:desc, :inserted_at}, limit: 50) do
          {:ok, notes} -> assign(socket, notes: notes, state: :idle)
          {:error, _} -> assign(socket, notes: [], state: :cant_load)
        end
      end

      @impl true
      def render(assigns) do
        ~H"""
        <div id="hello-root" class="hello" phx-hook="PluginHook" data-plugin="hello" data-hook="Hello">
          <form phx-submit="add" class="hello-form">
            <input name="text" aria-label="Note" class="hello-input" />
            <button class="hello-button">Add note</button>
            <span class="hello-status">
              {case @state do
                :saved -> "Saved"
                :save_failed -> "Not saved"
                _ -> ""
              end}
            </span>
          </form>
          <p :if={@state == :cant_load}>Couldn't load notes. Reload to try again.</p>
          <p :if={@notes == [] and @state != :cant_load}>No notes yet.</p>
          <ul>
            <li :for={note <- @notes} class="hello-note">
              {if note.newer_version?, do: "Saved by a newer version of Hello.", else: note.body["text"]}
            </li>
          </ul>
        </div>
        """
      end
    end
    ```

    `assets/plugin.js`:

    ```js
    export const hooks = {
      Hello: {
        mounted() {
          this.el.querySelector("input")?.focus()
        },
      },
    }
    ```

    `assets/plugin.css`, styled only with core's variables:

    ```css
    .hello { padding: 1rem; color: var(--color-base-content); background: var(--color-base-100); font-family: var(--font-sans); }
    .hello-form { display: flex; gap: 0.5rem; align-items: center; }
    .hello-input { min-width: 0; flex: 1; min-height: 44px; border: var(--border) solid var(--edge); border-radius: var(--radius-field); background: var(--color-base-100); color: var(--color-base-content); }
    .hello-button { flex-shrink: 0; min-height: 44px; padding: 0 1rem; border-radius: var(--radius-field); background: var(--color-primary); color: var(--color-primary-content); }
    .hello-status { flex-shrink: 0; white-space: nowrap; color: var(--subtle); }
    .hello-note { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; border-bottom: var(--border) solid var(--edge); padding: 0.75rem 0; }
    .hello[data-plugin-js="failed"] .hello-form { pointer-events: none; opacity: 0.6; }
    ```

    Then `plugin_load("hello")` returns `status: "on"`, and Hello appears in
    More.

    A fuller example, a small spreadsheet with a formula and its states, is
    kept in the core repository at `examples/plugins/sheets`.

    ## Worked example: a Summaries plugin with background spaces

    Folder `summaries`. Members add documents and press `Summarise this doc`.
    The page mints one background space per document (key `doc-<id>`), seats
    the agent the install chose and posts the request. The agent saves the
    summary with the declared tool `save_summary`, which writes the document's
    record in the `summaries` collection; the page renders that record under
    the provenance stamp and learns of refusals from the outcome events. A save
    made while nobody has the page open is simply there the next time someone
    opens it. For a fuller example (topics, key points, sources, a person's
    edit through the same tool), see `examples/plugins/briefs`.

    `lib/summaries/extension.ex` and `lib/summaries/page.ex`:

    ```elixir
    defmodule Plugins.Summaries.Extension do
      @moduledoc """
      Summaries: documents, each summarised by an agent in a background space
      of its own (one space per document, keyed by the document's id). The
      agent saves its summary with the declared tool `save_summary`.
      """
      @behaviour Platform.Extension

      # Required callbacks: Summaries contributes nothing to these.
      @impl true
      def canvas_kinds, do: []
      @impl true
      def mcp_tool_bundles, do: []
      @impl true
      def runtime_channel_events, do: []
      @impl true
      def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
      @impl true
      def runtime_disconnected(_runtime_id), do: :ok
      @impl true
      def live_hooks, do: []
      @impl true
      def experiment_surfaces, do: []
      @impl true
      def experiment_metrics, do: %{}
      # Build-time only: a runtime plugin may answer nil, nothing else.
      @impl true
      def migrations_path, do: nil

      @impl true
      def version, do: "1.0.0"

      @impl true
      def permissions do
        [
          %{
            module: "summaries",
            permissions: [],
            rail: [%{key: :summaries, permission: "inbox.read"}]
          }
        ]
      end

      @impl true
      def rail_items do
        [
          %{
            key: :summaries,
            label: "Summaries",
            path: "/m/summaries",
            hero_icon: "hero-document-text",
            cluster: :working,
            root_only?: false
          }
        ]
      end

      @impl true
      def live_pages do
        [
          %{
            prefix: "summaries",
            live_view: Plugins.Summaries.Page,
            title: "Summaries",
            module: :summaries,
            permission: "inbox.read"
          }
        ]
      end

      # "docs": the documents. "summaries": one record per document, keyed by
      # the document's id, holding the ask and the saved summary.
      # "settings": which agent this install chose (record id "agent").
      @impl true
      def collections do
        [
          %{
            name: "docs",
            version: 1,
            schema: %{
              "type" => "object",
              "required" => ["title", "text"],
              "properties" => %{"title" => %{"type" => "string"}, "text" => %{"type" => "string"}}
            },
            upgrades: %{}
          },
          %{
            name: "summaries",
            version: 1,
            schema: %{
              "type" => "object",
              "required" => ["status"],
              "properties" => %{
                "status" => %{"enum" => ["asked", "done", "failed", "unusable"]}
              }
            },
            upgrades: %{}
          },
          %{
            name: "settings",
            version: 1,
            schema: %{"type" => "object", "required" => ["agent_id"]},
            upgrades: %{}
          }
        ]
      end

      # The one tool the seated agent calls (plugin_call, tool "save_summary").
      # Core checks the arguments against input_schema before save_summary runs.
      @impl true
      def plugin_tools do
        [
          %{
            name: "save_summary",
            description: "Save the summary of the document this background space is for.",
            input_schema: %{
              "type" => "object",
              "required" => ["summary"],
              "properties" => %{
                "summary" => %{"type" => "string", "minLength" => 1, "maxLength" => 2000}
              }
            },
            run: &__MODULE__.save_summary/2
          }
        ]
      end

      # ctx.owner_key is the key of the space the call came from ("doc-<id>"),
      # so the function knows which document it serves. Saving again replaces
      # the summary.
      def save_summary(%{"summary" => text}, %{owner_key: "doc-" <> doc_id}) do
        asked =
          case Platform.Plugins.Store.get("summaries", "summaries", doc_id) do
            {:ok, %{body: body}} -> body
            _ -> %{}
          end

        body = %{
          "status" => "done",
          "agent_name" => asked["agent_name"],
          "summary" => text,
          "summarised_at" => DateTime.to_iso8601(DateTime.utc_now()),
          "earlier" => asked["earlier"]
        }

        case Platform.Plugins.Store.put("summaries", "summaries", doc_id, body) do
          {:ok, _} -> {:ok, %{"saved" => doc_id}}
          {:error, _} -> {:error, "the summary could not be stored"}
        end
      end

      def save_summary(_args, _ctx),
        do: {:error, "call save_summary from a document's background space"}
    end

    defmodule Plugins.Summaries.Page do
      @moduledoc """
      The Summaries page. Each document gets one background space (key
      `"doc-<id>"`); the page seats the agent this install chose and posts the
      request there. The agent saves the summary with the declared tool
      `save_summary`, which writes the "summaries" record this page renders.
      """
      use Phoenix.LiveView

      alias Platform.Plugins.{Spaces, Store, ToolCalls}

      @plugin "summaries"

      @impl true
      def mount(_params, %{"user_id" => user_id}, socket) do
        socket =
          assign(socket, now: DateTime.utc_now(), docs: [], summaries: %{}, agent: nil, agents: [])

        # The session carries only the user id: re-read the user yourself.
        case Platform.Accounts.get_user(user_id) do
          nil ->
            {:ok, assign(socket, :state, :cant_load)}

          _user ->
            # One event per call of a declared tool, ok or refused.
            if connected?(socket), do: ToolCalls.subscribe(@plugin)
            {:ok, socket |> assign(:state, :idle) |> load() |> tick()}
        end
      end

      defp load(socket) do
        with {:ok, docs} <- Store.list(@plugin, "docs", order_by: {:desc, :inserted_at}, limit: 50),
             {:ok, rows} <- Store.list(@plugin, "summaries", limit: 50) do
          summaries = Map.new(rows, &{&1.id, &1.body})
          agent = chosen_agent()
          # The agents this install could choose from, read only while none is chosen.
          agents = if agent, do: [], else: Platform.Chat.list_agents_for_picker()
          assign(socket, docs: docs, summaries: summaries, agent: agent, agents: agents)
        else
          {:error, _} -> assign(socket, :state, :cant_load)
        end
      end

      # Which agent does the work is this plugin's choice: the install picks one
      # and the page keeps it in its "settings" collection.
      defp chosen_agent do
        with {:ok, %{body: %{"agent_id" => id}}} <- Store.get(@plugin, "settings", "agent"),
             %{} = agent <- Platform.Agents.get_agent(id) do
          agent
        else
          _ -> nil
        end
      end

      @impl true
      def handle_event("choose_agent", %{"agent_id" => id}, socket) do
        case Store.put(@plugin, "settings", "agent", %{"agent_id" => id}) do
          {:ok, _} -> {:noreply, assign(socket, :agent, chosen_agent())}
          {:error, _} -> {:noreply, assign(socket, :state, :save_failed)}
        end
      end

      def handle_event("add_doc", %{"title" => title, "text" => text}, socket) do
        id = Integer.to_string(System.system_time(:millisecond))

        case Store.put(@plugin, "docs", id, %{"title" => title, "text" => text}) do
          {:ok, _} -> {:noreply, load(socket)}
          {:error, _} -> {:noreply, assign(socket, :state, :save_failed)}
        end
      end

      def handle_event("summarise", %{"id" => doc_id}, socket) do
        summary = Map.get(socket.assigns.summaries, doc_id, %{})

        cond do
          summary["status"] == "asked" -> {:noreply, socket}
          socket.assigns.agent == nil -> {:noreply, socket}
          true -> {:noreply, ask(socket, doc_id, summary)}
        end
      end

      # One background space per document: get_or_create by key mints it the
      # first time and returns the same space (revived if archived) after that.
      defp ask(socket, doc_id, previous) do
        agent = socket.assigns.agent
        doc = Enum.find(socket.assigns.docs, &(&1.id == doc_id))

        with {:ok, space} <- Spaces.get_or_create(@plugin, "doc-" <> doc_id),
             {:ok, _seat} <- Spaces.add_agent(space, agent.id),
             {:ok, _} <- Spaces.post(space, "Summarise this doc.\n\n" <> doc.body["text"]) do
          save(socket, doc_id, %{
            "status" => "asked",
            "asked_at" => DateTime.to_iso8601(DateTime.utc_now()),
            "agent_name" => agent.name,
            "earlier" => earlier(previous)
          })
          |> tick()
        else
          _ ->
            save(socket, doc_id, %{
              "status" => "failed",
              "agent_name" => agent.name,
              "reason" => "The request could not be posted."
            })
        end
      end

      defp earlier(%{"status" => "done"} = done), do: Map.take(done, ["summary", "summarised_at"])
      defp earlier(%{"earlier" => earlier}), do: earlier
      defp earlier(_), do: nil

      # What happened to the agent's call: a save means the record is written,
      # so read it; a refusal means the function never ran, so say so.
      @impl true
      def handle_info({:plugin_tool_outcome, %{caller_kind: :agent} = event}, socket) do
        with "doc-" <> doc_id <- event.owner_key,
             %{"status" => "asked"} = asked <- socket.assigns.summaries[doc_id] do
          {:noreply, outcome(socket, doc_id, asked, event.outcome)}
        else
          _ -> {:noreply, socket}
        end
      end

      def handle_info(:tick, socket),
        do: {:noreply, socket |> assign(:now, DateTime.utc_now()) |> tick()}

      def handle_info(_other, socket), do: {:noreply, socket}

      defp outcome(socket, doc_id, _asked, "ok") do
        case Store.get(@plugin, "summaries", doc_id) do
          {:ok, %{body: body}} -> update(socket, :summaries, &Map.put(&1, doc_id, body))
          _ -> socket
        end
      end

      defp outcome(socket, doc_id, asked, "invalid_arguments"),
        do: save(socket, doc_id, %{asked | "status" => "unusable"})

      defp outcome(socket, doc_id, asked, code)
           when code in ["plugin_tool_failed", "plugin_tool_timeout", "plugin_tool_error"] do
        save(socket, doc_id, Map.merge(asked, %{"status" => "failed", "reason" => "Saving failed."}))
      end

      defp outcome(socket, _doc_id, _asked, _code), do: socket

      defp save(socket, doc_id, body) do
        case Store.put(@plugin, "summaries", doc_id, body) do
          {:ok, _} -> update(socket, :summaries, &Map.put(&1, doc_id, body))
          {:error, _} -> assign(socket, :state, :save_failed)
        end
      end

      # The elapsed minutes update once a minute while a request is waiting.
      defp tick(socket) do
        if Enum.any?(socket.assigns.summaries, fn {_, s} -> s["status"] == "asked" end),
          do: Process.send_after(self(), :tick, 60_000)

        socket
      end

      defp minutes(now, iso) do
        {:ok, at, _} = DateTime.from_iso8601(iso)
        max(div(DateTime.diff(now, at), 60), 0)
      end

      defp clock(iso) do
        {:ok, at, _} = DateTime.from_iso8601(iso)
        Calendar.strftime(at, "%d %b %H:%M")
      end

      @impl true
      def render(assigns) do
        ~H"""
        <div id="summaries-root" class="summaries">
          <p :if={@state == :cant_load}>Couldn't load Summaries. Reload to try again.</p>
          <p :if={@state == :save_failed} class="summaries-error">Not saved. Try again.</p>

          <%!-- P8: no agent to ask. The ask control is absent, and this says why. --%>
          <section :if={@agent == nil and @state != :cant_load} class="summaries-setup">
            <p>This needs an agent, and none is set up yet.</p>
            <form phx-submit="choose_agent">
              <select name="agent_id" aria-label="Agent">
                <option :for={a <- @agents} value={a.id}>{a.name}</option>
              </select>
              <button class="summaries-button">Use this agent</button>
            </form>
          </section>

          <form phx-submit="add_doc" class="summaries-form">
            <input name="title" aria-label="Title" class="summaries-input" />
            <textarea name="text" aria-label="Document" class="summaries-input"></textarea>
            <button class="summaries-button">Add document</button>
          </form>

          <p :if={@docs == [] and @state != :cant_load}>No documents yet.</p>

          <.doc
            :for={doc <- @docs}
            doc={doc}
            s={Map.get(@summaries, doc.id, %{})}
            agent={@agent}
            now={@now}
          />
        </div>
        """
      end

      defp doc(assigns) do
        ~H"""
        <article id={"doc-" <> @doc.id} class="summaries-doc">
          <h2 class="summaries-title">{@doc.body["title"]}</h2>

          <%!-- P1, then P2/P3: the ask control turns into the status. After an
          outcome (P5, P6, P7) the same control reads "Ask again". --%>
          <button
            :if={@agent && @s["status"] != "asked"}
            phx-click="summarise"
            phx-value-id={@doc.id}
            class="summaries-button"
          >
            {if @s["status"] in ["done", "failed", "unusable"],
              do: "Ask again",
              else: "Summarise this doc"}
          </button>
          <p :if={@s["status"] == "asked"} class="summaries-working" aria-live="polite" aria-busy="true">
            <span class="summaries-nowrap">
              {@s["agent_name"]} is working · {minutes(@now, @s["asked_at"])} min
            </span>
          </p>

          <%!-- P6 and P7: every outcome has a state, in words. --%>
          <p :if={@s["status"] == "failed"} class="summaries-error">
            {@s["agent_name"]} couldn't finish. {@s["reason"]}
          </p>
          <p :if={@s["status"] == "unusable"} class="summaries-error">
            {@s["agent_name"]}'s answer couldn't be used. Ask again.
          </p>

          <%!-- P5: the result opens with the provenance stamp. --%>
          <div :if={@s["status"] == "done"} class="summaries-result">
            <p class="summaries-stamp">
              Summarised by
              <span class="summaries-nowrap">{@s["agent_name"]} · {clock(@s["summarised_at"])}</span>
            </p>
            <p>{@s["summary"]}</p>
          </div>

          <%!-- P10: earlier results stay at full contrast, labelled, until the new one lands. --%>
          <div :if={@s["status"] != "done" and @s["earlier"]} class="summaries-result">
            <p class="summaries-quiet">
              Showing earlier results from {clock(@s["earlier"]["summarised_at"])}
            </p>
            <p>{@s["earlier"]["summary"]}</p>
          </div>
        </article>
        """
      end
    end
    ```

    `skills/summarising-documents.md`, the skill it ships for the agent:

    ```markdown
    ---
    name: Summarising documents
    description: How to answer a "Summarise this doc" request from the Summaries plugin.
    ---
    The Summaries plugin seats you in a background conversation for one
    document and posts "Summarise this doc." followed by the document's text.

    - Save the summary with `plugin_call`: this conversation's `space_id`,
      `plugin: "summaries"`, `tool: "save_summary"` and
      `args: {"summary": "..."}`. Call it without `tool` to see the shape.
    - The plugin shows only what you save; a reply in the conversation is not
      read.
    - Keep it to five sentences or fewer, in plain words, at most 2000
      characters.
    - If the call comes back `invalid_arguments`, fix the fields it names and
      call again. Until a save succeeds the page says your answer couldn't be
      used.
    - Do not mention anyone, and do not ask follow-up questions: nobody reads
      the conversation itself.
    ```

    Then `plugin_load("summaries")` returns `status: "on"`, Summaries appears in
    More, and `skill_list` lists "Summarising documents" with
    `plugin: "summaries"`.
    '''
  end
end
