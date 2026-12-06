defmodule Platform.Plugins.PrototypeSkill do
  @moduledoc """
  The body of the seeded skill "Turning a prototype into a plugin"
  (`0065-runtime-plugins.md`, task 01a246ee stages 1 and 3).

  It is a recipe that sits on top of "Writing a runtime plugin"
  (`Platform.Plugins.Skill`): it says in what order to read a published
  prototype and turn its screens, mocked data and buttons into a runtime
  plugin, and it points at the authoring skill's sections for the contract
  instead of restating it. Its "Agent work" section (stage 3) orders the
  background-space calls of `0065-runtime-plugins.md § 11. Background spaces and bundled skills (task 01a246e2, 2026-12-05)` and its worked
  example, the Practice coach, is the `test/fixtures/plugins/practice`
  fixture byte for byte.

  `Platform.Skills.seed_defaults/0` inserts it from `do_default_skills/0`;
  migration `20261205190000_seed_prototype_to_plugin_skill` calls
  `seed_defaults/0` so an existing install gains it. The row is owned by
  `core` while nobody has edited it (task 01a246ee stage 2), so
  `Platform.Skills.refresh_core_defaults/0` brings it up to this body;
  migration `20261205220000_refresh_core_skills_for_prototype_skill` claims
  it on installs that ran the owner-column migration first. An edited row is
  the org's and keeps its text. It lives in a
  module so `test/platform/plugins/prototype_skill_contract_test.exs` can
  read it: every tool, `Module.fun/arity` and authoring-skill section it
  names must exist.

  A changed body reaches existing installs only through a migration that
  calls `Platform.Skills.refresh_core_defaults/0`;
  `test/platform/skills/seeded_refresh_test.exs` holds the hash of the
  shipped text and the version of the migration that last refreshed it, and
  fails when the body changes without both.
  """

  @doc "The skill's name."
  @spec name() :: String.t()
  def name, do: "Turning a prototype into a plugin"

  @doc "The skill's one-line description."
  @spec description() :: String.t()
  def description,
    do:
      "How to turn a published prototype into a runtime plugin: read its source, " <>
        "inventory its screens, mocked data and actions, map them to collections, " <>
        "pages and handlers, and prove the result loads. Builds on Writing a runtime plugin."

  @doc "The skill's markdown body."
  @spec body() :: String.t()
  def body do
    ~S'''
    # Turning a prototype into a plugin

    A prototype shows what a feature looks like; a runtime plugin makes it real
    inside the app, with stored data and working buttons. This skill is the
    order of work for getting from one to the other.

    **A runtime plugin runs with core's full authority**, exactly as the opening
    of Writing a runtime plugin and its section "What is forbidden" say. Where
    the code came from changes nothing: a plugin converted from a prototype is
    new code, and loading it is the same decision as loading any other plugin.

    The example used throughout is a small "Reading list" prototype: a list
    screen of books, a detail screen for one book, and an add button. Its books
    are a hard-coded array in `app.js`.

    ## Before you start

    Read the skill "Writing a runtime plugin" first, all of it. This skill
    refers to it for the contract and never repeats it: callbacks, folder
    layout, the namespace rule, the record store, shipping JavaScript and CSS,
    loading, and what is forbidden all live there. When the two seem to
    disagree, the authoring skill wins.

    ## Read the prototype

    1. Find it. Call `canvas_get` with mode full on the canvas that shows it and
       look for one of two nodes:
       - a prototype node, `{"type": "prototype", "props": {"prototype_id": "...", "version": 3}}`:
         a published multi-file bundle (no version prop means it follows the
         latest version);
       - a scripted embed node, `{"type": "embed", "props": {"scripts": true, "srcdoc": "...", "prototype_ref": {...}}}`:
         a single-file prototype whose whole HTML is the srcdoc.
    2. List its versions with `prototype_versions`.
    3. Read its files with `prototype_files`: without a path it returns the
       version's file list; with a path, that file's text. Images and fonts
       come back as metadata only.
    4. Pin the version you convert and write it down (prototype id and
       version number). If someone publishes a newer version mid-way, you are
       still converting the one you read.

    For the Reading list: the file list shows `index.html`, `app.js` and
    `app.css`; `app.js` holds the array of books and the click handlers.

    ## Inventory

    Before writing any plugin code, write a table with one row per item:

    | Kind | Item | Notes |
    | --- | --- | --- |
    | screen | each screen | what it shows |
    | navigation | each move between screens | what triggers it |
    | data | each piece of data shown | where the prototype gets it |
    | action | each button, form and gesture | what it changes |
    | mocked | each thing that is faked | mark it data, action or agent work |

    Mocked things are hard-coded lists, fake timers, canned AI replies, and
    buttons that only change what is on screen. Every mocked item is marked as
    data (it becomes records), action (it becomes a handler) or agent work (an
    agent must produce it).

    For the Reading list: two screens (list, detail); navigation from a row to
    its detail and back; the books array is mocked data; "Add book" is a
    mocked action (it pushes to the array and is lost on reload); a canned
    "Summary" paragraph on the detail screen is mocked agent work.

    ## Data

    Each mocked list or object becomes plugin records with a versioned shape.
    The mechanics (declaring a collection, its schema, its version and its
    upgrade steps, and what `Platform.Plugins.Store.put/4` returns) are in the
    section "Collections, schemas, versions and upgrade steps" of Writing a
    runtime plugin.

    Rule of thumb: one collection per kind of thing that has its own lifecycle
    or list screen; fields of the same thing stay in one record; never one
    collection per screen.

    For the Reading list: one `books` collection. The list screen and the
    detail screen both read it; title, author and a finished flag are fields of
    one book record, not three collections.

    ## Pages

    Prototype screens become the plugin's live pages, and the plugin gets its
    own entry in More (section "Showing up in More"). Keep the prototype's
    layout, but map every raw colour and font in it to core's colour and font
    settings (the CSS custom properties Rule zero lists), because prototypes
    usually hard-code them.

    Then follow the authoring skill's visual rules, one section each, instead
    of copying the prototype's look as-is:

    - section "Rule zero: style only with core CSS custom properties"
    - section "Rule 1: use the slots by meaning"
    - section "Rule 2: status is never colour-only"
    - section "Rule 3: truncation order, in plain CSS"
    - section "Rule 4: the state checklist"
    - section "Rule 5: look first-class in More"

    A prototype usually draws only the happy path. Rule 4's states (empty,
    loading, can't load, saving, save failed, and the rest) are yours to add.

    For the Reading list: the list screen and the detail screen become one
    page with a list view and a detail view; the empty state is one line and
    the "Add book" button.

    ## Actions

    Each mocked button becomes a real handler that writes records. For each
    one, decide two things and write them down:

    - Who may see the page: the permission on the live page and on its rail
      item (section "Showing up in More").
    - Who may act: check it in the event handler, on the server, before
      writing. A hidden button is not a permission check; anyone who can open
      the page can send the event.

    For the Reading list: "Add book" writes a new `books` record and the list
    re-reads the collection; "Mark finished" updates that one record. Both
    are open to anyone who can open the page, and the handler says so.

    ## Agent work

    Every item you marked agent work is done by an agent in a **background
    space**: a conversation your plugin mints for itself, outside Chat. The
    calls are in section "Background spaces" and section "Working with agents"
    of Writing a runtime plugin; this is the order to use them in.

    1. **One space per record, or one per operation.** Use one space per
       record when the conversation belongs to one item and someone may want it
       read later: key it by the record's id. Use one space per operation when
       each ask stands on its own: key it by an id you mint for that ask. Start
       every key with the kind of thing it belongs to (`plan-<id>`,
       `ask-<id>`) so two kinds can never collide. Keys are your plugin's own,
       1 to 200 bytes. `Platform.Plugins.Spaces.get_or_create/3` with the same
       key always returns the same space, and revives it if it was archived.
    2. **Which agent, and who chooses.** Core defines no agent role,
       assignment or result format. Which agent sits in the space, and who
       picks it (the install once, the person who writes the record, or your
       own code), is your plugin's choice; keep that choice in your records.
       Seat the agent with `Platform.Plugins.Spaces.add_agent/2`.
    3. **The request.** Post it with `Platform.Plugins.Spaces.post/3`. Say what
       you want and include every piece of data the agent needs: it reads
       nothing else of yours.
    4. **Waiting.** While the page is open,
       `Platform.Plugins.Spaces.subscribe/1` delivers the reply to your page as
       `{:new_message, message}`. A reply that lands while nobody has the page
       open is read with `Platform.Plugins.Spaces.messages/2` the next time the
       page loads. Match a reply to the request it answers: keep the id of
       the message `Platform.Plugins.Spaces.post/3` returned, and take the
       first message after it whose `participant_id` is the seat `add_agent`
       returned. The agent's seat is the same on every ask, so its answer to
       an earlier ask is still in the space and must not count. Use one test
       for both paths.
    5. **Store the answer.** Turn the reply into a record of your own, with its
       provenance (which agent, and when), and render that record. Your page
       never re-reads the conversation to draw itself.
    6. **Waiting, failed and nobody answering.** Every state an ask can be in
       is drawn exactly as section "Rule 6: agent work stays visible, and
       conversations stay background" says. Follow it; do not invent your own
       states.
    7. **Bundle a skill.** Ship a file in `skills/` (section "Bundling
       skills") that tells the agent what the request means and the exact shape
       to answer in. Your plugin defines that shape and parses it; core does
       not.
    8. **Never link into Chat.** A background space never appears in the Chat
       sidebar, search or notifications. Show what people need on your own
       page.

    **Hidden is not a security boundary.** A background space is hidden from
    people surfaces only. Your plugin runs with core's full authority (section
    "What is forbidden"), and so does every other plugin: any of them can read
    any background space. Keep nothing there that every plugin may not read.

    **Work on a schedule.** Core has no scheduling callback for plugins. A
    process from `children/0` could keep a timer, but it runs on every core
    node of a clustered install and loses its clock on restart, so a timed ask
    could go out twice or never; a job queue writes to the database, which
    section "What is forbidden" rules out. Do agent work on request, and list
    anything the prototype ran on a schedule under what was left out on purpose.

    For the Reading list: the canned "Summary" becomes one background space per
    book (key `book-<id>`), the agent the install picks, and one record per
    book in a collection of its own, which the detail view renders under the
    provenance stamp.

    ## Proving it

    1. Write the files with `plugin_write_file` and call `plugin_load`.
    2. If it fails, read the error and fix the files it names (section
       "Loading and reading the error").
    3. Walk every screen and every action in your inventory on the loaded
       plugin, including each Rule 4 state you can reach, at desktop and phone
       width.
    4. Write the list of what was left out on purpose, with a reason for each
       (for example: a check-in the prototype ran on a timer, see "Work on a
       schedule"; a sort order the prototype showed but nobody uses). Put it where the person who asked
       for the conversion will read it.

    ## Worked example: a Practice coach

    A "Practice" prototype shows a list of practice plans, each with an "Ask
    the coach" button that fills in a canned answer, and a note that the coach
    also checks in every Monday. The inventory: one screen; plans are mocked
    data; adding a plan is a mocked action; the coach's answer and the Monday
    check-in are mocked agent work.

    The plugin, folder `practice`:

    - a `plans` collection (title, goal, and the coach the plan's author picked
      from the install's agents) and an `advice` collection, one record per
      plan keyed by the plan's id;
    - one background space per plan, key `plan-<plan id>`, because the
      conversation belongs to that plan and stays readable later;
    - `Ask the coach` seats the plan's coach, posts the plan, and turns the
      coach's reply into the plan's `advice` record, shown on the page under
      `Advised by <agent> · <time>` and never in the Chat sidebar;
    - a bundled skill that asks for one to three lines starting with "- ",
      which is the shape the page parses.

    `lib/practice/extension.ex` and `lib/practice/page.ex`:

    ```elixir
    defmodule Plugins.Practice.Extension do
      @moduledoc """
      Practice: practice plans, each with a coach agent its author picked. The
      coach answers in a background space of its own per plan, keyed by the
      plan's record id.
      """
      @behaviour Platform.Extension

      # Required callbacks: Practice contributes nothing to these.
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
            module: "practice",
            permissions: [],
            rail: [%{key: :practice, permission: "inbox.read"}]
          }
        ]
      end

      @impl true
      def rail_items do
        [
          %{
            key: :practice,
            label: "Practice",
            path: "/m/practice",
            hero_icon: "hero-academic-cap",
            cluster: :working,
            root_only?: false
          }
        ]
      end

      @impl true
      def live_pages do
        [
          %{
            prefix: "practice",
            live_view: Plugins.Practice.Page,
            title: "Practice",
            module: :practice,
            permission: "inbox.read"
          }
        ]
      end

      # "plans": a title, a goal and the coach its author picked.
      # "advice": one record per plan, keyed by the plan's id, holding the ask
      # and the coach's latest answer with its provenance.
      @impl true
      def collections do
        [
          %{
            name: "plans",
            version: 1,
            schema: %{
              "type" => "object",
              "required" => ["title", "goal", "coach_id"],
              "properties" => %{
                "title" => %{"type" => "string"},
                "goal" => %{"type" => "string"},
                "coach_id" => %{"type" => "string"}
              }
            },
            upgrades: %{}
          },
          %{
            name: "advice",
            version: 1,
            schema: %{
              "type" => "object",
              "required" => ["status"],
              "properties" => %{
                "status" => %{"enum" => ["asked", "done", "failed", "unusable"]}
              }
            },
            upgrades: %{}
          }
        ]
      end
    end

    defmodule Plugins.Practice.Page do
      @moduledoc """
      The Practice page. Each plan gets one background space (key
      `"plan-<id>"`); "Ask the coach" seats the plan's coach there, posts the
      plan and turns the coach's reply into an "advice" record shown here.
      """
      use Phoenix.LiveView

      alias Platform.Plugins.{Spaces, Store}

      @plugin "practice"

      @impl true
      def mount(_params, %{"user_id" => user_id}, socket) do
        socket = assign(socket, now: DateTime.utc_now(), plans: [], advice: %{}, coaches: %{})

        # The session carries only the user id: re-read the user yourself.
        case Platform.Accounts.get_user(user_id) do
          nil -> {:ok, assign(socket, :state, :cant_load)}
          _user -> {:ok, socket |> assign(:state, :idle) |> load()}
        end
      end

      defp load(socket) do
        with {:ok, plans} <- Store.list(@plugin, "plans", order_by: {:desc, :inserted_at}, limit: 50),
             {:ok, rows} <- Store.list(@plugin, "advice", limit: 50) do
          # Which agent coaches a plan is this plugin's choice: the person who
          # writes the plan picks one from the install's agents.
          coaches = Map.new(Platform.Chat.list_agents_for_picker(), &{&1.id, &1})
          advice = Map.new(rows, &{&1.id, &1.body})
          socket = assign(socket, plans: plans, advice: advice, coaches: coaches)
          if connected?(socket), do: catch_up(socket), else: socket
        else
          {:error, _} -> assign(socket, :state, :cant_load)
        end
      end

      # An ask still waiting: listen to its space again, and read a reply that
      # arrived while nobody had the page open.
      defp catch_up(socket) do
        socket.assigns.advice
        |> Enum.filter(fn {_plan_id, a} -> a["status"] == "asked" end)
        |> Enum.reduce(socket, fn {plan_id, _}, acc ->
          case Spaces.get(@plugin, "plan-" <> plan_id) do
            nil ->
              acc

            space ->
              Spaces.subscribe(space)

              case Enum.find(Spaces.messages(space), &reply?(acc, plan_id, &1)) do
                nil -> acc
                reply -> record_reply(acc, plan_id, reply)
              end
          end
        end)
        |> tick()
      end

      # Anyone who can open the page may write a plan and ask its coach.
      @impl true
      def handle_event("add_plan", %{"title" => title, "goal" => goal, "coach_id" => coach}, socket) do
        body = %{"title" => title, "goal" => goal, "coach_id" => coach}

        case Store.put(@plugin, "plans", Ecto.UUID.generate(), body) do
          {:ok, _} -> {:noreply, load(socket)}
          {:error, _} -> {:noreply, assign(socket, :state, :save_failed)}
        end
      end

      def handle_event("ask_coach", %{"id" => plan_id}, socket) do
        plan = Enum.find(socket.assigns.plans, &(&1.id == plan_id))
        previous = Map.get(socket.assigns.advice, plan_id, %{})
        coach = plan && socket.assigns.coaches[plan.body["coach_id"]]

        if coach && previous["status"] != "asked",
          do: {:noreply, ask(socket, plan, coach, previous)},
          else: {:noreply, socket}
      end

      # One background space per plan: get_or_create by key mints it the first
      # time and returns the same space (revived if archived) after that.
      defp ask(socket, plan, coach, previous) do
        text =
          "Coach this practice plan.\n\nTitle: " <>
            plan.body["title"] <> "\nGoal: " <> plan.body["goal"]

        with {:ok, space} <- Spaces.get_or_create(@plugin, "plan-" <> plan.id),
             {:ok, seat} <- Spaces.add_agent(space, coach.id),
             :ok <- Spaces.subscribe(space),
             {:ok, request} <- Spaces.post(space, text) do
          save(socket, plan.id, %{
            "status" => "asked",
            "asked_at" => DateTime.to_iso8601(DateTime.utc_now()),
            "coach_name" => coach.name,
            "participant_id" => seat.id,
            "request_id" => request.id,
            "earlier" => earlier(previous)
          })
          |> tick()
        else
          _ ->
            save(socket, plan.id, %{
              "status" => "failed",
              "coach_name" => coach.name,
              "reason" => "The request could not be posted."
            })
        end
      end

      defp earlier(%{"status" => "done"} = done), do: Map.take(done, ["advice", "advised_at"])
      defp earlier(%{"earlier" => earlier}), do: earlier
      defp earlier(_), do: nil

      # The coach's reply arrives as an ordinary chat event on the space's topic.
      @impl true
      def handle_info({:new_message, message}, socket) do
        case Enum.find(Map.keys(socket.assigns.advice), &reply?(socket, &1, message)) do
          nil -> {:noreply, socket}
          plan_id -> {:noreply, record_reply(socket, plan_id, message)}
        end
      end

      def handle_info(:tick, socket),
        do: {:noreply, socket |> assign(:now, DateTime.utc_now()) |> tick()}

      def handle_info(_other, socket), do: {:noreply, socket}

      # The one test of "this message answers the waiting ask", used both on
      # mount and live. The coach's seat is the same on every ask, so its answer
      # to an earlier ask is still in the space: only a message from that seat
      # posted after this ask's request counts. Message ids sort in the order
      # they were posted.
      defp reply?(socket, plan_id, message) do
        case socket.assigns.advice[plan_id] do
          %{"status" => "asked", "participant_id" => seat, "request_id" => request_id} ->
            message.participant_id == seat and message.id > request_id

          _ ->
            false
        end
      end

      # How the reply becomes data is this plugin's choice (the bundled skill
      # asks for at most three lines starting "- "): an answer with no such line
      # is unusable, otherwise those lines are the advice.
      defp record_reply(socket, plan_id, message) do
        asked = socket.assigns.advice[plan_id]

        steps =
          (message.content || "")
          |> String.split("\n")
          |> Enum.map(&String.trim/1)
          |> Enum.filter(&String.starts_with?(&1, "- "))
          |> Enum.map(&String.trim_leading(&1, "- "))
          |> Enum.take(3)

        body =
          if steps == [],
            do: %{"status" => "unusable", "coach_name" => asked["coach_name"]},
            else: %{
              "status" => "done",
              "coach_name" => asked["coach_name"],
              "advice" => steps,
              "advised_at" => DateTime.to_iso8601(message.inserted_at)
            }

        save(socket, plan_id, Map.put(body, "earlier", asked["earlier"]))
      end

      defp save(socket, plan_id, body) do
        case Store.put(@plugin, "advice", plan_id, body) do
          {:ok, _} -> update(socket, :advice, &Map.put(&1, plan_id, body))
          {:error, _} -> assign(socket, :state, :save_failed)
        end
      end

      # The elapsed minutes update once a minute while an ask is waiting.
      defp tick(socket) do
        if Enum.any?(socket.assigns.advice, fn {_, a} -> a["status"] == "asked" end),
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
        <div id="practice-root" class="practice">
          <p :if={@state == :cant_load}>Couldn't load Practice. Reload to try again.</p>
          <p :if={@state == :save_failed} class="practice-error">Not saved. Try again.</p>

          <%!-- No agent to ask: no coach can be picked, and this says why. --%>
          <p :if={@coaches == %{} and @state != :cant_load}>
            This needs an agent, and none is set up yet.
          </p>

          <form :if={@coaches != %{}} phx-submit="add_plan" class="practice-form">
            <input name="title" aria-label="Title" class="practice-input" />
            <textarea name="goal" aria-label="Goal" class="practice-input"></textarea>
            <select name="coach_id" aria-label="Coach">
              <option :for={{id, c} <- @coaches} value={id}>{c.name}</option>
            </select>
            <button class="practice-button">Add plan</button>
          </form>

          <p :if={@plans == [] and @state != :cant_load}>No practice plans yet.</p>

          <.plan
            :for={plan <- @plans}
            plan={plan}
            a={Map.get(@advice, plan.id, %{})}
            coach={@coaches[plan.body["coach_id"]]}
            now={@now}
          />
        </div>
        """
      end

      defp plan(assigns) do
        ~H"""
        <article id={"plan-" <> @plan.id} class="practice-plan">
          <h2 class="practice-title">{@plan.body["title"]}</h2>
          <p>{@plan.body["goal"]}</p>

          <p :if={@coach == nil}>This needs an agent, and none is set up yet.</p>
          <button
            :if={@coach && @a["status"] != "asked"}
            phx-click="ask_coach"
            phx-value-id={@plan.id}
            class="practice-button"
          >
            {if @a["status"] in ["done", "failed", "unusable"], do: "Ask again", else: "Ask the coach"}
          </button>
          <p :if={@a["status"] == "asked"} class="practice-working" aria-live="polite" aria-busy="true">
            <span class="practice-nowrap">
              {@a["coach_name"]} is working · {minutes(@now, @a["asked_at"])} min
            </span>
          </p>

          <p :if={@a["status"] == "failed"} class="practice-error">
            {@a["coach_name"]} couldn't finish. {@a["reason"]}
          </p>
          <p :if={@a["status"] == "unusable"} class="practice-error">
            {@a["coach_name"]}'s answer couldn't be used. Ask again.
          </p>

          <div :if={@a["status"] == "done"} class="practice-result">
            <p class="practice-stamp">
              Advised by
              <span class="practice-nowrap">{@a["coach_name"]} · {clock(@a["advised_at"])}</span>
            </p>
            <ul>
              <li :for={step <- @a["advice"]}>{step}</li>
            </ul>
          </div>

          <div :if={@a["status"] != "done" and @a["earlier"]} class="practice-result">
            <p class="practice-quiet">
              Showing earlier results from {clock(@a["earlier"]["advised_at"])}
            </p>
            <ul>
              <li :for={step <- @a["earlier"]["advice"]}>{step}</li>
            </ul>
          </div>
        </article>
        """
      end
    end
    ```

    `skills/coaching-practice.md`, the skill it ships for the coach:

    ```markdown
    ---
    name: Coaching practice
    description: How to answer a "Coach this practice plan" request from the Practice plugin.
    ---
    The Practice plugin seats you in a background conversation for one
    practice plan and posts "Coach this practice plan." followed by the plan's
    title and goal.

    - Reply once, in that conversation, with one to three next steps, each on
      its own line starting with "- ". The plugin keeps only those lines and
      shows them on its page as your advice.
    - A reply with no line starting with "- " is shown as an answer that
      couldn't be used, so always give at least one step.
    - Keep each step to one sentence, in plain words.
    - Do not mention anyone in your reply, and do not ask follow-up questions:
      nobody reads the conversation itself.
    ```

    Then `plugin_load("practice")` returns `status: "on"`, Practice appears in
    More, and `skill_list` lists "Coaching practice" with `plugin: "practice"`.

    Left out on purpose:

    - **Scheduled check-ins.** Core has no scheduling callback for plugins (see
      "Work on a schedule" above), so the coach answers on request only.
    - **Editing and deleting plans.** The prototype showed neither.
    '''
  end
end
