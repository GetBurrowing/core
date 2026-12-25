defmodule Platform.Chat.ReplyFailure.FailedCalls do
  @moduledoc """
  When a failed model call becomes a line in chat (task 01a29c1b), and when a
  row of cut-off answers does (task 01a29e0c).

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
    * `:decide`: the request itself was refused (a 400). Claude Code changes it
      and tries again within a moment: the line is posted after `decide_ms`
      (5 s) without a newer call;
    * `:cut_off`: the call worked, but its answer was cut off. See below.

  While another call that carries the same message is still in progress, nothing
  is said about that message: that call decides. A timer runs only for a message
  with a failure and no call in progress.

  The times are `config :platform, :reply_failure_engine_retry`, read per call.

  ## Answers that were cut off

  Measured on Claude Code 2.1.354, interactive, against a gateway that answers
  at once. When an answer is cut at the output limit, or for lack of context,
  Claude Code asks again within 0.1 s, or within 1.7 s through core on a machine
  with all its cores busy. After 4 such answers in a row it stops, without a word
  in chat. A `tool_use` block in the answer, whole or cut, starts
  its count again; a whole call is run first, however long that takes.

  THE SIGN that it gave up is a cut answer WITHOUT a `tool_use` block (`CutAnswer`
  reads that) and then no newer call that carries the message for `cut_ms` (10 s,
  six times the longest pause seen). There is no tool to wait for, so that
  silence cannot be work. The answers are NOT counted: compaction can come in
  between, whose own calls carry the tag and can be cut too, and the number
  belongs to one version. Measure the pause again when that version changes.

  One case has no silence. A message that arrives in the middle is held, and
  goes out within 0.05 s of the end of the turn, in a request that carries the
  old tag as well. So a newer call that carries an id the cut one did not is a
  new turn: the messages of the cut call are told then. Only after a cut answer:
  after other failures a new id proves nothing. The new message is not told for a
  turn it was not part of; if its own turn is cut, it gets its own line.

  The relay hands an answer on before it reads it, so that newer call can begin
  BEFORE the verdict on the cut one. `failed/4` therefore looks at the calls that
  began later: one with the same ids means no timer, one with a new id means tell
  now.

  The service worked, so a cut answer ends the failure run, as a success does.

  Known limits:

    * CUT FILE WRITES are not told from here, as the engine goes on after them.
      `Platform.Hosting.CutAnswerLimit` ends such a turn (task 01a29e24). The
      relay then gives that call the verdict `ended/1` and posts this same line
      itself. Whichever of the two comes first, a message has one line;
    * an agent whose last act was a post, also a short "On it", and that then runs
      out of room has replied: no line. After a tool that followed the post, it
      has not, and the line is this one (`ReplyFailure.UnfinishedTurn`);
    * when a turn gives up while a background sub-agent still runs, Claude Code
      wakes up when that one ends, and may answer after the line;
    * when compaction loses the tag, the message is left to the watchdog;
    * when the agent's own queued work starts right after the turn gave up, it
      carries the old tag and no new id, and is taken for the same turn: no line
      until that is cut too, or the watchdog's;
    * a post about something else hides the line, as for every failed call.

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

  @defaults [retry_ms: 60_000, decide_ms: 5_000, quiet_ms: 60_000, cut_ms: 10_000]
  @call_timeout_ms 1_000

  @typedoc "One tracked call: whose, which, and the messages it carries."
  @opaque call :: {agent_id :: binary(), reference(), ReplyFailure.said()}
  @type class :: :stop | :retry | :broken | :decide | :cut_off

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
    said =
      for %{message_id: id, reason: reason} = record <- Dedupe.waiting(agent_id, message_ids),
          ReplyFailure.addressed_reason?(reason),
          into: %{},
          do: {id, Map.take(record, [:owed_since, :after_last_post?])}

    if said != %{} do
      call = {agent_id, make_ref(), said}
      _ = request({:started, call, message_ids, self()})
      call
    end
  rescue
    # The table is gone while its owner restarts.
    ArgumentError -> nil
  end

  @doc "The call ended with a whole answer. A later verdict on it does nothing."
  @spec succeeded(call() | nil) :: :ok
  def succeeded(nil), do: :ok

  def succeeded({_agent_id, ref, _said}) do
    _ = request({:succeeded, ref})
    :ok
  end

  @doc "The call ended with a refusal, which tells its people itself."
  @spec ended(call() | nil) :: :ok
  def ended(nil), do: :ok

  def ended({_agent_id, ref, _said}) do
    _ = request({:ended, ref})
    :ok
  end

  @doc """
  The call failed. `:give_up`: its people have been told, and the engine must
  not try again. `:wait`: let it.
  """
  @spec failed(call() | nil, class(), ReplyFailure.cause(), map()) :: :give_up | :wait
  def failed(nil, _class, _cause, _details), do: :wait

  def failed({agent_id, ref, said} = call, class, cause, details) do
    ids = Map.keys(said)
    # A cut answer's new turn may have written over what this request said.
    said = if class == :cut_off, do: said, else: %{}

    with [_ | _] = waiting <- ReplyFailure.still_waiting_ids(agent_id, ids, said),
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
        cond do
          ReplyFailure.after_last_post?(agent_id, ids, said) ->
            request({:watch, ref, class, {cause, details}})

          class == :cut_off ->
            succeeded(call)

          true ->
            ended(call)
        end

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

  # calls:    ref => %{agent_id, ids, said, carried, n, monitor}, the calls in
  #           progress. `ids` wait, `said` is what the request said of each,
  #           `carried` are all it had, `n` orders
  # runs:     agent_id => %{since, last}, the failure runs
  # failures: {agent_id, message_id} => %{why, cut, timer, token}. `cut` is the
  #           cut call's `carried` and `said`, nil for every other class
  @empty %{calls: %{}, runs: %{}, failures: %{}}

  @impl true
  def init(_opts), do: {:ok, @empty}

  @impl true
  def handle_call({:started, {agent_id, ref, said}, carried, pid}, _from, state) do
    ids = Map.keys(said)

    call = %{
      agent_id: agent_id,
      ids: ids,
      said: said,
      carried: carried,
      n: System.unique_integer([:monotonic]),
      monitor: Process.monitor(pid)
    }

    state =
      state
      |> tell_cut_turns(call)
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
        cut = if class == :cut_off, do: Map.take(call, [:carried, :said])

        state =
          state
          |> forget(agent_id, due)
          |> remember(agent_id, waiting -- due, why, wait_ms(class), cut)

        # A cut answer's new turn may have begun before this verdict came.
        next = next_call(state, call)
        state = if next, do: tell_cut(state, next, waiting), else: state

        {:reply, if(due == [], do: :wait, else: {:give_up, due}), state}
    end
  end

  # No line can come of it, so it is no part of the failure run either. A cut
  # answer did come: it ends that run.
  def handle_call({:watch, ref, class, why}, _from, state) do
    case pop_call(state, ref) do
      {nil, state} ->
        {:reply, :ok, state}

      {call, state} ->
        state = if class == :cut_off, do: note_failure(state, call.agent_id, class), else: state
        cut = if class == :cut_off, do: Map.take(call, [:carried, :said])
        {:reply, :ok, remember(state, call.agent_id, call.ids, why, wait_ms(class), cut)}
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

        # A dead process says nothing about the cause: keep what is known of
        # an outage. An earlier cut answer says nothing about this call.
        state =
          Enum.reduce(call.ids, state, fn id, state ->
            why =
              case state.failures[{call.agent_id, id}] do
                %{why: why, cut: nil} -> why
                _ -> {:unknown, %{}}
              end

            remember(state, call.agent_id, [id], why, wait_ms(:broken), nil)
          end)

        {:noreply, state}

      nil ->
        {:noreply, state}
    end
  end

  # Only the timer that is still set: one cancelled too late has another token.
  def handle_info({:quiet, {agent_id, id} = key, token}, state) do
    case state.failures[key] do
      %{token: ^token, why: why, cut: cut} ->
        post(agent_id, id, why, cut)
        {:noreply, forget(state, agent_id, [id])}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # `call` has just begun. The cut turns it proves over are those whose timer
  # runs: without one, a later call of that turn is still in progress and has
  # its own verdict to come.
  defp tell_cut_turns(state, %{agent_id: agent_id} = call) do
    ids = for {{^agent_id, id}, %{timer: timer}} when timer != nil <- state.failures, do: id
    tell_cut(state, call, ids)
  end

  # The agent's first call still in progress that began after `call`.
  defp next_call(state, call) do
    state.calls
    |> Map.values()
    |> Enum.filter(&(&1.agent_id == call.agent_id and &1.n > call.n))
    |> Enum.min_by(& &1.n, fn -> nil end)
  end

  # Tell those of `ids` whose turn ended on a cut answer, if `call`, begun
  # after it, carries a message that turn did not.
  defp tell_cut(state, %{agent_id: agent_id, carried: carried}, ids) do
    over =
      for id <- ids,
          %{cut: %{} = cut, why: why} <- [state.failures[{agent_id, id}]],
          carried -- cut.carried != [] do
        post(agent_id, id, why, cut)
        id
      end

    forget(state, agent_id, over)
  end

  # The DB work never runs in this server. A cut turn goes by what its own request
  # said: the new turn's request says nothing more of a turn that is over.
  defp post(agent_id, id, {cause, details}, cut) do
    said = if cut, do: cut.said, else: %{}

    Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
      try do
        ReplyFailure.notify_failed_call(agent_id, cause, details, [id], said)
      rescue
        # A test's sandbox owner can be gone by the time a timer fires.
        DBConnection.OwnershipError -> :ok
      end
    end)
  end

  # The messages to tell now, on this very answer.
  defp due(:stop, _state, _agent_id, waiting), do: waiting

  defp due(:retry, state, agent_id, waiting) do
    if now() - state.runs[agent_id].since >= config()[:retry_ms],
      do: Enum.reject(waiting, &in_progress?(state, agent_id, &1)),
      else: []
  end

  defp due(_class, _state, _agent_id, _waiting), do: []

  defp wait_ms(:decide), do: config()[:decide_ms]
  defp wait_ms(:cut_off), do: config()[:cut_ms]
  defp wait_ms(_class), do: config()[:quiet_ms]

  defp in_progress?(state, agent_id, id) do
    Enum.any?(state.calls, fn {_ref, call} -> call.agent_id == agent_id and id in call.ids end)
  end

  defp pop_call(state, ref) do
    {call, calls} = Map.pop(state.calls, ref)
    if call, do: Process.demonitor(call.monitor, [:flush])
    {call, %{state | calls: calls}}
  end

  defp note_failure(state, _agent_id, :decide), do: state

  defp note_failure(state, agent_id, :cut_off),
    do: %{state | runs: Map.delete(state.runs, agent_id)}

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

  defp remember(state, agent_id, ids, why, wait_ms, cut) do
    Enum.reduce(ids, state, fn id, state ->
      key = {agent_id, id}
      state = disarm(state, key)
      failure = %{why: why, cut: cut, timer: nil, token: nil}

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
