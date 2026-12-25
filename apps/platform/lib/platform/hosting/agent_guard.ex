defmodule Platform.Hosting.AgentGuard do
  @moduledoc """
  Per-agent runaway-loop guard for metered agents (task 01a22e24 stage 3).

  Config (`config :platform, Platform.Hosting.AgentGuard`):

    * `window_s` (600) and `max_millicredits` (5_000): an agent whose
      approximate spend inside the trailing window passes the maximum is
      paused;
    * `max_requests_per_min` (60): an agent making more relay calls than
      this in one minute is paused. A call that cost nothing does not count
      (see below);
    * `max_failed` (1000), `failed_window_s` (300) and `failed_wait_s` (180): an
      agent with this many calls that cost nothing in one window waits this
      long (see below);
    * `micros_per_credit` (1_000_000): converts the gateway's marked-up
      micro prices to credits for the spend estimate;
    * `now_ms` (nil, the system clock): a function returning milliseconds,
      for a test to move the time.

  Spend is tapped by the relay from the SSE usage and priced with
  `Platform.Hosting.AgentUsage.models/0`'s marked-up prices. It is an
  APPROXIMATION; the gateway's ledger stays the truth.

  A trip writes `agent.metadata["usage"]["paused_at"]`, so the pause
  survives a restart and every node sees it. The relay checks it BEFORE any
  gateway call (`admit/1`) and refuses with `agent_paused`. Only an install
  admin clears it (`resume/2`).

  ## Which calls count (task 01a29bff)

  A call counts from its START, so calls still running count too: counting at
  the end would let any number of long ones slip past the limit. `admit/1`
  hands out a call, and its caller gives it ONE verdict:

    * `counted/1`: it cost something, or may have. The count stays;
    * `failed/2`: it cost nothing. It is taken off the minute it was counted
      in, so an outage of the model service, which makes an engine retry many
      times a minute, does not pause the agent.

  The first verdict is final; a later one does nothing. A call refused by
  `admit/1` was never sent, so it does not count either.

  A request process that dies gives no verdict. Its call keeps counting,
  because nobody knows whether the gateway charged it, and stops mattering
  when its minute is over. So nothing has to watch the process: its row is
  pruned after an hour, and nothing is ever given back twice.

  A rooted agent can bypass this (it can read the install's secrets): it is
  a guard against a looping agent, not a security bound. The bound is the
  per-install monthly limit at the gateway.

  ## An agent whose calls keep failing waits (task 01a29bff)

  Failed calls have a limit of their own, far above what people cause in an
  outage. A failing Codex turn makes 30 calls in 31 s, so three people writing
  without a pause make 870 in 5 minutes. A tight loop makes 1000 in seconds.
  They are counted in fixed steps of `failed_window_s`, as requests are in fixed
  minutes, so up to about twice as many can pass at a step's edge: harmless, as
  they are free.

  The call that reaches the limit makes the agent wait `failed_wait_s`:
  `admit/1` answers `{:error, {:waiting, code}}`, with the refusal code of that
  call, if it had one. The wait ends by itself. It writes nothing to the
  database, a call refused during it counts nowhere and does not make it longer,
  and the agent starts at 0 after it. A paused agent reads as paused.

  ## Restarts and nodes

  Counters live in an ETS table owned by this process, per node. A restart
  forgets them and the wait: the agent may make another `max_failed` free calls
  first. With two nodes each counts for itself, so an agent may make twice as
  many, and may wait on one node and not on the other. A pause is different: it
  is in the database and holds everywhere.
  """

  use GenServer

  require Logger

  alias Platform.Agents.{Agent, NativeAgents, NativeLogin}
  alias Platform.Repo

  @table __MODULE__
  @defaults [
    window_s: 600,
    max_millicredits: 5_000,
    max_requests_per_min: 60,
    max_failed: 1_000,
    failed_window_s: 300,
    failed_wait_s: 180,
    micros_per_credit: 1_000_000,
    now_ms: nil
  ]

  # Longer than any relayed call can take.
  @call_minutes 60

  @typedoc "One admitted call: whose, which, and the minute it was counted in."
  @opaque call :: {agent_id :: binary(), reference(), minute :: integer()}

  # ── Config ────────────────────────────────────────────────────────────

  @doc "The guard's settings, defaults filled in."
  @spec config() :: keyword()
  def config do
    Keyword.merge(@defaults, Application.get_env(:platform, __MODULE__, []))
  end

  # ── Checks ────────────────────────────────────────────────────────────

  @doc "True when `agent` is paused by the guard."
  @spec paused?(Agent.t()) :: boolean()
  def paused?(%Agent{metadata: metadata}) do
    match?(%{"usage" => %{"paused_at" => at}} when is_binary(at), metadata || %{})
  end

  @doc "Why the guard paused `agent`: `\"spend\"`, `\"requests\"`, or nil when it is not known."
  @spec paused_reason(Agent.t() | nil) :: String.t() | nil
  def paused_reason(%Agent{metadata: %{"usage" => %{"paused_reason" => reason}}}), do: reason
  def paused_reason(_agent), do: nil

  @doc """
  The one sentence about a paused agent, by role: why, for an admin who can
  resume it; never why, for a member. `ctx` has string keys: `reason`
  (`paused_reason/1`), and the limits a notice recorded (`max_millicredits`,
  `window_s`, `max_requests_per_min`), else the ones in `config/0`. A reason
  that is missing or unknown is not guessed.
  """
  @spec paused_line(String.t(), :admin | :member, map()) :: String.t()
  def paused_line(name, :admin, %{"reason" => "spend"} = ctx) do
    credits = Platform.Hosting.UsageNotices.credits(limit(ctx, :max_millicredits))
    minutes = div(limit(ctx, :window_s), 60)
    "#{name} is paused: it used more than #{credits} in #{minutes} minutes."
  end

  def paused_line(name, :admin, %{"reason" => "requests"} = ctx) do
    max = limit(ctx, :max_requests_per_min)
    "#{name} is paused: it made more than #{max} requests to its model in one minute."
  end

  def paused_line(name, :admin, _ctx), do: "#{name} is paused."
  def paused_line(name, :member, _ctx), do: "#{name} is paused. Ask an admin to resume it."

  defp limit(ctx, key), do: ctx[Atom.to_string(key)] || config()[key]

  @doc """
  Admit one relay call for `agent`, BEFORE any gateway call: `{:ok, call}`, or
  `{:error, :agent_paused}` when it is paused or this call takes it over
  `max_requests_per_min` (which pauses it), or `{:error, {:waiting, code}}` when
  too many of its calls failed (`code`: why, if the gateway said, else nil).
  Give the `call` one verdict when it ends: `counted/1` or `failed/2`.
  """
  @spec admit(Agent.t()) :: {:ok, call()} | {:error, :agent_paused | {:waiting, atom()}}
  def admit(%Agent{} = agent) do
    with :ok <- check_paused(agent), :ok <- check_waiting(agent.id) do
      {call, count} = start_call(agent.id)

      if count > config()[:max_requests_per_min] do
        _ = trip(agent, "requests")
        # Never sent, so not a failed call either.
        _ = take_back(call)
        {:error, :agent_paused}
      else
        {:ok, call}
      end
    end
  end

  defp check_paused(agent), do: if(paused?(agent), do: {:error, :agent_paused}, else: :ok)

  defp check_waiting(agent_id) do
    case waiting(agent_id) do
      {:waiting, _code} = waiting -> {:error, waiting}
      nil -> :ok
    end
  end

  @doc "The verdict on a call that cost something, or may have: it stays counted."
  @spec counted(call()) :: :ok
  def counted(call) do
    _ = take_call(call)
    :ok
  end

  @doc """
  The verdict on a call that cost nothing: it no longer counts toward
  `max_requests_per_min`, but toward `max_failed`. `code` is the gateway's
  refusal code, if it gave one. Does nothing after an earlier verdict.
  """
  @spec failed(call(), atom()) :: :ok
  def failed({agent_id, _ref, _minute} = call, code \\ nil) do
    # A call that was still running when the wait began changes nothing in it.
    if take_back(call) and waiting(agent_id) == nil, do: count_failed(agent_id, code)
    :ok
  end

  defp count_failed(agent_id, code) do
    cfg = config()
    counter = {:failed, agent_id, failed_step()}
    count = :ets.update_counter(@table, counter, {2, 1}, {counter, 0})
    if count == cfg[:max_failed], do: start_wait(agent_id, counter, code, cfg)
  end

  # The wait before the counter goes: calls failing at this moment must meet one
  # of the two. `insert_new`: they cannot start it twice.
  defp start_wait(agent_id, counter, code, cfg) do
    until = monotonic_ms() + cfg[:failed_wait_s] * 1000

    if :ets.insert_new(@table, {{:wait, agent_id}, until, code}) do
      Logger.warning(
        "[hosting] agent_guard waiting agent=#{agent_id} failed=#{cfg[:max_failed]} " <>
          "wait_s=#{cfg[:failed_wait_s]}"
      )
    end

    :ets.delete(@table, counter)
  end

  @doc """
  Record `millicredits` of approximate spend for `agent` after a call.
  Pauses it (`{:paused, agent}`) when the trailing window passes
  `max_millicredits`; otherwise `:ok`.
  """
  @spec record(Agent.t(), non_neg_integer()) :: :ok | {:paused, Agent.t()}
  def record(%Agent{} = agent, millicredits)
      when is_integer(millicredits) and millicredits >= 0 do
    cfg = config()
    now = now_ms()
    since = now - cfg[:window_s] * 1000

    entries =
      case lookup({:spend, agent.id}) do
        nil -> []
        list -> Enum.filter(list, fn {at, _} -> at >= since end)
      end

    entries = if millicredits > 0, do: [{now, millicredits} | entries], else: entries
    _ = insert({{:spend, agent.id}, entries})

    if Enum.reduce(entries, 0, fn {_, mc}, acc -> acc + mc end) > cfg[:max_millicredits] do
      case trip(agent, "spend") do
        {:ok, paused} -> {:paused, paused}
        _ -> :ok
      end
    else
      :ok
    end
  end

  @doc "Spend recorded for `agent` inside the trailing window (millicredits)."
  @spec window_spend(binary()) :: non_neg_integer()
  def window_spend(agent_id) do
    since = now_ms() - config()[:window_s] * 1000

    (lookup({:spend, agent_id}) || [])
    |> Enum.filter(fn {at, _} -> at >= since end)
    |> Enum.reduce(0, fn {_, mc}, acc -> acc + mc end)
  end

  @doc "Pause `agent` now (`reason`: \"spend\" or \"requests\")."
  @spec trip(Agent.t(), String.t()) :: {:ok, Agent.t()} | {:error, term()}
  def trip(%Agent{} = agent, reason) do
    Logger.warning("[hosting] agent_guard paused agent=#{agent.id} reason=#{reason}")

    update_usage(agent, fn usage ->
      usage
      |> Map.put(
        "paused_at",
        DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      )
      |> Map.put("paused_reason", reason)
    end)
  end

  @doc """
  Resume a paused `agent`, as `actor`. Install admins only
  (`Platform.Tenancy.root_admin?/1`). Clears the pause and the window.
  """
  @spec resume(map() | nil, Agent.t()) :: {:ok, Agent.t()} | {:error, :forbidden | term()}
  def resume(actor, %Agent{} = agent) do
    if Platform.Tenancy.root_admin?(actor) do
      clear(agent.id)
      update_usage(agent, &Map.drop(&1, ["paused_at", "paused_reason"]))
    else
      {:error, :forbidden}
    end
  end

  @doc "Test seam: forget every counter for `agent_id`."
  @spec clear(binary()) :: :ok
  def clear(agent_id) do
    if table?() do
      :ets.delete(@table, {:spend, agent_id})
      # The counters before the calls: `start_call/1` writes them the other way
      # round, so no call can outlive the counter it is in.
      :ets.match_delete(@table, {{:rpm, agent_id, :_}, :_})
      :ets.match_delete(@table, {{:call, agent_id, :_}, :_})
      :ets.match_delete(@table, {{:failed, agent_id, :_}, :_})
      :ets.delete(@table, {:wait, agent_id})
    end

    :ok
  end

  # On the locked row, and only while it is on credits: a call that ends just
  # after its agent left credits must not write the setting back.
  defp update_usage(agent, fun) do
    Repo.transaction(fn ->
      with %Agent{} = agent <- NativeAgents.lock_row(agent) || {:error, :not_found},
           true <- NativeLogin.metered?(agent) || {:error, :not_on_credits},
           {:ok, agent} <-
             agent
             |> Agent.changeset(%{metadata: Map.update!(agent.metadata, "usage", fun)})
             |> Repo.update() do
        agent
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp start_call(agent_id) do
    minute = minute()
    ref = make_ref()
    _ = insert({{:call, agent_id, ref}, minute})
    {{agent_id, ref, minute}, bump_requests(agent_id, minute)}
  end

  defp bump_requests(agent_id, minute) do
    if table?() do
      :ets.update_counter(@table, {:rpm, agent_id, minute}, {2, 1}, {{:rpm, agent_id, minute}, 0})
    else
      0
    end
  end

  # Taking the row is what makes the first verdict the only one.
  defp take_call({agent_id, ref, _minute}) do
    if table?(), do: :ets.take(@table, {:call, agent_id, ref}), else: []
  end

  # Take the call off the count it is in; false when it had its verdict.
  defp take_back({agent_id, _ref, _minute} = call) do
    case take_call(call) do
      [{_key, minute}] ->
        give_back({:rpm, agent_id, minute})
        true

      [] ->
        false
    end
  end

  defp waiting(agent_id) do
    with true <- table?(),
         [{_key, until, code} = row] <- :ets.lookup(@table, {:wait, agent_id}) do
      if monotonic_ms() < until do
        {:waiting, code}
      else
        # This very row: another wait may have begun since.
        :ets.delete_object(@table, row)
        nil
      end
    else
      _ -> nil
    end
  end

  # Never below 0. A counter that was pruned or cleared is not made again:
  # without a default, `update_counter` raises when the key is missing.
  defp give_back(counter) do
    _ = :ets.update_counter(@table, counter, {2, -1, 0, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp lookup(key) do
    if table?() do
      case :ets.lookup(@table, key) do
        [{_, value}] -> value
        [] -> nil
      end
    end
  end

  defp insert(tuple), do: if(table?(), do: :ets.insert(@table, tuple), else: false)

  defp table?, do: :ets.whereis(@table) != :undefined

  defp minute, do: div(now_ms(), 60_000)

  defp failed_step, do: div(now_ms(), config()[:failed_window_s] * 1000)

  defp now_ms, do: clock(&System.system_time/1)

  # For the wait, which a change of the system clock must not stretch.
  defp monotonic_ms, do: clock(&System.monotonic_time/1)

  defp clock(system) do
    case config()[:now_ms] do
      nil -> system.(:millisecond)
      now_ms -> now_ms.()
    end
  end

  # ── Server: owns the table, prunes what is over ───────────────────

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    _ =
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        write_concurrency: true,
        read_concurrency: true
      ])

    Process.send_after(self(), :prune, 60_000)
    {:ok, %{}}
  end

  @impl GenServer
  def handle_info(:prune, state) do
    minute = minute()

    _ =
      :ets.select_delete(@table, [
        {{{:rpm, :_, :"$1"}, :_}, [{:<, :"$1", minute - 1}], [true]},
        {{{:call, :_, :_}, :"$1"}, [{:<, :"$1", minute - @call_minutes}], [true]},
        {{{:failed, :_, :"$1"}, :_}, [{:<, :"$1", failed_step()}], [true]},
        {{{:wait, :_}, :"$1", :_}, [{:"=<", :"$1", monotonic_ms()}], [true]}
      ])

    Process.send_after(self(), :prune, 60_000)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}
end
