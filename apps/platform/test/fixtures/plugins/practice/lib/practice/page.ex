defmodule Plugins.Practice.Page do
  @moduledoc """
  The Practice page. Each plan gets one background space (key
  `"plan-<id>"`); "Ask the coach" seats the plan's coach there and posts
  the plan. The coach saves its advice with the declared tool
  `save_advice`, which writes the "advice" record shown here.
  """
  use Phoenix.LiveView

  alias Platform.Plugins.{Spaces, Store, ToolCalls}

  @plugin "practice"

  @impl true
  def mount(_params, %{"user_id" => user_id}, socket) do
    socket = assign(socket, now: DateTime.utc_now(), plans: [], advice: %{}, coaches: %{})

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
    with {:ok, plans} <- Store.list(@plugin, "plans", order_by: {:desc, :inserted_at}, limit: 50),
         {:ok, rows} <- Store.list(@plugin, "advice", limit: 50) do
      # Which agent coaches a plan is this plugin's choice: the person who
      # writes the plan picks one from the install's agents.
      coaches = Map.new(Platform.Chat.list_agents_for_picker(), &{&1.id, &1})
      advice = Map.new(rows, &{&1.id, &1.body})
      assign(socket, plans: plans, advice: advice, coaches: coaches)
    else
      {:error, _} -> assign(socket, :state, :cant_load)
    end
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
         {:ok, _seat} <- Spaces.add_agent(space, coach.id),
         {:ok, _request} <- Spaces.post(space, text) do
      save(socket, plan.id, %{
        "status" => "asked",
        "asked_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "coach_name" => coach.name,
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

  # What happened to the coach's call: a save means the record is written,
  # so read it; a refusal means the function never ran, so say so. A save
  # made while nobody had the page open is simply there on the next load.
  @impl true
  def handle_info({:plugin_tool_outcome, %{caller_kind: :agent} = event}, socket) do
    with "plan-" <> plan_id <- event.owner_key,
         %{"status" => "asked"} = asked <- socket.assigns.advice[plan_id] do
      {:noreply, outcome(socket, plan_id, asked, event.outcome)}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_info(:tick, socket),
    do: {:noreply, socket |> assign(:now, DateTime.utc_now()) |> tick()}

  def handle_info(_other, socket), do: {:noreply, socket}

  defp outcome(socket, plan_id, _asked, "ok") do
    case Store.get(@plugin, "advice", plan_id) do
      {:ok, %{body: body}} -> update(socket, :advice, &Map.put(&1, plan_id, body))
      _ -> socket
    end
  end

  defp outcome(socket, plan_id, asked, "invalid_arguments"),
    do: save(socket, plan_id, %{asked | "status" => "unusable"})

  defp outcome(socket, plan_id, asked, code)
       when code in ["plugin_tool_failed", "plugin_tool_timeout", "plugin_tool_error"] do
    save(socket, plan_id, Map.merge(asked, %{"status" => "failed", "reason" => "Saving failed."}))
  end

  defp outcome(socket, _plan_id, _asked, _code), do: socket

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
