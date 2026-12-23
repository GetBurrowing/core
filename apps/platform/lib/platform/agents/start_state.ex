defmodule Platform.Agents.StartState do
  @moduledoc """
  Where a character agent is on its way to answering (task 01a285ef stage
  3; direction canvas 01a285f7 rev 4, states B-unconnected, B-starting,
  B-ready and B-startfail). The DM header, the composer slot and the Agents
  list row read it; nothing stores it. Every state is derived from the
  agent's own rows and the runtime's real connection:

  | State           | When                                                       |
  |-----------------|------------------------------------------------------------|
  | `:unconnected`  | `legacy_unconnected?/1` (a built_in character with no      |
  |                 | `agent_runtimes` row), an install-run runtime that was     |
  |                 | never started (`desired_state` stopped, never connected),  |
  |                 | or a federated runtime that has never connected (the       |
  |                 | person runs it; nothing here starts it, so it never shows  |
  |                 | starting or didn't start, and has no Retry)                |
  | `:ready`        | the bound runtime is connected (`RuntimePresence.online?`) |
  | `:starting`     | install-run, never connected, inside the start limit       |
  | `:startfail`    | install-run, never connected, and the limit passed, or the |
  |                 | agent host reported the start crashed                      |
  | `nil`           | not a character agent; or a runtime that has connected     |
  |                 | before (its later failures are 01a22e24's lines); or one   |
  |                 | the host says needs a sign-in (Log in owns that)           |

  The clock starts at the runtime's `inserted_at`, or at
  `metadata["start_requested_at"]` once someone presses Retry (`retry/2`).
  The limit is `start_limit_ms/0`, from config, not a literal.

  Changes are broadcast on `topic/1` (`{:agent_start_changed, agent_id}`):
  by `Platform.Agents.Character.connect/3` callers, by `retry/2`, and by
  `PlatformWeb.RuntimeChannel` when a runtime bound to the agent joins. A
  view subscribes and re-reads; it schedules one timer for the limit, never
  a poll.
  """

  import Ecto.Query, only: [from: 2]

  alias Platform.Access.Agents, as: AccessAgents
  alias Platform.Access.Scope
  alias Platform.AgentHost
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo

  @type state :: :unconnected | :starting | :startfail | :ready | nil

  @doc """
  How long a runtime may take to first connect before it didn't start, in
  ms: `config :platform, Platform.Agents.StartState, start_limit_ms: ...`
  (config/config.exs).
  """
  @spec start_limit_ms() :: pos_integer()
  def start_limit_ms do
    :platform
    |> Application.fetch_env!(__MODULE__)
    |> Keyword.fetch!(:start_limit_ms)
  end

  @doc "True when the agent was made by the character builder."
  @spec character?(Agent.t() | term()) :: boolean()
  def character?(%Agent{metadata: %{"character" => c}}) when is_map(c), do: true
  def character?(_), do: false

  @doc """
  The finish-setting-up selector: a character agent (`metadata ?
  'character'`) whose `runtime_type` is `built_in` and that has no
  `agent_runtimes` row. That is how main's builder saved every agent before
  this task, and how "Save for later" saves one now. Never an Import or
  Custom agent (no character), and never an agent with a runtime.
  """
  @spec legacy_unconnected?(Agent.t() | term()) :: boolean()
  def legacy_unconnected?(%Agent{runtime_type: "built_in"} = agent) do
    character?(agent) and not runtime_row?(agent.id)
  end

  def legacy_unconnected?(_), do: false

  defp runtime_row?(agent_id),
    do: Repo.exists?(from(r in AgentRuntime, where: r.agent_id == ^agent_id))

  @doc """
  The agent's start state (see the moduledoc). `opts`: `:now` (a
  `DateTime`, default now), for the limit.
  """
  @spec of(Agent.t() | term(), keyword()) :: state()
  def of(agent, opts \\ [])

  def of(%Agent{} = agent, opts) do
    cond do
      not character?(agent) -> nil
      legacy_unconnected?(agent) -> :unconnected
      true -> of_runtime(agent, bound_runtime(agent), opts)
    end
  end

  def of(_agent, _opts), do: nil

  defp of_runtime(_agent, nil, _opts), do: nil

  defp of_runtime(agent, %AgentRuntime{} = runtime, opts) do
    cond do
      runtime.status in ["revoked", "suspended"] ->
        nil

      RuntimePresence.online?(runtime.runtime_id) ->
        :ready

      runtime.last_connected_at != nil ->
        nil

      true ->
        never_connected(agent, runtime, opts)
    end
  end

  defp never_connected(agent, %AgentRuntime{managed_by: "install"} = runtime, opts) do
    case AgentHost.status(agent) do
      %{state: :needs_login} -> nil
      %{state: :crashed} -> :startfail
      _ when runtime.desired_state == "stopped" -> :unconnected
      _ -> clock(runtime, opts)
    end
  end

  # A federated runtime is one the person runs themselves: nothing on this
  # install starts it, so until it first connects there is no start to wait
  # for or to fail. It stays B-unconnected however long it has been, and
  # Retry never applies (stage 4, review case 01a285fc).
  defp never_connected(_agent, _runtime, _opts), do: :unconnected

  defp clock(runtime, opts) do
    if remaining_ms(runtime, opts) > 0, do: :starting, else: :startfail
  end

  @doc """
  Milliseconds left before a never-connected runtime counts as not started
  (0 when the limit has passed). Takes the agent or its runtime.
  """
  @spec remaining_ms(Agent.t() | AgentRuntime.t() | nil, keyword()) :: non_neg_integer()
  def remaining_ms(agent_or_runtime, opts \\ [])

  def remaining_ms(%Agent{} = agent, opts), do: remaining_ms(bound_runtime(agent), opts)

  def remaining_ms(%AgentRuntime{} = runtime, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    elapsed = DateTime.diff(now, started_at(runtime), :millisecond)
    max(start_limit_ms() - elapsed, 0)
  end

  def remaining_ms(nil, _opts), do: 0

  defp started_at(%AgentRuntime{metadata: %{"start_requested_at" => at}} = runtime)
       when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> dt
      _ -> runtime.inserted_at
    end
  end

  defp started_at(%AgentRuntime{inserted_at: at}), do: at

  # The runtime the agent runs on: `agent.runtime_id` (the brain row) when
  # it is still bound to this agent, else any row bound to it.
  defp bound_runtime(%Agent{id: id, runtime_id: rid}) do
    rows = Repo.all(from(r in AgentRuntime, where: r.agent_id == ^id, order_by: r.inserted_at))
    Enum.find(rows, &(&1.id == rid)) || List.first(rows)
  end

  @doc """
  Start again (Retry on B-startfail). Only whoever may connect the agent
  (`Access.Agents.manage?/2`) may; anyone else gets `{:error,
  :unauthorized}` and nothing changes. Resets the clock on the bound
  runtime and, for one this install runs, asks the agent host to restart
  it. Broadcasts on `topic/1`.
  """
  @spec retry(Scope.t(), Agent.t()) :: :ok | {:error, :unauthorized | :not_failed}
  def retry(%Scope{} = scope, %Agent{} = agent) do
    with true <- AccessAgents.manage?(scope, agent) || {:error, :unauthorized},
         %AgentRuntime{} = runtime <- bound_runtime(agent) || {:error, :not_failed},
         :startfail <- of(agent) || {:error, :not_failed} do
      metadata =
        Map.put(runtime.metadata || %{}, "start_requested_at", DateTime.to_iso8601(now()))

      {:ok, runtime} = runtime |> AgentRuntime.changeset(%{metadata: metadata}) |> Repo.update()

      if AgentRuntime.install_managed?(runtime),
        do: _ = AgentHost.restart_agent(agent, by_person: true)

      broadcast(agent.id)
    else
      {:error, _} = error -> error
      _ -> {:error, :not_failed}
    end
  end

  defp now, do: DateTime.utc_now()

  @doc "The PubSub topic a view of `agent_id`'s start state subscribes to."
  @spec topic(binary()) :: String.t()
  def topic(agent_id) when is_binary(agent_id), do: "agents:start_state:#{agent_id}"

  @doc "Subscribe the caller to `topic/1`."
  @spec subscribe(binary()) :: :ok | {:error, term()}
  def subscribe(agent_id), do: Phoenix.PubSub.subscribe(Platform.PubSub, topic(agent_id))

  @doc "Unsubscribe the caller from `topic/1`."
  @spec unsubscribe(binary()) :: :ok
  def unsubscribe(agent_id), do: Phoenix.PubSub.unsubscribe(Platform.PubSub, topic(agent_id))

  @doc "Tell every view of `agent_id` to re-read its start state."
  @spec broadcast(binary() | nil) :: :ok
  def broadcast(agent_id) when is_binary(agent_id) do
    Phoenix.PubSub.broadcast(Platform.PubSub, topic(agent_id), {:agent_start_changed, agent_id})
  end

  def broadcast(_agent_id), do: :ok

  # ── Copy (canvas 01a285f7 rev 4, the inventory) ───────────────────

  @doc "The DM header's status line for a state."
  @spec header_line(state(), String.t()) :: String.t() | nil
  def header_line(:starting, name), do: "#{name} is starting…"
  def header_line(:startfail, name), do: "#{name} didn't start."
  def header_line(:unconnected, name), do: "#{name} · Not connected yet"
  def header_line(:ready, name), do: "#{name} is ready."
  def header_line(_state, _name), do: nil

  @doc "The line in place of the composer, or nil when the composer shows."
  @spec composer_line(state(), String.t()) :: String.t() | nil
  def composer_line(state, name) when state in [:starting, :startfail],
    do: "#{name} can reply once it has started."

  def composer_line(:unconnected, name), do: "#{name} can't reply until it's connected."
  def composer_line(_state, _name), do: nil

  @doc "The Agents list row's status words."
  @spec row_label(state()) :: String.t() | nil
  def row_label(:starting), do: "Starting…"
  def row_label(:startfail), do: "Didn't start"
  def row_label(:unconnected), do: "Not connected yet"
  def row_label(_state), do: nil

  @doc "True when the state keeps the composer away (no runtime has connected)."
  @spec blocks_composer?(state()) :: boolean()
  def blocks_composer?(state), do: state in [:unconnected, :starting, :startfail]
end
