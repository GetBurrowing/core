defmodule Plugins.Briefs.Page do
  @moduledoc """
  The Briefs page at `/m/briefs`.

  A person types a topic and presses `Research this`. The page mints one
  background space per brief (key: the brief id), seats the agent this
  install chose, and posts the topic there. The agent saves its result with
  the declared tool `save_brief`; the page renders ONLY from records
  (`briefs` for results, `asks` for the ask's state), never from the
  conversation.

  How it learns what happened: `Platform.Plugins.ToolCalls.subscribe/1`
  delivers one `{:plugin_tool_outcome, ...}` event per declared-tool call. A
  save (`ok`) shows the results; `invalid_arguments` shows that the answer
  couldn't be used; a failed or timed-out call shows that the agent couldn't
  finish. If no save arrives within 15 minutes, the page's own timer shows
  that the agent couldn't finish, so the page never stays "working". A later
  save for an ask that already finished re-reads that brief, so the open page
  matches a reload.

  A person's edit goes through the SAME tool and validation:
  `ToolCalls.invoke("briefs", "save_brief", args, %{kind: :person, ...})`.
  The page never writes a brief record itself.
  """
  use Phoenix.LiveView

  alias Platform.Plugins.{Spaces, ToolCalls}
  alias Plugins.Briefs.Data

  @plugin "briefs"
  @give_up_minutes 15
  @still_working_minutes 5

  @impl true
  def mount(_params, %{"user_id" => user_id}, socket) do
    socket =
      assign(socket,
        now: DateTime.utc_now(),
        user: nil,
        agent: nil,
        agents: [],
        asks: [],
        briefs: %{},
        editing: nil,
        edit_error: nil,
        state: :idle
      )

    # The session carries only the user id: re-read the user yourself.
    case Platform.Accounts.get_user(user_id) do
      nil ->
        {:ok, assign(socket, :state, :cant_load)}

      user ->
        if connected?(socket), do: ToolCalls.subscribe(@plugin)
        {:ok, socket |> assign(:user, user) |> load() |> listen() |> tick()}
    end
  end

  defp load(socket) do
    with {:ok, asks} <- Data.list_asks(),
         {:ok, briefs} <- Data.list_briefs() do
      agent = chosen_agent()
      agents = if agent, do: [], else: Platform.Chat.list_agents_for_picker()
      assign(socket, asks: asks, briefs: briefs, agent: agent, agents: agents)
    else
      _ -> assign(socket, :state, :cant_load)
    end
  end

  defp chosen_agent do
    case Data.agent_id() do
      id when is_binary(id) -> Platform.Agents.get_agent(id)
      _ -> nil
    end
  end

  # Listen to the space of every brief still waiting, so the agent's first
  # message there turns "waiting to start" into "is working".
  defp listen(socket) do
    if connected?(socket) do
      for {id, %{"status" => status}} <- socket.assigns.asks, status in ["asked", "working"] do
        case Spaces.get(@plugin, id) do
          nil -> :ok
          space -> Spaces.subscribe(space)
        end
      end
    end

    socket
  end

  # ── Events ────────────────────────────────────────────────────────────

  @impl true
  def handle_event("choose_agent", %{"agent_id" => id}, socket) do
    case Data.put_agent(id) do
      {:ok, _} -> {:noreply, load(socket)}
      {:error, _} -> {:noreply, assign(socket, :state, :save_failed)}
    end
  end

  def handle_event("ask", %{"topic" => topic}, socket) do
    topic = String.trim(topic)

    if topic == "" or socket.assigns.agent == nil do
      {:noreply, socket}
    else
      id = "brief-" <> Integer.to_string(System.system_time(:millisecond))
      {:noreply, start(socket, id, topic)}
    end
  end

  def handle_event("ask_again", %{"id" => id}, socket) do
    case ask(socket, id) do
      %{"status" => status} when status in ["asked", "working"] -> {:noreply, socket}
      %{"topic" => topic} when socket.assigns.agent != nil -> {:noreply, start(socket, id, topic)}
      _ -> {:noreply, socket}
    end
  end

  # The status control stays focusable while an ask runs; presses do nothing.
  def handle_event("busy", _params, socket), do: {:noreply, socket}

  def handle_event("edit", %{"id" => id}, socket),
    do: {:noreply, assign(socket, editing: id, edit_error: nil)}

  def handle_event("cancel_edit", _params, socket),
    do: {:noreply, assign(socket, editing: nil, edit_error: nil)}

  def handle_event("save_edit", %{"brief_id" => id, "summary" => summary}, socket) do
    brief = Map.get(socket.assigns.briefs, id, %{})

    args = %{
      "summary" => summary,
      "key_points" => brief["key_points"] || [],
      "sources" => brief["sources"] || []
    }

    caller = %{kind: :person, user_id: socket.assigns.user.id, owner_key: id}

    case ToolCalls.invoke(@plugin, "save_brief", args, caller) do
      {:ok, _} ->
        {:noreply, socket |> reload_brief(id) |> assign(editing: nil, edit_error: nil)}

      {:error, %{code: "invalid_arguments", fields: fields}} ->
        {:noreply, assign(socket, edit_error: "Not saved: " <> Enum.join(fields, "; "))}

      {:error, %{error: message}} ->
        {:noreply, assign(socket, edit_error: "Not saved: " <> message)}
    end
  end

  # One background space per brief: get_or_create mints it the first time
  # and returns the same space after that.
  defp start(socket, id, topic) do
    agent = socket.assigns.agent

    with {:ok, space} <- Spaces.get_or_create(@plugin, id, name: "Brief: " <> topic),
         {:ok, seat} <- Spaces.add_agent(space, agent.id),
         :ok <- Spaces.subscribe(space),
         {:ok, _} <- Spaces.post(space, request_text(space, topic)) do
      save_ask(socket, id, %{
        "topic" => topic,
        "status" => "asked",
        "asked_at" => iso_now(),
        "agent_id" => agent.id,
        "agent_name" => agent.name,
        "participant_id" => seat.id
      })
      |> tick()
    else
      _ ->
        save_ask(socket, id, %{
          "topic" => topic,
          "status" => "failed",
          "agent_name" => agent.name,
          "reason" => "The request could not be posted."
        })
    end
  end

  defp request_text(space, topic) do
    "Research this topic and save a brief with the Briefs plugin's save_brief tool " <>
      "(plugin_call with space_id #{space.id} and plugin \"briefs\"; call it without a " <>
      "tool first to see the input shape).\n\nTopic: " <> topic
  end

  # ── What happened ─────────────────────────────────────────────────────

  @impl true
  def handle_info({:plugin_tool_outcome, %{caller_kind: :agent, owner_key: id} = o}, socket)
      when is_binary(id) do
    case ask(socket, id) do
      %{"status" => status} = ask when status in ["asked", "working"] ->
        {:noreply, outcome(socket, id, ask, o)}

      %{} ->
        {:noreply, settled(socket, id, o)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_info({:new_message, %{participant_id: author}}, socket) do
    case Enum.find(socket.assigns.asks, fn {_id, a} ->
           a["status"] == "asked" and a["participant_id"] == author
         end) do
      {id, ask} -> {:noreply, save_ask(socket, id, Map.put(ask, "status", "working"))}
      nil -> {:noreply, socket}
    end
  end

  def handle_info(:tick, socket) do
    socket = assign(socket, :now, DateTime.utc_now())

    socket =
      Enum.reduce(socket.assigns.asks, socket, fn {id, ask}, acc ->
        if ask["status"] in ["asked", "working"] and
             minutes(acc.assigns.now, ask["asked_at"]) >= @give_up_minutes do
          save_ask(
            acc,
            id,
            Map.merge(ask, %{
              "status" => "failed",
              "reason" => "No brief was saved within #{@give_up_minutes} minutes."
            })
          )
        else
          acc
        end
      end)

    {:noreply, tick(socket)}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  defp outcome(socket, id, ask, %{outcome: "ok", tool: "save_brief"}),
    do: socket |> reload_brief(id) |> save_ask(id, Map.put(ask, "status", "done"))

  defp outcome(socket, id, %{"status" => "asked"} = ask, %{outcome: "ok"}),
    do: save_ask(socket, id, Map.put(ask, "status", "working"))

  defp outcome(socket, id, ask, %{outcome: "invalid_arguments"}),
    do: save_ask(socket, id, Map.put(ask, "status", "unusable"))

  defp outcome(socket, id, ask, %{outcome: code})
       when code in ["plugin_tool_failed", "plugin_tool_timeout", "plugin_tool_error"] do
    save_ask(socket, id, Map.merge(ask, %{"status" => "failed", "reason" => reason(code)}))
  end

  defp outcome(socket, _id, _ask, _other), do: socket

  # An ask that already finished: a later save re-reads that brief (what a
  # reload would show); anything else leaves the ask's status alone.
  defp settled(socket, id, %{outcome: "ok", tool: "save_brief"}), do: reload_brief(socket, id)
  defp settled(socket, _id, _o), do: socket

  defp reason("plugin_tool_timeout"), do: "Saving the brief took too long."
  defp reason(_code), do: "Saving the brief failed."

  defp reload_brief(socket, id) do
    case Data.brief(id) do
      nil -> socket
      body -> update(socket, :briefs, &Map.put(&1, id, body))
    end
  end

  defp save_ask(socket, id, body) do
    case Data.put_ask(id, body) do
      {:ok, _} ->
        asks =
          if List.keymember?(socket.assigns.asks, id, 0),
            do: List.keyreplace(socket.assigns.asks, id, 0, {id, body}),
            else: [{id, body} | socket.assigns.asks]

        assign(socket, :asks, asks)

      {:error, _} ->
        assign(socket, :state, :save_failed)
    end
  end

  defp ask(socket, id) do
    case List.keyfind(socket.assigns.asks, id, 0) do
      {^id, ask} -> ask
      nil -> nil
    end
  end

  # The elapsed minutes update once a minute while an ask is running.
  defp tick(socket) do
    if connected?(socket) and
         Enum.any?(socket.assigns.asks, fn {_, a} -> a["status"] in ["asked", "working"] end),
       do: Process.send_after(self(), :tick, 60_000)

    socket
  end

  defp still_working_minutes, do: @still_working_minutes

  defp iso_now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp minutes(now, iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> max(div(DateTime.diff(now, at), 60), 0)
      _ -> 0
    end
  end

  defp minutes(_now, _iso), do: 0

  defp clock(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> Calendar.strftime(at, "%H:%M")
      _ -> ""
    end
  end

  defp clock(_), do: ""

  defp day_clock(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> Calendar.strftime(at, "%d %b %H:%M")
      _ -> ""
    end
  end

  defp day_clock(_), do: ""

  # An agent wrote the URL: link only http(s), show anything else as text.
  defp web_url?(url) when is_binary(url),
    do: String.starts_with?(String.downcase(url), ["https://", "http://"])

  defp web_url?(_), do: false

  defp initial(name) when is_binary(name) and name != "", do: String.first(name)
  defp initial(_), do: "?"

  # ── Render ────────────────────────────────────────────────────────────

  @impl true
  def render(assigns) do
    ~H"""
    <div id="briefs-root" class="br-page">
      <h1 class="br-h1">Briefs</h1>
      <p :if={@state == :cant_load} class="br-error">Couldn't load Briefs. Reload to try again.</p>
      <p :if={@state == :save_failed} class="br-error">Not saved. Try again.</p>

      <%!-- P8: no agent to ask. The ask control is absent, and this says why. --%>
      <section :if={@agent == nil and @state != :cant_load} class="br-setup">
        <p>This needs an agent, and none is set up yet.</p>
        <a href="#briefs-agent" class="br-link">Choose an agent</a>
        <form id="briefs-agent" phx-submit="choose_agent" class="br-row">
          <label class="br-label" for="briefs-agent-select">Agent</label>
          <select id="briefs-agent-select" name="agent_id" class="br-input">
            <option :for={a <- @agents} value={a.id}>{a.name}</option>
          </select>
          <button class="br-button">Use this agent</button>
        </form>
      </section>

      <%!-- P1: the ask control, filled primary. --%>
      <form :if={@agent} id="briefs-ask" phx-submit="ask" class="br-row">
        <label class="br-label" for="briefs-topic">Topic</label>
        <input id="briefs-topic" name="topic" class="br-input" required maxlength="300" />
        <button class="br-button">Research this</button>
      </form>

      <p :if={@asks == [] and @state != :cant_load} class="br-quiet">No briefs yet.</p>

      <.brief
        :for={{id, a} <- @asks}
        id={id}
        a={a}
        b={Map.get(@briefs, id)}
        agent={@agent}
        now={@now}
        editing={@editing == id}
        edit_error={@edit_error}
      />
    </div>
    """
  end

  defp brief(assigns) do
    assigns = assign(assigns, :running, assigns.a["status"] in ["asked", "working"])

    ~H"""
    <article id={@id} class="br-brief">
      <h2 class="br-topic">{@a["topic"]}</h2>

      <%!-- P2, P3: the ask control turns into the status. It stays focusable,
      announces once, and ignores presses. --%>
      <div aria-live="polite" class="br-live">
        <button
          :if={@running}
          type="button"
          phx-click="busy"
          aria-disabled="true"
          aria-busy="true"
          class={["br-status", @a["status"] == "working" && "br-working"]}
        >
          <span :if={@a["status"] == "asked"} class="br-nowrap">
            Asked {@a["agent_name"]} · waiting to start
          </span>
          <span :if={@a["status"] == "working"} class="br-nowrap">
            <span class="br-avatar" aria-hidden="true">{initial(@a["agent_name"])}</span>
            {@a["agent_name"]} is working · {minutes(@now, @a["asked_at"])} min
          </span>
        </button>
        <span :if={@a["status"] == "done"} class="br-sr">Results ready</span>
        <%!-- P6 and P7: every outcome has a state, in words. --%>
        <p :if={@a["status"] == "failed"} class="br-error">
          {@a["agent_name"]} couldn't finish. {@a["reason"]}
        </p>
        <p :if={@a["status"] == "unusable"} class="br-error">
          {@a["agent_name"]}'s answer couldn't be used. Ask again.
        </p>
      </div>

      <%!-- P4: taking longer than expected. Asks live in records, so leaving is safe. --%>
      <p
        :if={@running and minutes(@now, @a["asked_at"]) >= still_working_minutes()}
        class="br-quiet"
      >
        Still working. You can leave; results will be here when you come back.
      </p>


      <div :if={@b} class="br-result">
        <%!-- P10: earlier results stay at full contrast, labelled, until the new ones land. --%>
        <p :if={@running} class="br-quiet">
          Showing earlier results from {day_clock(@b["saved_at"])}
        </p>
        <%!-- P5: results open with the provenance stamp; an edit extends its trail. --%>
        <p :if={not @running} class="br-stamp">
          <span class="br-avatar" aria-hidden="true">{initial(@b["agent_name"])}</span>
          Researched by
          <span class="br-nowrap">{@b["agent_name"]} · {clock(@b["researched_at"])}</span>
          <span :if={@b["edited_by"]} class="br-nowrap">
            · edited by {@b["edited_by"]} · {clock(@b["edited_at"])}
          </span>
        </p>

        <%!-- The agent's summary is markdown, drawn by the plugin kit in reading
             density. The page's h1 and the topic's h2 sit above it, so the
             agent's `#` becomes h3. The block's inside is core's to style. --%>
        <Platform.Plugins.Kit.markdown
          :if={not @editing}
          text={@b["summary"]}
          density={:reading}
          heading_level={2}
          class="br-summary"
        />
        <form :if={@editing} phx-submit="save_edit" class="br-edit">
          <input type="hidden" name="brief_id" value={@id} />
          <label class="br-label" for={"edit-" <> @id}>Summary</label>
          <textarea id={"edit-" <> @id} name="summary" class="br-input" rows="5">{@b["summary"]}</textarea>
          <p :if={@edit_error} class="br-error">{@edit_error}</p>
          <div class="br-row">
            <button class="br-button">Save summary</button>
            <button type="button" phx-click="cancel_edit" class="br-plain">Cancel</button>
          </div>
        </form>

        <h3 class="br-h3">Key points</h3>
        <ul class="br-list">
          <li :for={point <- @b["key_points"] || []}>{point}</li>
        </ul>

        <h3 :if={(@b["sources"] || []) != []} class="br-h3">Sources</h3>
        <ul :if={(@b["sources"] || []) != []} class="br-list">
          <li :for={s <- @b["sources"]}>
            <a
              :if={web_url?(s["url"])}
              href={s["url"]}
              class="br-link"
              rel="noopener noreferrer"
              target="_blank"
            >
              {s["title"]}
            </a>
            <span :if={not web_url?(s["url"])}>{s["title"]} ({s["url"]})</span>
          </li>
        </ul>

        <button
          :if={not @running and not @editing}
          type="button"
          phx-click="edit"
          phx-value-id={@id}
          class="br-plain"
        >
          Edit summary
        </button>
      </div>

      <%!-- After any outcome the same control reads Ask again, under the results. --%>
      <button
        :if={not @running and @agent}
        type="button"
        phx-click="ask_again"
        phx-value-id={@id}
        class="br-button"
      >
        Ask again
      </button>
    </article>
    """
  end
end
