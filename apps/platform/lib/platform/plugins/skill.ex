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
  six visual-rule headings.

  Seeded skills are insert-only, so an install that already has the skill
  keeps its old body when this one changes (`0065-runtime-plugins.md § 9. Contract stability`, recorded
  follow-up).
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
        "versions, shipping JS and CSS, what is forbidden, and the six visual rules."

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
    - `inbox_kinds/0`: inbox item kinds the plugin emits. `def inbox_kinds, do: []`
    - `telemetry_handlers/0`: declared but no reader exists yet; implementing it has no effect. `def telemetry_handlers, do: []`
    - `roles/0`: agent roles with their responsibility keys. `def roles, do: []`
    - `responsibility_providers/0`: responsibility features and their handler modules. `def responsibility_providers, do: []`
    - `prompt_templates/0`: prompt template descriptors, inserted when their slug has no row. `def prompt_templates, do: []`
    - `briefing_sections/0`: sections of the daily briefing. `def briefing_sections, do: []`
    - `calendar_day_entries/4`: page-only entries on the calendar for the viewer's window. `def calendar_day_entries(_user_id, _from, _to, _zone), do: []`
    - `claims_space_goal?/1`: `true` for a chat space whose goal the plugin drives; must not raise. `def claims_space_goal?(_space_id), do: false`
    - `version/0`: the version string the admin's Plugins page shows. `def version, do: "1.0.0"`
    - `children/0`: child specs core supervises for the plugin (one supervisor per plugin); a raise or failed start switches the plugin off. `def children, do: []`
    - `collections/0`: the record collections the plugin keeps in `Platform.Plugins.Store` (see below). `def collections, do: []`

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
    - Writing anywhere but your own store records: no `Platform.Repo` writes, no
      raw SQL, no other plugin's records, no files outside your folder.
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
    '''
  end
end
