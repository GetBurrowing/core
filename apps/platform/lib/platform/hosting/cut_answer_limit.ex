defmodule Platform.Hosting.CutAnswerLimit do
  @moduledoc """
  Ends a Claude Code turn whose answers keep being cut off (task 01a29e24).

  An answer that is cut at the output limit is charged like any other, and the
  engine tries again. So that one message has a bound, core's LLM relay
  (`PlatformWeb.AgentLlmRelayController`) asks `check/4` before it sends a main
  call to the gateway, and reports how each answer ended with `ended/2`. After
  `max` cut answers in a row, or `max_total` for one message, the relay answers
  the next call itself, with a short normal answer that ends the turn.

  Codex too (task 01a2ad97-697c), where a cut answer ends the turn at once unless it
  held a whole tool call (`Platform.Hosting.CodexAnswer`): only those count here. Pi
  stops by itself (measured).

  Config, `config :platform, Platform.Hosting.CutAnswerLimit`, read per call:

    * `max` (6): cut answers in a row. Models change their approach after one or
      two, and Claude Code itself allows a row of 5 before a good answer;
    * `max_total` (20): cut answers of one message, good tool calls between them
      or not, so that good calls in between don't take the bound away.

  Token numbers are never read: the limit differs per model and changes.

  ## The rule

  One row per THREAD: the agent, and `x-claude-code-agent-id` for a sub-agent
  (else `:main`); on Codex the agent and its `thread-id`, one per space. It holds both
  counts, whether the last bad answer was cut or
  broken, and the message ids the thread's requests carried.

  A request that carries an id the row does not hold is a new message: both
  counts start again. Fewer ids, or none, change nothing: compaction can drop a
  tag in the middle of a turn, also the older of two.

  Ids are only ever ADDED, by a new message too, and go with the row. `check/4`
  hands out the ROW's ids, so everyone the turn is for is told. Some may belong to
  turns that are long over. That is harmless: `Platform.Chat.ReplyFailure` tells
  only people whose message still waits for an answer. A row keeps the newest
  50, because an agent that is always busy never loses its row.

  An answer, by `ended/2`:

    * `:cut`, with or without a tool call: one more in both counts;
    * `:broken`, a stream that broke after it had started: one more in the row.
      NOT in the total: it is no cut answer, and Claude Code ends a run of them
      itself, after 11 or 12;
    * `:tool_use`, a good answer with a tool call: work goes on, so the row starts
      again. The total stays;
    * `:other`, a good answer without one: nothing. It is the end of the turn or
      the answer to a compaction, which must not start the row again.

  A call that failed or was refused is not reported and changes nothing.

  The turn is ended when a count has reached its number, the last bad answer was a
  CUT one, and the request is in the tool loop: its last message that is not a
  system message ends with a `tool_result`. Everything else is let through and
  counted. That matters for a compaction: Claude Code would take our answer for the
  summary, and the conversation would be gone. After a broken stream nothing is
  ended, because an answer may still arrive on a late try.

  At twice `max` in a row ANY request is ended, with an error. Claude Code ends
  such a row by itself today; this is for a version that changes its requests.

  An ended turn deletes the row, so the next message, which may begin with a
  compaction that still carries only the old ids, starts from 0.

  ## Known limits

    * A long job with many good tool calls is never stopped for its length. One
      with `max_total` cut answers is, however many good calls lie between them.
    * An agent that works for itself gets no new message, so its counts run on
      from one turn into the next until a good tool call (the row) or an hour
      without a call (both). A turn is then ended after fewer cut answers than its
      own.
    * A main agent that starts one sub-agent after another: each has its own row.
      `Platform.Hosting.AgentGuard` and the install's monthly limit are the bound.
    * The relay hands an answer on before it reads it, so the engine's next request
      can meet a count that is one too low: one more charged call.
    * A row with several cut compactions in it might have recovered later. Seen
      only with a gateway that cuts everything.
    * The counts are per node and lost on restart: at most as many again.

  ## State

  An ETS table that this process owns and prunes; every read and write runs in the
  caller. Rows not touched for an hour go. No other clock: a tool may run long.
  Without the table there is no limit, and nothing raises.
  """

  use GenServer

  @table __MODULE__
  @defaults [max: 6, max_total: 20]
  @prune_every_ms 60_000
  @keep_ms 60 * 60 * 1000
  @max_ids 50

  # {key, row, total, last bad answer, message ids, touched}
  @row 2
  @total 3
  @last 4
  @touched 6

  @typedoc "One conversation of an agent: its own, or, as a binary, a sub-agent's."
  @type thread :: :main | {:codex, binary() | nil} | binary()
  @type outcome :: :cut | :broken | :tool_use | :other
  @type counts :: %{ids: [binary()], row: non_neg_integer(), total: non_neg_integer()}

  @doc "The numbers, defaults filled in."
  @spec config() :: keyword()
  def config, do: Keyword.merge(@defaults, Application.get_env(:platform, __MODULE__, []))

  @doc """
  May this request go to the gateway? `message_ids` are those it carries, oldest first,
  `last_message` is `last_message/1` of its messages.

    * `:ok`: yes;
    * `{:end_turn, counts}`: answer it with a normal answer that ends the turn;
    * `{:stop, counts}`: answer it with an error the engine does not retry.

  `counts.ids` are the messages to tell: none for a sub-agent, whose main agent
  goes on.
  """
  @spec check(binary(), thread(), [binary()], map() | nil) ::
          :ok | {:end_turn, counts()} | {:stop, counts()}
  def check(agent_id, thread, message_ids, last_message) do
    key = {agent_id, thread}
    # A long conversation can carry more than a row keeps. Without this cut the
    # oldest would look new in every request, and the counts never get anywhere.
    carried = Enum.take(message_ids, -@max_ids)

    case :ets.lookup(@table, key) do
      [{^key, row, total, last, ids, _touched}] ->
        if carried -- ids == [] do
          :ets.update_element(@table, key, {@touched, now()})
          counts = %{ids: to_tell(thread, ids), row: row, total: total}
          verdict(key, last, counts, last_message)
        else
          start(key, Enum.take((ids -- carried) ++ carried, -@max_ids))
        end

      [] ->
        start(key, carried)
    end
  rescue
    # No table: its owner restarts.
    ArgumentError -> :ok
  end

  @doc "The answer to a request of `thread` ended. Nil is a call that is not counted."
  @spec ended({binary(), thread()} | nil, outcome()) :: :ok
  def ended(nil, _outcome), do: :ok
  def ended(_key, :other), do: :ok

  def ended(key, outcome) do
    case outcome do
      :cut -> count(key, [{@row, 1}, {@total, 1}], :cut)
      :broken -> count(key, [{@row, 1}], :broken)
      :tool_use -> :ets.update_element(@table, key, [{@row, 0}, {@touched, now()}])
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  The messages the turn of `key` is for, once `check/4` let a request through: the
  row's, or `carried` when there is no row. For `finish/2`, when its answer is over.
  """
  @spec turn_ids({binary(), thread()}, [binary()]) :: [binary()]
  def turn_ids(key, carried) do
    case :ets.lookup(@table, key) do
      [{^key, _row, _total, _last, ids, _touched}] -> ids
      [] -> carried
    end
  rescue
    ArgumentError -> carried
  end

  @doc """
  The turn that was for `ids` (`turn_ids/2`) is over. Answers whom to tell and
  forgets the row, unless somebody has written since: that is the next turn's row,
  and who wrote is not told of this one's end.
  """
  @spec finish({binary(), thread()}, [binary()]) :: [binary()]
  def finish({_agent_id, thread} = key, ids) do
    :ets.match_delete(@table, {key, :_, :_, :_, ids, :_})
    to_tell(thread, ids)
  rescue
    ArgumentError -> to_tell(thread, ids)
  end

  @doc """
  The last of a request's messages, or items on Codex, that is not a system or
  developer message: a hook's text comes as one, after the tool result. Nil when
  there is none.
  """
  @spec last_message(term()) :: map() | nil
  def last_message(messages) when is_list(messages) do
    messages
    |> Enum.reverse()
    |> Enum.find(&(is_map(&1) and &1["role"] not in ["system", "developer"]))
  end

  def last_message(_messages), do: nil

  # A new message, or a thread's first request. Without an id there is nothing
  # to remember yet: `ended/2` makes the row.
  defp start(_key, []), do: :ok

  defp start(key, message_ids) do
    :ets.insert(@table, {key, 0, 0, nil, message_ids, now()})
    :ok
  end

  defp verdict(key, :cut, counts, last_message) do
    config = config()

    cond do
      in_tool_loop?(last_message) and
          (counts.row >= config[:max] or counts.total >= config[:max_total]) ->
        :ets.delete(@table, key)
        {:end_turn, counts}

      counts.row >= 2 * config[:max] ->
        :ets.delete(@table, key)
        {:stop, counts}

      true ->
        :ok
    end
  end

  defp verdict(_key, _broken_or_none, _counts, _last_message), do: :ok

  defp in_tool_loop?(%{"content" => [_ | _] = blocks}),
    do: match?(%{"type" => "tool_result"}, List.last(blocks))

  # Codex: `function_call_output` and its like.
  defp in_tool_loop?(%{"type" => type}) when is_binary(type),
    do: String.ends_with?(type, "_output")

  defp in_tool_loop?(_message), do: false

  # A sub-agent's main agent goes on.
  defp to_tell(thread, _ids) when is_binary(thread), do: []
  defp to_tell(_thread, ids), do: ids

  defp count(key, steps, last) do
    :ets.update_counter(@table, key, steps, {key, 0, 0, nil, [], now()})
    :ets.update_element(@table, key, [{@last, last}, {@touched, now()}])
  end

  defp now, do: System.monotonic_time(:millisecond)

  # ── Server: owns the table, prunes it ─────────────────────────────────

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      write_concurrency: true,
      read_concurrency: true
    ])

    Process.send_after(self(), :prune, @prune_every_ms)
    {:ok, nil}
  end

  @impl GenServer
  def handle_info(:prune, state) do
    :ets.select_delete(@table, [
      {{:_, :_, :_, :_, :_, :"$1"}, [{:<, :"$1", now() - @keep_ms}], [true]}
    ])

    Process.send_after(self(), :prune, @prune_every_ms)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}
end
