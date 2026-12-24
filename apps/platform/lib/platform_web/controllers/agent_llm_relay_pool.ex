defmodule PlatformWeb.AgentLlmRelayPool do
  @moduledoc """
  The connections metered agents' model calls take to the usage gateway (task
  01a29e90): how many there are, and what a call gets when none is free.

  An answer streams over its connection until its end, so a call holds one for
  as long as the model writes.

  ## The numbers

    * A POOL OF ITS OWN. Req starts one pool for each set of options, and
      everybody with the same options shares it. With the `connect_options` most
      of core uses, long agent streams would take the connections away from
      meeting transcription and the Burrow Cloud link. `:size` is what makes
      these options different from theirs.
    * 50 CONNECTIONS for each gateway host. A Claude agent holds one stream and
      makes short calls beside it, a Codex agent one for each conversation it is
      in, so 50 is about 25 agents with two calls each at the same moment. More
      would not help: the gateway's own limit on connections to a model provider
      is shared by all installs. Raise this only together with that. And no size
      stops an agent that runs away, as each may start 60 calls a minute, so a
      call that finds no connection must do no harm.
    * 5 SECONDS to wait for one. Ordinary answers take 5 to 60 seconds, so
      connections come free many times in 5. A longer wait would keep calls
      queued whose engine has gone, which core cannot see, and engines try again
      by themselves: a failing Codex turn makes about 30 calls, so with this wait
      it has about 3 minutes of chances.
      It waits IN TURNS OF 1 SECOND and asks again after each. When a call is given
      up, its process is killed, and `nimble_pool` 1.1.0 then frees the place without
      looking at who waits for it: only a call that asks anew, or the end of another,
      gets the queue going. Without the turns a call could wait its 5 seconds beside
      a free place. The price: while the pool stays full, a waiting call can be
      overtaken by newer ones, and be refused after its 5 seconds.
    * 10 SECONDS to connect, as elsewhere in core.

  ## No connection

  `post/3` answers `{:error, :pool_full}` when the wait is over and
  `{:error, :no_connection}` when the pool stopped under a waiting call. Both
  come before anything is sent, so the call was free. Everything else is what
  `Req.post/2` does, also what it raises.

  Finch has no exception of its own for a full pool, so it is known by the start
  of its message. Should a later Finch change that text, such a call is raised
  and counts, which is the safe side, and `AgentLlmRelayPoolTest`, which fills a
  real pool, goes red.

  ## An answer that does not begin (task 01a29e21)

  A gateway can take a call and never answer it. A STREAMED call is therefore given
  up when its answer has not begun (`PlatformWeb.AgentLlmAnswerStart`) within
  `not_begun_ms/2`: the connection is closed and the call is
  `{:error, :not_begun}`. Once the answer has begun only the request's
  `receive_timeout` holds, 600 s between two pieces, so that long thinking in the middle
  of an answer is not cut. That is also why the limit is not simply a smaller
  `receive_timeout`: Finch has one for the whole answer.

    * THE GATEWAY GIVES UP FIRST, so that it frees what it holds for the call. It
      says per model when, `answer_start_ms` in its `/models`, and core waits
      20 s longer: they cover the wait for a connection and the time to connect.
      Without that field its usual 240 s are assumed.
    * NEVER LESS THAN 80 s and never more than 620 s, whatever the gateway says.
    * CODEX AT MOST 280 s: it gives a silent stream up by itself after 300 s and
      sends the call again, so core must have ended it before.

  A call that is not streamed has no such limit: its first byte is its end.

  Finch blocks in the request, so every call's request runs in a linked task that
  hands over each piece and waits for the word before it reads the next. `into:` runs in the
  caller, with its process dictionary and its connection to the engine; what it
  changes in Req's `{request, response}` is there for the next piece and in the
  result. The two processes end together. The web server keeps the caller for the
  connection's next request, so none of the task's messages are left behind, nor
  what `nimble_pool` still sends when a wait for a connection ends.

  A full pool is logged once a minute and node, with no agent: it is about all of
  them. To find the cause, look for the agents that hold long calls.
  """

  require Logger

  alias Platform.Hosting.AgentGuard
  alias PlatformWeb.AgentLlmAnswerStart

  @size 50
  @pool_timeout_ms 5_000
  @connect_timeout_ms 10_000
  @turn_ms 1_000

  # In ms: what the gateway waits when it does not say, how much longer core does,
  # and the least and the most.
  @gateway_waits 240_000
  @longer 20_000
  @least 80_000
  @most 620_000
  @codex_most 280_000

  @doc """
  The Req options for a call to the gateway. `overrides` replace single ones
  inside `:finch`, for a test. Req refuses `:connect_options` beside them.
  """
  @spec options(keyword()) :: keyword()
  def options(overrides \\ []) do
    [
      finch:
        Keyword.merge(
          [
            size: @size,
            pool_timeout: @pool_timeout_ms,
            conn_opts: [transport_opts: [timeout: @connect_timeout_ms]]
          ],
          overrides
        )
    ]
  end

  @doc """
  How long a streamed call may wait for its answer to begin, in ms. `model` is the
  gateway's word on the agent's model, or nil (`AgentUsage.known_model/1`).
  `config :platform, #{inspect(__MODULE__)}, not_begun_ms:` replaces it, for a test.
  """
  @spec not_begun_ms(:messages | :responses, map() | nil) :: pos_integer()
  def not_begun_ms(kind, model) do
    setting(:not_begun_ms) || limit(kind, model)
  end

  defp setting(key), do: Application.get_env(:platform, __MODULE__, [])[key]

  defp limit(:responses, model), do: min(limit(:messages, model), @codex_most)

  defp limit(_kind, model) do
    gateway =
      case model do
        %{"answer_start_ms" => ms} when is_integer(ms) and ms > 0 -> ms
        _ -> @gateway_waits
      end

    (gateway + @longer) |> max(@least) |> min(@most)
  end

  @doc """
  `Req.post/2` with `opts`, whose `:into` is a function of a piece, but a call that
  got no connection returns an error. `call`:

    * `:not_begun_ms`: the call is streamed, and is `{:error, :not_begun}` when its
      answer has not begun after this many ms;
    * `:begun`: a function called once, when a 2xx answer begins, before its first
      piece is passed on.
  """
  @spec post(Req.Request.t(), keyword(), keyword()) ::
          {:ok, Req.Response.t()}
          | {:error, :pool_full | :no_connection | :not_begun | Exception.t()}
  def post(%Req.Request{} = req, opts, call \\ []) do
    {into, opts} = Keyword.pop!(opts, :into)

    state = %{
      into: into,
      begun: Keyword.get(call, :begun, fn -> :ok end),
      start: AgentLlmAnswerStart.new()
    }

    until = if ms = call[:not_begun_ms], do: now() + ms, else: :infinity
    wait_ms = get_in(req.options, [:finch, :pool_timeout]) || @pool_timeout_ms
    result = in_turns(req, wait_ms, &run(&1, opts, state, until))

    if result == {:error, :pool_full}, do: log_pool_full(req)
    result
  end

  # `fun` with a request that waits at most a turn for its connection, until it got
  # one or `wait_ms` are over.
  defp in_turns(req, wait_ms, fun) do
    turn_ms = min(wait_ms, setting(:turn_ms) || @turn_ms)

    case connected(fn -> fun.(Req.merge(req, finch: turn(req, turn_ms))) end) do
      {:error, :pool_full} when wait_ms > turn_ms -> in_turns(req, wait_ms - turn_ms, fun)
      result -> result
    end
  end

  defp turn(req, turn_ms), do: Keyword.put(req.options[:finch] || [], :pool_timeout, turn_ms)

  defp connected(fun) do
    fun.()
  rescue
    exception in RuntimeError ->
      if pool_full?(exception),
        do: {:error, :pool_full},
        else: reraise(exception, __STACKTRACE__)
  catch
    :exit, {_reason, {NimblePool, :checkout, _args}} -> {:error, :no_connection}
  end

  # Tells `begun` when this piece is the beginning.
  defp start(%{start: :begun} = state, _resp, _data), do: state

  defp start(state, resp, data) do
    type = resp |> Req.Response.get_header("content-type") |> List.first()

    case AgentLlmAnswerStart.feed(state.start, resp.status, type, data) do
      {:waiting, start} ->
        %{state | start: start}

      :begun ->
        if resp.status in 200..299, do: state.begun.()
        %{state | start: :begun}
    end
  end

  # ── The request, in a task ────────────────────────────────────────────

  # The task gets nothing of the caller's but the request, whose body is one shared
  # binary. What it raises is raised again here.
  defp run(req, opts, state, until) do
    caller = self()
    tag = make_ref()

    task =
      Task.async(fn ->
        opts = Keyword.put(opts, :into, &hand_over(caller, tag, &1, &2))
        send(caller, {tag, :ended, ending(fn -> Req.post(req, opts) end)})
        :ok
      end)

    try do
      relay(Map.merge(state, %{tag: tag, task: task, until: until, acc: {req, nil}}))
    after
      stop(task, tag)
    end
  end

  defp ending(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {:broke, kind, reason, __STACKTRACE__}
  end

  # In the task: one piece, and then the caller's word. Until it comes nothing more
  # is read, so a slow engine slows the gateway down.
  defp hand_over(caller, tag, {:data, data}, {_req, resp} = acc) do
    news = if Process.put(tag, resp) == resp, do: :same, else: resp
    send(caller, {tag, :piece, data, news})

    receive do
      {^tag, verdict} -> {verdict, acc}
    end
  end

  defp relay(%{tag: tag, task: %{ref: monitor}, acc: {_req, passed}} = state) do
    receive do
      {^tag, :piece, data, news} ->
        piece(state, data, news)

      # With what `into:` made of the response.
      {^tag, :ended, {:ok, {:ok, resp}}} ->
        {:ok, passed || resp}

      {^tag, :ended, {:ok, error}} ->
        error

      {^tag, :ended, {:broke, kind, reason, stacktrace}} ->
        :erlang.raise(kind, reason, stacktrace)

      # Somebody killed it. `stop/2` still waits for this message.
      {:DOWN, ^monitor, _, _, reason} = down ->
        send(self(), down)
        exit(reason)
    after
      left(state) -> {:error, :not_begun}
    end
  end

  defp piece(%{acc: {req, passed}} = state, data, news) do
    resp = if news == :same, do: passed, else: news
    state = start(state, resp, data)
    {verdict, acc} = state.into.({:data, data}, {req, resp})

    if left(state) == 0 do
      {:error, :not_begun}
    else
      send(state.task.pid, {state.tag, verdict})
      relay(%{state | acc: acc})
    end
  end

  defp left(%{start: :begun}), do: :infinity
  defp left(%{until: :infinity}), do: :infinity
  defp left(%{until: until}), do: max(until - now(), 0)

  # Killing the task closes its connection and frees the place in the pool.
  defp stop(task, tag) do
    Process.unlink(task.pid)
    _ = Task.shutdown(task, :brutal_kill)
    flush(tag, task.pid)
  end

  defp flush(tag, pid) do
    receive do
      {^tag, _, _} -> flush(tag, pid)
      {^tag, _, _, _} -> flush(tag, pid)
      {:EXIT, ^pid, _} -> flush(tag, pid)
    after
      0 -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp pool_full?(%RuntimeError{message: message}),
    do: String.starts_with?(message, "Finch was unable to provide a connection")

  defp log_pool_full(req) do
    if AgentGuard.first_this_minute?(:pool_full) do
      finch = req.options[:finch] || []

      Logger.warning(
        "[agent_llm_relay] pool full: all #{finch[:size]} connections to the gateway " <>
          "stayed busy for #{finch[:pool_timeout]} ms"
      )
    end
  end
end
