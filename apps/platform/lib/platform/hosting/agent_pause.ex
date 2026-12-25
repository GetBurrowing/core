defmodule Platform.Hosting.AgentPause do
  @moduledoc """
  The pause `Platform.Hosting.AgentGuard` gives an agent on credits that did too
  much in a short time, and how it ends (task 01a2ad97).

  The first pause lasts 10 minutes. The next one lasts 60 when it comes within an
  hour after the first ended, and one within an hour after that lasts until an
  install admin resumes the agent. After an hour without a pause, or once an admin
  has resumed it, the agent starts again at the first step. An admin can end any
  pause early.

  ## Where it is kept

  In the agent's row, `metadata["usage"]`, so it survives a restart and every node
  sees the same end:

    * `paused_at`, `paused_reason`: since when, and why (for the log);
    * `pause`: `step` (1 to 3), `until` (nil: until an admin resumes), and what
      `Platform.Chat.PausedAgent` keeps: `told`, `open`, `spaces`;
    * `last_pause`: the step and the end of the one before, for the next step (0 when
      an admin ended it);
    * `pickup`: what an ended pause left open, until the agent has been given it.

  A row with `paused_at` and no `pause` is older than this and lasts until an admin
  resumes it.

  Every change locks the row and reads it again. Calls that pass the limit together
  so start ONE pause, not one step each.

  ## The clock

  `until` is a clock time, because it must survive a restart. A node that has seen
  a pause measures it with the monotonic clock from then on, so a clock that is set
  while core runs changes nothing. After a restart the clock time counts, but a
  pause never lasts longer from then than it was given.

  ## Who ends it

  Nobody has to: a pause that is over holds no call back (`status/1`). The process
  here looks every 15 seconds (`:agent_pause_sweep_ms`, false: never) for pauses that
  are over, writes that down, and has the agent pick up what was open. A call that
  comes first writes it down itself.
  """

  use GenServer

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Platform.Agents.{Agent, NativeLogin}
  alias Platform.{BackgroundSweep, Federation, Repo}
  alias Platform.Hosting.{AgentGuard, UsageNotices}

  # Owned by `AgentGuard`, which runs on every node that takes model calls.
  @table AgentGuard
  @defaults [pause_s: [600, 3_600], forget_s: 3_600]
  @sweep_ms 15_000
  # The least an agent gets after a pause before "it doesn't react" may be said.
  @settle_ms 5 * 60_000

  @type status :: :none | :over | {:until, pos_integer()} | :until_admin

  @doc "The settings, defaults filled in. They sit with the guard's."
  @spec config() :: keyword()
  def config, do: Keyword.merge(@defaults, AgentGuard.config())

  # ── Reading ───────────────────────────────────────────────────────────

  @doc """
  Where `agent`'s pause stands: `{:until, ms}` with the time left, `:until_admin`,
  `:over` when it has ended and nobody has written that down yet, or `:none`.
  """
  @spec status(Agent.t()) :: status()
  def status(%Agent{metadata: %{"usage" => %{"paused_at" => at} = usage}} = agent)
      when is_binary(at) do
    case usage["pause"] do
      %{"until" => until} when is_binary(until) ->
        case left(agent.id, at, until) do
          ms when ms > 0 -> {:until, ms}
          _ -> :over
        end

      _ ->
        :until_admin
    end
  end

  def status(_agent), do: :none

  @doc "True while `agent`'s calls are held back."
  @spec paused?(Agent.t()) :: boolean()
  def paused?(agent), do: status(agent) not in [:none, :over]

  @doc "What the texts need: the step, and the minutes left (nil: until an admin)."
  @spec details(Agent.t()) :: map()
  def details(%Agent{} = agent) do
    minutes =
      case status(agent) do
        {:until, ms} -> ceil(ms / 60_000)
        _ -> nil
      end

    %{"code" => "agent_paused", "minutes" => minutes}
  end

  # A pause this node has seen is measured by the monotonic clock. `min`: a clock
  # that was set back must not make it longer than it was given.
  defp left(agent_id, at, until) do
    case lookup({:pause_end, agent_id}) do
      {^at, ends} ->
        ends - monotonic_ms()

      _ ->
        left = min(ms(until) - now_ms(), ms(until) - ms(at))
        remember({:pause_end, agent_id}, at, monotonic_ms() + left)
        left
    end
  end

  # ── The texts ─────────────────────────────────────────────────────────

  @doc "The one sentence in the chat, the same for everybody. `details` is `details/1`'s."
  @spec chat_line(String.t(), map() | nil) :: String.t()
  def chat_line(name, %{"minutes" => minutes}) when is_integer(minutes) do
    "#{name} did a lot in a short time and is taking a break; " <>
      "it goes on by itself in about #{count(minutes)}."
  end

  def chat_line(name, %{"minutes" => nil}),
    do: "#{name} has done a lot in a short time again and is paused until an admin resumes it."

  # A line from before pauses ended by themselves.
  def chat_line(name, _details), do: "#{name} is paused until an admin resumes it."

  @doc "The admin page's row for a paused `agent`."
  @spec admin_line(Agent.t()) :: String.t()
  def admin_line(%Agent{name: name} = agent) do
    "#{name} is paused: it did a lot in a short time. " <>
      case details(agent) do
        %{"minutes" => nil} -> "It goes on when you resume it."
        %{"minutes" => minutes} -> "It goes on by itself in about #{count(minutes)}."
      end
  end

  defp count(1), do: "1 minute"
  defp count(minutes), do: "#{minutes} minutes"

  # ── Changing ──────────────────────────────────────────────────────────

  @doc """
  Pause `agent` (`reason`: "spend" or "requests"). An agent that is paused already
  stays as it is. `{:error, :not_on_credits}` when it left credits meanwhile.
  """
  @spec start(Agent.t(), String.t()) :: {:ok, Agent.t()} | {:error, term()}
  def start(%Agent{id: id}, reason) do
    change(id, fn agent, usage ->
      case {NativeLogin.metered?(agent), status(agent)} do
        {false, _} -> {:error, :not_on_credits}
        {true, :none} -> begin(agent, usage, reason)
        # A call from before that pause has just ended and still counted what led to
        # it. Only what comes after it counts for the next one.
        {true, :over} -> {:keep, :over}
        {true, _paused} -> {:keep, :already}
      end
    end)
    |> case do
      {:ok, agent, {:began, step}} ->
        Logger.warning(
          "[hosting] agent_guard paused agent=#{id} reason=#{reason} step=#{step} " <>
            "until=#{agent.metadata["usage"]["pause"]["until"] || "an admin resumes it"}"
        )

        if step == 3, do: UsageNotices.agent_paused(agent.name)
        {:ok, agent}

      {:ok, agent, :over} ->
        with :ok <- finish(id), do: {:ok, agent}

      {:ok, agent, :already} ->
        {:ok, agent}

      {:error, _reason} = error ->
        error
    end
  end

  defp begin(agent, usage, reason) do
    step = next_step(agent, usage)
    now = now_ms()
    seconds = Enum.at(config()[:pause_s], step - 1)

    if seconds,
      do: remember({:pause_end, agent.id}, iso(now), monotonic_ms() + seconds * 1_000)

    # What an earlier pause left open and nobody has picked up yet.
    open = left_open(usage)

    pause =
      Map.merge(open, %{
        "step" => step,
        "until" => seconds && iso(now + seconds * 1_000),
        "told" => []
      })

    usage =
      usage
      |> Map.drop(["last_pause", "pickup"])
      |> Map.merge(%{"paused_at" => iso(now), "paused_reason" => reason, "pause" => pause})

    {:put, usage, {:began, step}}
  end

  defp next_step(agent, usage) do
    case last_pause(agent, usage) do
      {step, ago_ms} -> if ago_ms < config()[:forget_s] * 1_000, do: min(step + 1, 3), else: 1
      nil -> 1
    end
  end

  # The step of the pause before, and how long ago it ended.
  defp last_pause(agent, %{"last_pause" => %{"step" => step, "ended_at" => at}}) do
    ago =
      case lookup({:pause_ended, agent.id}) do
        {^at, ended} -> monotonic_ms() - ended
        _ -> max(now_ms() - ms(at), 0)
      end

    {step, ago}
  end

  defp last_pause(_agent, _usage), do: nil

  @doc """
  Write down that `agent_id`'s pause is over: its counters start at 0, and what was
  open waits for `Platform.Chat.PausedAgent.pick_up/1`. Does nothing while the pause
  lasts, or when somebody was faster.
  """
  @spec finish(binary()) :: :ok | {:error, term()}
  def finish(agent_id) do
    change(agent_id, fn agent, usage ->
      if status(agent) == :over do
        %{"paused_at" => at, "pause" => %{"step" => step, "until" => until}} = usage
        ended = monotonic_ms() + left(agent_id, at, until)
        # Before the row is written: no call is let in until then.
        AgentGuard.clear(agent_id)
        remember({:pause_ended, agent_id}, until, ended)

        usage =
          usage
          |> Map.put("last_pause", %{"step" => step, "paused_at" => at, "ended_at" => until})
          |> ended()

        {:put, usage, :finished}
      else
        {:keep, :nothing}
      end
    end)
    |> settled(agent_id)
  end

  @doc """
  End `agent`'s pause because an install admin said so (`AgentGuard.resume/2` checks
  that). The next pause is a first one again.
  """
  @spec resume(Agent.t()) :: {:ok, Agent.t()} | {:error, term()}
  def resume(%Agent{id: id}) do
    change(id, fn _agent, usage ->
      AgentGuard.clear(id)
      {:put, usage |> resumed(id) |> ended(), :finished}
    end)
    |> case do
      {:ok, agent, _} = done ->
        settled(done, id)
        {:ok, agent}

      error ->
        error
    end
  end

  # Step 0, so that the next one is a first one. That it was paused, and until when,
  # still counts for `alarm_deadline/3`.
  defp resumed(%{"paused_at" => at} = usage, id) do
    ended = iso(now_ms())
    remember({:pause_ended, id}, ended, monotonic_ms())
    Map.put(usage, "last_pause", %{"step" => 0, "paused_at" => at, "ended_at" => ended})
  end

  defp resumed(usage, _id), do: usage

  defp ended(usage) do
    open = left_open(usage)
    usage = Map.drop(usage, ["paused_at", "paused_reason", "pause", "pickup"])

    if open["open"] == [] and open["spaces"] == [],
      do: usage,
      else: Map.put(usage, "pickup", open)
  end

  # The open things of the pause and of an earlier one that nobody picked up.
  defp left_open(usage) do
    [before, now] = for key <- ["pickup", "pause"], do: usage[key] || %{}

    %{
      "open" => Enum.uniq_by((before["open"] || []) ++ (now["open"] || []), & &1["message_id"]),
      "spaces" => Enum.uniq((before["spaces"] || []) ++ (now["spaces"] || []))
    }
  end

  defp settled({:ok, _agent, :finished}, agent_id) do
    Logger.info("[hosting] agent_guard pause over agent=#{agent_id}")
    sweep_soon()
    :ok
  end

  defp settled({:ok, _agent, _nothing}, _agent_id), do: :ok
  defp settled({:error, _reason} = error, _agent_id), do: error

  @doc """
  Change the running pause of `agent_id`: `fun` gets the agent and the `pause` map and
  answers `{new_pause, result}`. `:not_paused` when it isn't paused (any more).
  """
  @spec update(binary(), (Agent.t(), map() -> {map(), result})) ::
          {:ok, Agent.t(), result} | :not_paused | {:error, term()}
        when result: term()
  def update(agent_id, fun) do
    change(agent_id, fn agent, usage ->
      if paused?(agent) do
        {pause, result} = fun.(agent, usage["pause"] || %{})
        {:put, Map.put(usage, "pause", pause), result}
      else
        {:error, :not_paused}
      end
    end)
    |> case do
      {:error, :not_paused} -> :not_paused
      other -> other
    end
  end

  @doc "Take what `agent_id` has to pick up, once: `%{\"open\" => _, \"spaces\" => _}` or nil."
  @spec take_pickup(binary()) :: {Agent.t(), map()} | nil
  def take_pickup(agent_id) do
    change(agent_id, fn _agent, usage ->
      case Map.pop(usage, "pickup") do
        {nil, _usage} -> {:keep, nil}
        {pickup, usage} -> {:put, usage, pickup}
      end
    end)
    |> case do
      {:ok, agent, %{} = pickup} -> {agent, pickup}
      _ -> nil
    end
  end

  # `fun` sees the row as it is now, locked: `{:put, usage, result}`, `{:keep, result}`
  # or `{:error, reason}`.
  defp change(agent_id, fun) do
    Repo.transaction(fn ->
      agent = Repo.one(from(a in Agent, where: a.id == ^agent_id, lock: "FOR UPDATE"))

      with %Agent{metadata: %{"usage" => %{} = usage} = metadata} <- agent,
           {:put, usage, result} <- fun.(agent, usage),
           metadata = Map.put(metadata, "usage", usage),
           {:ok, agent} <- agent |> Agent.changeset(%{metadata: metadata}) |> Repo.update() do
        {agent, result}
      else
        {:keep, result} -> {agent, result}
        {:error, reason} -> Repo.rollback(reason)
        _ -> Repo.rollback(:not_on_credits)
      end
    end)
    |> case do
      {:ok, {agent, result}} -> {:ok, agent, result}
      {:error, reason} -> {:error, reason}
    end
  end

  # ── "It doesn't react" ────────────────────────────────────────────────

  @doc """
  The deadline of an alarm about an agent that doesn't react, when it runs on
  `runtime_id`: its clock stands still during a pause. `since` is the last sign of the
  agent, or when the work was sent. Answers the deadline, moved if a pause fell in
  between, or `:paused` while nobody can say when the pause ends.
  """
  @spec alarm_deadline(String.t() | nil, DateTime.t(), DateTime.t()) :: DateTime.t() | :paused
  def alarm_deadline(runtime_id, since, deadline) do
    {agent, _runtime} = Federation.lookup_assignment(runtime_id)
    usage = (agent && agent.metadata["usage"]) || %{}

    case {agent && status(agent), usage} do
      {:until_admin, _} ->
        :paused

      {{:until, left}, %{"paused_at" => at}} ->
        stand_still(ms(at), now_ms() + left, since, deadline)

      {:over, %{"paused_at" => at, "pause" => %{"until" => until}}} ->
        stand_still(ms(at), ms(until), since, deadline)

      {:none, %{"last_pause" => %{"paused_at" => at, "ended_at" => ended}}} ->
        stand_still(ms(at), ms(ended), since, deadline)

      _ ->
        deadline
    end
  end

  defp stand_still(from, to, since, deadline) do
    since = DateTime.to_unix(since, :millisecond)
    at = DateTime.to_unix(deadline, :millisecond)

    if since < to and at >= from do
      (at + to - max(since, from)) |> max(to + @settle_ms) |> DateTime.from_unix!(:millisecond)
    else
      deadline
    end
  end

  # ── Clocks and the table ──────────────────────────────────────────────

  defp now_ms, do: clock(:now_ms) || System.system_time(:millisecond)

  defp monotonic_ms,
    do: clock(:monotonic_ms) || clock(:now_ms) || System.monotonic_time(:millisecond)

  defp clock(key), do: if(fun = config()[key], do: fun.())

  defp iso(ms), do: ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

  defp ms(iso) do
    {:ok, at, 0} = DateTime.from_iso8601(iso)
    DateTime.to_unix(at, :millisecond)
  end

  # Without the table (its owner is starting again) the clock time counts.
  defp lookup(key) do
    case :ets.whereis(@table) != :undefined and :ets.lookup(@table, key) do
      [{^key, at, monotonic}] -> {at, monotonic}
      _ -> nil
    end
  end

  defp remember(key, at, monotonic) do
    if :ets.whereis(@table) != :undefined, do: :ets.insert(@table, {key, at, monotonic})
    :ok
  end

  # ── The process: ends what is over, has the agent pick up ─────────────

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Look now, and not only at the next turn. Fine without the process."
  @spec sweep_soon() :: :ok
  def sweep_soon, do: GenServer.cast(__MODULE__, :sweep)

  @impl GenServer
  def init(_opts) do
    schedule()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_cast(:sweep, state) do
    turn()
    {:noreply, state}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    turn()
    schedule()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule do
    if ms = sweep_ms(), do: Process.send_after(self(), :sweep, ms)
    :ok
  end

  defp sweep_ms, do: Application.get_env(:platform, :agent_pause_sweep_ms, @sweep_ms)

  defp turn do
    if sweep_ms(), do: BackgroundSweep.turn(__MODULE__, &sweep/0)
  end

  @doc "One turn: end the pauses that are over, and give the agents what was open."
  @spec sweep() :: :ok
  def sweep do
    waiting =
      from(a in Agent,
        where:
          not is_nil(fragment("?->'usage'->'pause'", a.metadata)) or
            not is_nil(fragment("?->'usage'->'pickup'", a.metadata))
      )

    for agent <- Repo.all(waiting) do
      if status(agent) == :over, do: finish(agent.id)
      Platform.Chat.PausedAgent.pick_up(agent)
    end

    :ok
  end
end
