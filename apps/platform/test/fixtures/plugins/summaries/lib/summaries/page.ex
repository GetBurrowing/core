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
