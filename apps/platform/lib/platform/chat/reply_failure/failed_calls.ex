defmodule Platform.Chat.ReplyFailure.FailedCalls do
  @moduledoc """
  When a failed model call becomes a line in chat (task 01a29c1b).

  On the Claude route core's relay (`PlatformWeb.AgentLlmRelayController`) sees
  every try Claude Code makes. A failed try is not yet a failed turn: Claude
  Code retries for about three minutes, and a line posted too early would stand
  above an answer that came after all. So the relay reports each try here, and
  this module says when it is over.

  ## How it ends

  Measured on Claude Code 2.1.354: 11 tries over about 3 minutes for a 401, 429
  or 5xx, at most 40 s apart; 4 at once for a 400; one for a 402 or 403. An
  answer with `x-should-retry: false` stops it at once. So `failed/4` answers
  `:give_up` when the relay is to send that header. The line is posted by then.

  `failed/4` takes the class of the failure:

    * `:stop`: our key or account with the provider. No retry can help: give up
      now;
    * `:retry`: the service may come back. Give up on the first failed try
      `retry_ms` (60 s) or more after the agent's failure run began. If no
      further try comes, the line is posted `quiet_ms` (60 s) after the last;
    * `:broken`: the same, for an answer that broke after its first bytes went
      out. No header can be sent any more, so only the quiet time ends it;
    * `:no_place` and `:no_place_ever`: core turned a large request away because
      another one was on its way, and knows itself when that has gone on long enough
      (`Platform.Hosting.AgentGuard.turned_away/2`). The first only waits, longer than
      any pause of Claude Code's; with the second, give up now. Neither says anything
      about the service, so they are no part of the failure run;
    * `:decide`: the request itself was refused (a 400). Claude Code changes it
      and tries again within a moment: the line is posted after `decide_ms`
      (5 s) without a newer call.

  While another call that carries the same message is still in progress, nothing
  is said about that message: that call decides. A timer runs only for a message
  with a failure and no call in progress.

  The times are `config :platform, :reply_failure_engine_retry`, read per call.

  ## The failure run is per agent

  It starts at the first tracked call after a success that the SERVICE failed,
  and ends on a success, or after `quiet_ms` with no tracked call in progress or
  failing that way. A `:decide` failure neither starts nor prolongs it: it says
  something about one request, not about an outage.
  Messages that arrive while Claude Code retries wait in its queue and go out
  together when the turn ends. By then the outage is known: they get their line
  on their own turn's first failure, not a minute later.

  ## Which calls are tracked

  Only the relay's `/v1/messages`, only calls with `tools` (Claude Code's side
  requests, such as session titles, have none and fail on their own schedule),
  and only those that carry a message somebody ADDRESSED to the agent and that
  still waits (`Dedupe.waiting/3`). A failed call whose messages were all
  answered meanwhile is the agent's own work: it keeps every retry and tells
  nobody. A message whose answer was only begun still waits
  (`ReplyFailure.UnfinishedTurn`). A call that a refusal ended (`ended/1`) is not a failure: the refusal
  posts its own line.

  CODEX IS NOT TRACKED. burrow-cli (0.33.0) posts one line itself, as the agent,
  when a Codex turn fails, so a line from here would be the second.

  ## What it is not

  It holds state and timers and never touches the database: lines are posted by
  `ReplyFailure.notify_failed_call/4`, in the request process when the relay
  gives up, else under `Platform.TaskSupervisor`. The state is per node and
  lost on restart. Without the process every function here does nothing and
  none raises. The no-reply watchdog is then the fallback.
  """

  use GenServer

  require Logger

  alias Platform.Chat.ReplyFailure
  alias Platform.Chat.ReplyFailure.Dedupe

  @defaults [retry_ms: 60_000, decide_ms: 5_000, quiet_ms: 60_000]
  @call_timeout_ms 1_000

  @typedoc "One tracked call: whose, which, and the messages it carries."
  @opaque call :: {agent_id :: binary(), reference(), message_ids :: [binary()]}
  @type class :: :stop | :retry | :broken | :decide | :no_place | :no_place_ever

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The times, in ms, defaults filled in."
  @spec config() :: keyword()
  def config do
    Keyword.merge(@defaults, Application.get_env(:platform, :reply_failure_engine_retry, []))
  end

  @doc """
  A main call of `agent_id` that carries `message_ids` begins, in this process.
  Returns the call to give one verdict, `succeeded/1`, `failed/4` or `ended/1`,
  or nil when nobody waits for it. If this process dies first, that counts as a
  failed try. Cheap when nobody waits: one ETS lookup per id.
  """
  @spec started(binary(), [binary()]) :: call() | nil
  def started(agent_id, message_ids) when is_binary(agent_id) and is_list(message_ids) do
    addressed =
      for %{message_id: id, reason: reason} <- Dedupe.waiting(agent_id, message_ids),
          ReplyFailure.addressed_reason?(reason),
          do: id

    if addressed != [] do
      call = {agent_id, make_ref(), addressed}
      _ = request({:started, call, self()})
      call
    end
  rescue
    # The table is gone while its owner restarts.
    ArgumentError -> nil
  end

  @doc "The call ended with a whole answer. A later verdict on it does nothing."
  @spec succeeded(call() | nil) :: :ok
  def succeeded(nil), do: :ok

  def succeeded({_agent_id, ref, _ids}) do
    _ = request({:succeeded, ref})
    :ok
  end

  @doc "The call ended with a refusal, which tells its people itself."
  @spec ended(call() | nil) :: :ok
  def ended(nil), do: :ok

  def ended({_agent_id, ref, _ids}) do
    _ = request({:ended, ref})
    :ok
  end

  @doc """
  The call failed. `:give_up`: its people have been told, and the engine must
  not try again. `:wait`: let it.
  """
  @spec failed(call() | nil, class(), ReplyFailure.cause(), map()) :: :give_up | :wait
  def failed(nil, _class, _cause, _details), do: :wait

  def failed({agent_id, ref, ids} = call, class, cause, details) do
    with [_ | _] = waiting <- ReplyFailure.still_waiting_ids(agent_id, ids),
         {:give_up, due} <- request({:failed, ref, class, {cause, details}, waiting}) do
      told = ReplyFailure.notify_failed_call(agent_id, cause, details, due)

      Logger.info(
        "[ReplyFailure] engine told to stop agent=#{agent_id} class=#{class} " <>
          "lines=#{Enum.count(told, &match?({:ok, _}, &1))}"
      )

      :give_up
    else
      # Everybody has an answer: the agent's own work. If it ends right after a
      # post, that is logged once no further try comes.
      [] ->
        if ReplyFailure.after_last_post?(agent_id, ids),
          do: request({:watch, ref, {cause, details}, wait_ms(class)}),
          else: ended(call)

        :wait

      _wait ->
        :wait
    end
  end

  @doc "Forget everything. For tests."
  @spec reset() :: :ok
  def reset do
    _ = request(:reset)
    :ok
  end

  # Nil without the process, or when it does not answer in time.
  defp request(message) do
    GenServer.call(__MODULE__, message, @call_timeout_ms)
  catch
    :exit, _ -> nil
  end

  # ── Server ────────────────────────────────────────────────────────────

  # calls:    ref => %{agent_id, ids, monitor}, the calls in progress
  # runs:     agent_id => %{since, last}, the failure runs
  # failures: {agent_id, message_id} => %{why, timer, token}
  @empty %{calls: %{}, runs: %{}, failures: %{}}

  @impl true
  def init(_opts), do: {:ok, @empty}

  @impl true
  def handle_call({:started, {agent_id, ref, ids}, pid}, _from, state) do
    call = %{agent_id: agent_id, ids: ids, monitor: Process.monitor(pid)}

    state =
      state
      |> drop_quiet_runs()
      |> put_in([:calls, ref], call)

    {:reply, :ok, Enum.reduce(ids, state, &disarm(&2, {agent_id, &1}))}
  end

  def handle_call({:succeeded, ref}, _from, state) do
    case pop_call(state, ref) do
      {nil, state} ->
        {:reply, :ok, state}

      {call, state} ->
        state = forget(state, call.agent_id, call.ids)
        {:reply, :ok, %{state | runs: Map.delete(state.runs, call.agent_id)}}
    end
  end

  def handle_call({:ended, ref}, _from, state) do
    case pop_call(state, ref) do
      {nil, state} -> {:reply, :ok, state}
      {call, state} -> {:reply, :ok, forget(state, call.agent_id, call.ids)}
    end
  end

  def handle_call({:failed, ref, class, why, waiting}, _from, state) do
    case pop_call(state, ref) do
      {nil, state} ->
        {:reply, :wait, state}

      {%{agent_id: agent_id} = call, state} ->
        state =
          state
          |> forget(agent_id, call.ids -- waiting)
          |> note_failure(agent_id, class)

        due = due(class, state, agent_id, waiting)

        state =
          state
          |> forget(agent_id, due)
          |> remember(agent_id, waiting -- due, why, wait_ms(class))

        {:reply, if(due == [], do: :wait, else: {:give_up, due}), state}
    end
  end

  # No line can come of it, so it is no part of the failure run either.
  def handle_call({:watch, ref, why, wait_ms}, _from, state) do
    case pop_call(state, ref) do
      {nil, state} -> {:reply, :ok, state}
      {call, state} -> {:reply, :ok, remember(state, call.agent_id, call.ids, why, wait_ms)}
    end
  end

  def handle_call(:reset, _from, state) do
    for {_ref, call} <- state.calls, do: Process.demonitor(call.monitor, [:flush])
    for {_key, failure} <- state.failures, do: cancel(failure)
    {:reply, :ok, @empty}
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.calls, fn {_ref, call} -> call.monitor == monitor end) do
      {ref, _call} ->
        {call, state} = pop_call(state, ref)
        state = note_failure(state, call.agent_id, :broken)

        # A dead process says nothing about the cause: keep what is known.
        state =
          Enum.reduce(call.ids, state, fn id, state ->
            why =
              case state.failures[{call.agent_id, id}] do
                %{why: why} -> why
                nil -> {:unknown, %{}}
              end

            remember(state, call.agent_id, [id], why, wait_ms(:broken))
          end)

        {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  # Only the timer that is still set: one cancelled too late has another token.
  def handle_info({:quiet, {agent_id, id} = key, token}, state) do
    case state.failures[key] do
      %{token: ^token, why: {cause, details}} ->
        post(agent_id, id, cause, details)
        {:noreply, forget(state, agent_id, [id])}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The DB work never runs in this server.
  defp post(agent_id, id, cause, details) do
    Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
      try do
        ReplyFailure.notify_failed_call(agent_id, cause, details, [id])
      rescue
        # A test's sandbox owner can be gone by the time a timer fires.
        DBConnection.OwnershipError -> :ok
      end
    end)
  end

  # The messages to tell now, on this very answer.
  defp due(class, _state, _agent_id, waiting) when class in [:stop, :no_place_ever], do: waiting

  defp due(:retry, state, agent_id, waiting) do
    if now() - state.runs[agent_id].since >= config()[:retry_ms],
      do: Enum.reject(waiting, &in_progress?(state, agent_id, &1)),
      else: []
  end

  defp due(_class, _state, _agent_id, _waiting), do: []

  defp wait_ms(:decide), do: config()[:decide_ms]
  defp wait_ms(_class), do: config()[:quiet_ms]

  defp in_progress?(state, agent_id, id) do
    Enum.any?(state.calls, fn {_ref, call} -> call.agent_id == agent_id and id in call.ids end)
  end

  defp pop_call(state, ref) do
    {call, calls} = Map.pop(state.calls, ref)
    if call, do: Process.demonitor(call.monitor, [:flush])
    {call, %{state | calls: calls}}
  end

  defp note_failure(state, _agent_id, class) when class in [:decide, :no_place, :no_place_ever],
    do: state

  defp note_failure(state, agent_id, _class) do
    now = now()
    run = state.runs[agent_id] || %{since: now}
    put_in(state, [:runs, agent_id], Map.put(run, :last, now))
  end

  # Read when a call begins, so a run ends while nothing happens at all.
  defp drop_quiet_runs(state) do
    busy = MapSet.new(state.calls, fn {_ref, call} -> call.agent_id end)
    since = now() - config()[:quiet_ms]

    runs =
      Map.filter(state.runs, fn {agent_id, run} ->
        run.last >= since or MapSet.member?(busy, agent_id)
      end)

    %{state | runs: runs}
  end

  defp remember(state, agent_id, ids, why, wait_ms) do
    Enum.reduce(ids, state, fn id, state ->
      key = {agent_id, id}
      state = disarm(state, key)
      failure = %{why: why, timer: nil, token: nil}

      failure =
        if in_progress?(state, agent_id, id) do
          failure
        else
          token = make_ref()
          timer = Process.send_after(self(), {:quiet, key, token}, wait_ms)
          %{failure | token: token, timer: timer}
        end

      put_in(state, [:failures, key], failure)
    end)
  end

  defp disarm(state, key) do
    case state.failures[key] do
      nil ->
        state

      failure ->
        cancel(failure)
        put_in(state, [:failures, key], %{failure | timer: nil, token: nil})
    end
  end

  defp forget(state, agent_id, ids) do
    Enum.reduce(ids, state, fn id, state ->
      {failure, failures} = Map.pop(state.failures, {agent_id, id})
      if failure, do: cancel(failure)
      %{state | failures: failures}
    end)
  end

  defp cancel(%{timer: nil}), do: :ok
  defp cancel(%{timer: timer}), do: Process.cancel_timer(timer)

  defp now, do: System.monotonic_time(:millisecond)
end
