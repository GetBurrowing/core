defmodule Platform.Chat.ReplyFailure.Dedupe do
  @moduledoc """
  Dedupe state for `Platform.Chat.ReplyFailure` notices (task 01a10322
  stage 1).

  Owns the `:chat_reply_failure_notices` ETS table for its lifecycle only, the
  same shape as `Platform.Federation.Peers.NonceCache`. `claim/3` runs in the
  caller's process and is never serialised through the server. Its inserts are
  `:ets.insert_new/2`, so two concurrent failures for one agent cannot both
  claim the window.

  Two keys per notice:

    * `{:agent, agent_id}` expires after the dedupe window. While it is live,
      no further notice for that agent is posted, whatever the message.
    * `{:message, agent_id, message_id}` expires after `@message_ttl_ms`, so a
      re-dispatch of the same message after the window still posts nothing.

  `{:told, agent_id, message_id}` says the message HAS its failure line
  (task 01a29c1b). It is not the claim: `claim/4` also claims a message whose
  line the agent window held back, and a post that fails leaves its claim
  behind. In both cases the person sees no line, so nothing may treat the
  message as told. `mark_told/3` writes it once the post has succeeded,
  `told?/3` reads it, and it lives as long as the message claim.

  `{:auth_check, agent_id}` throttles the busy re-check's sign-in question
  to the agent host (`claim_auth_check/3`).

  A third key, `{:pending, agent_id}`, holds the LAST chat message delivered
  to an agent's runtime that has not yet been accounted for (stage 7, see
  `Platform.Chat.ReplyFailure.notify_pending/1`). It expires after
  `pending_ttl_ms/0` and is consumed by `take_pending/2`.

  `{:waiting, agent_id, message_id}` holds EVERY delivered message the agent
  may still owe an answer (task 01a29c15), so a refused model call can tell
  each person who is waiting and not only the last one. `put_waiting/3` writes
  it, `mark_seen/3` stamps when the model was first given the message, and
  `take_waiting/3` consumes it. It lives for `waiting_ttl_ms/0`.

  ## The bound, stated as scope

  This covers repeat failures that reach THIS node while this process has been
  up, and nothing else. A restart wipes it, and a second node keeps its own
  table. Either lets one extra notice through, which is the cheaper failure
  than a lost one.
  """

  use GenServer

  alias Platform.Chat.ReplyFailure.Watchdog

  @table :chat_reply_failure_notices
  @message_ttl_ms 24 * 60 * 60 * 1000
  @sweep_interval_ms 60_000
  @pending_ttl_ms 10 * 60 * 1000
  @waiting_margin_ms 5 * 60 * 1000

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Claim the right to post one notice for `agent_id` about `message_id`.

  Returns `:ok` exactly once per `(agent_id, message_id)` and at most once per
  agent inside `window_ms`; `:duplicate` otherwise.
  """
  @spec claim(binary(), binary(), non_neg_integer(), integer()) :: :ok | :duplicate
  def claim(agent_id, message_id, window_ms, now_ms \\ System.monotonic_time(:millisecond)) do
    message_key = {:message, agent_id, message_id}

    # Both keys are claimed with insert_new, so two concurrent failures for
    # ONE message (the host's needs_login report and the no-reply watchdog's
    # verdict, stage 7 round 2) cannot both post, even with a zero window.
    # A message claimed while the agent window was held stays claimed: at
    # most one notice per message, never a late second one.
    cond do
      not claim_key(message_key, now_ms + @message_ttl_ms, now_ms) ->
        :duplicate

      not claim_key({:agent, agent_id}, now_ms + window_ms, now_ms) ->
        :duplicate

      true ->
        :ok
    end
  end

  @doc """
  Claim the right to post one failure notice for `agent_id` about
  `message_id` with NO agent window: the same `{:message, agent, message}`
  key `claim/4` takes, so a message still gets one notice whichever path
  claims it, but the per-agent window is neither checked nor held. For a
  Voice turn (task 01a2239d stage 6): its waiters end the turn only on the
  notice, so a second person's failure for the same agent inside the window
  must still post one.
  """
  @spec claim_per_message(binary(), binary(), integer()) :: :ok | :duplicate
  def claim_per_message(agent_id, message_id, now_ms \\ System.monotonic_time(:millisecond)) do
    if claim_key({:message, agent_id, message_id}, now_ms + @message_ttl_ms, now_ms),
      do: :ok,
      else: :duplicate
  end

  @doc """
  Note that `message_id` has its failure line from `agent_id`: the notice was
  posted. Only `ReplyFailure.notify/2` calls it, after a successful post.
  """
  @spec mark_told(binary(), binary(), integer()) :: :ok
  def mark_told(agent_id, message_id, now_ms \\ System.monotonic_time(:millisecond)) do
    :ets.insert(@table, {{:told, agent_id, message_id}, now_ms + @message_ttl_ms})
    :ok
  end

  @doc """
  Whether `message_id` has its failure line from `agent_id` (`mark_told/3`).
  Read-only, and live rows only. False rather than a raise when the table is
  gone (its owner is restarting), because the watchdog reads it in its server.
  """
  @spec told?(binary(), binary(), integer()) :: boolean()
  def told?(agent_id, message_id, now_ms \\ System.monotonic_time(:millisecond)) do
    case :ets.lookup(@table, {:told, agent_id, message_id}) do
      [{_key, expires_at}] -> expires_at > now_ms
      [] -> false
    end
  rescue
    ArgumentError -> false
  end

  @doc """
  Claim the right to post one declined-chat notice for `agent_id` about
  `message_id` (task 01a1b20f). Per message only: no agent window, and a
  key of its own, so it neither holds nor is held by a failure notice's
  claims. Returns `:ok` once per pair inside `@message_ttl_ms`.
  """
  @spec claim_message(binary(), binary(), integer()) :: :ok | :duplicate
  def claim_message(agent_id, message_id, now_ms \\ System.monotonic_time(:millisecond)) do
    if claim_key({:declined, agent_id, message_id}, now_ms + @message_ttl_ms, now_ms),
      do: :ok,
      else: :duplicate
  end

  @doc """
  Claim the right to post the Voice front door's one no-agent line for
  `agent_id` about `message_id` (task 01a2239d stage 3). Per message only,
  under a key of its own, like `claim_message/3`: an earlier failure notice's
  agent window never silences it. Returns `:ok` once per pair inside
  `@message_ttl_ms`.
  """
  @spec claim_no_agent(binary(), binary(), integer()) :: :ok | :duplicate
  def claim_no_agent(agent_id, message_id, now_ms \\ System.monotonic_time(:millisecond)) do
    if claim_key({:no_agent, agent_id, message_id}, now_ms + @message_ttl_ms, now_ms),
      do: :ok,
      else: :duplicate
  end

  @typedoc """
  One waiting message. `reason` is the routing reason it was delivered with;
  `seen_at` is when a model call first carried it, nil until then. The last two
  are what the agent's newest call says of its turn (`note_turn/5`): since when
  the rest of an answer is owed, and whether a post was the last thing it did.
  """
  @type waiting :: %{
          message_id: binary(),
          agent_participant_id: binary() | nil,
          reason: atom() | nil,
          seen_at: DateTime.t() | nil,
          owed_since: DateTime.t() | nil,
          after_last_post?: boolean()
        }

  @doc """
  How long a waiting message is kept: the watchdog's busy limit
  (`Watchdog.busy_max_ms/0`) plus 5 minutes. By then the watchdog has told an
  addressed person itself. `pending_ttl_ms/0` is too short for this: a
  message can queue behind a turn that runs longer than 10 minutes.
  """
  @spec waiting_ttl_ms() :: pos_integer()
  def waiting_ttl_ms, do: Watchdog.busy_max_ms() + @waiting_margin_ms

  @doc """
  Remember that `info.message_id` was delivered to `agent_id`'s runtime and
  waits for an answer. A live record for the same message is kept as it is,
  so a redelivery does not clear its `seen_at`; an expired one is replaced.
  """
  @spec put_waiting(binary(), map(), integer()) :: :ok
  def put_waiting(
        agent_id,
        %{message_id: message_id} = info,
        now_ms \\ System.monotonic_time(:millisecond)
      )
      when is_binary(agent_id) and is_binary(message_id) do
    key = {:waiting, agent_id, message_id}

    info = %{
      message_id: message_id,
      agent_participant_id: info[:agent_participant_id],
      reason: info[:reason],
      seen_at: nil,
      owed_since: nil,
      after_last_post?: false
    }

    row = {key, now_ms + waiting_ttl_ms(), info}

    if not :ets.insert_new(@table, row) do
      # Only an expired row goes, so of two concurrent callers one inserts.
      _ = :ets.select_delete(@table, [{{key, :"$1", :_}, [{:"=<", :"$1", now_ms}], [true]}])
      :ets.insert_new(@table, row)
    end

    :ok
  end

  @doc """
  Note that a model call of `agent_id` carried `message_ids`: each one's live
  waiting record gets `seen_at`, the first time only. Ids with no record are
  ignored. One keyed lookup per id and never a table scan, because this runs
  on every model call.
  """
  @spec mark_seen(binary(), [binary()], integer()) :: :ok
  def mark_seen(agent_id, message_ids, now_ms \\ System.monotonic_time(:millisecond))
      when is_binary(agent_id) and is_list(message_ids) do
    for message_id <- message_ids do
      case :ets.lookup(@table, {:waiting, agent_id, message_id}) do
        [{key, expires_at, %{seen_at: nil} = info} = row] when expires_at > now_ms ->
          seen = {key, expires_at, %{info | seen_at: DateTime.utc_now()}}
          # Compare and swap: a record taken since the lookup must not come
          # back, and a concurrent call's earlier stamp must not move.
          :ets.select_replace(@table, [{row, [], [{:const, seen}]}])

        _ ->
          0
      end
    end

    :ok
  end

  @doc """
  Note what a model call that carries `message_ids` says of its turn
  (`Platform.Chat.ReplyFailure.UnfinishedTurn`): the messages in `owed` are owed
  the rest of their answer from now on, `last` had a post as the agent's last act.
  For the others both end. The newest call decides, so a record that changes at
  the same moment keeps what the other call wrote.
  """
  @spec note_turn(binary(), [binary()], [binary()], binary() | nil, integer()) :: :ok
  def note_turn(agent_id, message_ids, owed, last, now_ms \\ System.monotonic_time(:millisecond)) do
    now = DateTime.utc_now()

    for message_id <- message_ids do
      case :ets.lookup(@table, {:waiting, agent_id, message_id}) do
        [{key, expires_at, info} = row] when expires_at > now_ms ->
          noted = %{
            info
            | owed_since: if(message_id in owed, do: now),
              after_last_post?: message_id == last
          }

          # As in `mark_seen/3`: a record taken since the lookup stays gone.
          :ets.select_replace(@table, [{row, [], [{:const, {key, expires_at, noted}}]}])

        _ ->
          0
      end
    end

    :ok
  end

  @doc """
  `agent_id`'s live waiting records among `message_ids`, left where they are.
  One keyed lookup per id, like `mark_seen/3`: it runs on every model call.
  """
  @spec waiting(binary(), [binary()], integer()) :: [waiting()]
  def waiting(agent_id, message_ids, now_ms \\ System.monotonic_time(:millisecond))
      when is_binary(agent_id) and is_list(message_ids) do
    for message_id <- message_ids,
        {_key, expires_at, info} <- :ets.lookup(@table, {:waiting, agent_id, message_id}),
        expires_at > now_ms,
        do: info
  end

  @doc """
  Remove and return `agent_id`'s live waiting records, newest message first:
  those of `{:carried, message_ids}`, or `:all` of them (which scans the
  table). Each record is removed with `:ets.take/2`, so of two concurrent
  callers only one gets it.
  """
  @spec take_waiting(binary(), {:carried, [binary()]} | :all, integer()) :: [waiting()]
  def take_waiting(agent_id, scope, now_ms \\ System.monotonic_time(:millisecond))
      when is_binary(agent_id) do
    records =
      for message_id <- waiting_ids(agent_id, scope),
          {_key, expires_at, info} <- :ets.take(@table, {:waiting, agent_id, message_id}),
          expires_at > now_ms,
          do: info

    # Message ids are UUIDv7: their order is the order of the messages.
    Enum.sort_by(records, & &1.message_id, :desc)
  end

  @doc """
  `agent_id`'s live waiting records without taking any, and since when this
  table has kept them: nil when that is not known (`Platform.Chat.CatchUp`,
  task 01a2ac7d).
  """
  @spec list_waiting(binary(), integer()) :: {DateTime.t() | nil, [waiting()]}
  def list_waiting(agent_id, now_ms \\ System.monotonic_time(:millisecond))
      when is_binary(agent_id) do
    live = [{{{:waiting, agent_id, :_}, :"$1", :"$2"}, [{:>, :"$1", now_ms}], [:"$2"]}]

    case :ets.lookup(@table, :started_at) do
      [{:started_at, started_at}] -> {started_at, :ets.select(@table, live)}
      [] -> {nil, :ets.select(@table, live)}
    end
  rescue
    # No table: its owner is restarting, or this is a web-role node.
    ArgumentError -> {nil, []}
  end

  @doc false
  def note_started(at \\ DateTime.utc_now()), do: :ets.insert(@table, {:started_at, at})

  defp waiting_ids(_agent_id, {:carried, message_ids}), do: message_ids

  defp waiting_ids(agent_id, :all),
    do: :ets.select(@table, [{{{:waiting, agent_id, :"$1"}, :_, :_}, [], [:"$1"]}])

  @doc """
  Claim the right to ask the agent host about `agent_id`'s sign-in on a busy
  re-check (task 01a27560 stage 2). Returns `:ok` when no check was made or
  noted for the agent in the last `interval_ms`, and then holds the claim for
  another `interval_ms`; `:duplicate` otherwise. Per AGENT: N messages waiting
  on one agent cost one host check per interval.
  """
  @spec claim_auth_check(binary(), non_neg_integer(), integer()) :: :ok | :duplicate
  def claim_auth_check(agent_id, interval_ms, now_ms \\ System.monotonic_time(:millisecond)) do
    if claim_key({:auth_check, agent_id}, now_ms + interval_ms, now_ms),
      do: :ok,
      else: :duplicate
  end

  @doc """
  Note that the agent host was just asked about `agent_id`'s sign-in (a
  first verdict, which always asks), starting a new interval. Returns true.
  """
  @spec note_auth_check(binary(), non_neg_integer(), integer()) :: true
  def note_auth_check(agent_id, interval_ms, now_ms \\ System.monotonic_time(:millisecond)) do
    :ets.insert(@table, {{:auth_check, agent_id}, now_ms + interval_ms})
  end

  @doc "How long a delivered message stays pending: 10 minutes."
  @spec pending_ttl_ms() :: pos_integer()
  def pending_ttl_ms, do: @pending_ttl_ms

  @doc """
  Remember `pending` (a map of ids) as the last message delivered to
  `agent_id`'s runtime. Replaces any earlier one.
  """
  @spec put_pending(binary(), map(), integer()) :: :ok
  def put_pending(agent_id, pending, now_ms \\ System.monotonic_time(:millisecond))
      when is_binary(agent_id) and is_map(pending) do
    :ets.insert(@table, {{:pending, agent_id}, now_ms + @pending_ttl_ms, pending})
    :ok
  end

  @doc "Remove and return the live pending message for `agent_id`, or nil."
  @spec take_pending(binary(), integer()) :: map() | nil
  def take_pending(agent_id, now_ms \\ System.monotonic_time(:millisecond))
      when is_binary(agent_id) do
    case :ets.take(@table, {:pending, agent_id}) do
      [{_key, expires_at, pending}] when expires_at > now_ms -> pending
      _ -> nil
    end
  end

  @doc "Deletes every row. Tests use it to model a restart."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  end

  @doc "Deletes rows whose expiry is at or before `now_ms`. Returns the count."
  @spec sweep(integer()) :: non_neg_integer()
  def sweep(now_ms \\ System.monotonic_time(:millisecond)) do
    :ets.select_delete(@table, [
      {{:_, :"$1"}, [{:"=<", :"$1", now_ms}], [true]},
      {{:_, :"$1", :_}, [{:"=<", :"$1", now_ms}], [true]}
    ])
  end

  # Inserts `key` unless a live row holds it. An expired row is replaced, and
  # of two concurrent callers replacing it only one insert_new succeeds.
  defp claim_key(key, expires_at, now_ms) do
    if :ets.insert_new(@table, {key, expires_at}) do
      true
    else
      case :ets.lookup(@table, key) do
        [{^key, old_expiry}] when old_expiry <= now_ms ->
          _ = :ets.select_delete(@table, [{{key, old_expiry}, [], [true]}])
          :ets.insert_new(@table, {key, expires_at})

        _ ->
          false
      end
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :public, write_concurrency: true])
    note_started()
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)
end
