# The core side of scripts/credits-refusal-lines-e2e.sh (task 01a29c15): starts
# core's dev server, a stub Burrow Cloud and stand-in engines, all on 127.0.0.1,
# and drives ONE pass, named in E2E_PASS. Lines starting `E2E ` are the result;
# everything else is core's own log. Exits non-zero when a check failed.
#
# Cases 8, 9, 11 and 13, with the real engines, are in real_engines.exs.
#
# It uses only functions main also has, so it runs against main as the control.
if Mix.env() != :dev, do: raise("dev only")

defmodule Rig.Cloud do
  @moduledoc """
  Burrow Cloud's usage gateway: notes every model call, and answers what `set/1`
  says, or for one agent what `script/2` says. `down/0` closes the port, so a
  connection is refused.
  """
  @behaviour Plug
  import Plug.Conn

  @port 4999
  # Stands in every provider's text. It must never reach a person or core's log.
  @marker "PROVIDER-TEXT-7f3a"

  def base_url, do: "http://127.0.0.1:#{@port}/api/gateway/v1"
  def marker, do: @marker

  def start do
    state = %{mode: :answer, scripts: %{}, calls: [], server: nil}
    {:ok, _} = Agent.start_link(fn -> state end, name: __MODULE__)
    up()
  end

  def up do
    {:ok, server} =
      Bandit.start_link(
        plug: __MODULE__,
        ip: {127, 0, 0, 1},
        port: @port,
        startup_log: false,
        thousand_island_options: [shutdown_timeout: 100]
      )

    Agent.update(__MODULE__, &%{&1 | server: server})
  end

  def down do
    :ok = Supervisor.stop(Agent.get(__MODULE__, & &1.server))
    {:error, :econnrefused} = :gen_tcp.connect({127, 0, 0, 1}, @port, [])
    :ok
  end

  @doc """
  What every agent gets that has no script:

    * `:answer`, a plain JSON answer; `:real_answer`, a stream for a real engine;
    * `{:refuse, status, code, extra}`, one of the gateway's own codes;
    * `{:raw, status, body}`; `{:own_error, status}`, the provider's own error;
      `{:provider_error, status}`, the gateway's word for a provider that failed;
    * `:cut`, a stream that breaks off partway; `:cut_in_call`, one that breaks
      inside a tool call;
    * `{:cut_off, kind}`, an answer that ENDS properly but was cut at the output
      limit (`Rig.Model.cut_off/5`): `:thinking`, `:text`, or `:write`, half a
      call of the file tool, or `:whole_call`, a whole tool call and then half a
      text. `{:cut_off, kind, input_tokens}` reports a full
      context as well. A call without tools gets a normal answer instead;
    * `:tool`, a good call of the shell tool; `:helper`, one that starts a sub-agent,
      for a real engine; `{:say, text}`, a plain answer;
    * `:reply`, a call of the reply tool, for the stand-in engine;
      `:reply_then_cut`, the same from a real one, then only cut thinking;
    * `:summary`, for a compaction, which quotes the message; `:summary_without_tag`;
    * `{:codex, items, ending}`, an answer on the Codex route: see `Rig.Model.codex/4`;
    * `{:after, ms, mode}`, that answer after `ms`;
      `{:trip, agent, mode}`, that answer once the guard has paused the agent;
    * `:context_length`, a Codex conversation that is too large;
    * a function from the request's body to one of these.
  """
  def set(mode), do: Agent.update(__MODULE__, &%{&1 | mode: mode})

  @doc """
  What `agent_id` gets instead: a list, one mode for each main call, the last one
  for all that follow; or a function from the message ids in the body to a mode,
  or from the whole call.
  A call without tools gets the mode of the moment and uses none up.
  """
  def script(agent_id, script),
    do: Agent.update(__MODULE__, &put_in(&1.scripts[agent_id], script))

  @doc "The model calls of `agent_id`: when (ms), with tools or not, which messages."
  def log(agent_id) do
    for call <- Agent.get(__MODULE__, &Enum.reverse(&1.calls)), call.agent == agent_id, do: call
  end

  def calls(agent_id), do: length(log(agent_id))

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "GET", path_info: path} = conn, _opts) do
    case List.last(path) do
      "models" -> json(conn, 200, %{default_model: "stub-claude", models: models()})
      "balance" -> json(conn, 200, %{used_pct: 100, monthly_limit_millicredits: 50_000})
      "usage" -> json(conn, 200, %{by_agent: []})
      _ -> json(conn, 404, %{})
    end
  end

  def call(%{path_info: path} = conn, _opts) do
    {:ok, raw, conn} = read_body(conn, length: 40_000_000)
    [agent_id] = get_req_header(conn, "x-burrow-agent-ref")
    body = Jason.decode!(raw)

    if List.last(path) == "count_tokens" do
      json(conn, 200, %{input_tokens: 10})
    else
      call = %{
        agent: agent_id,
        at: System.os_time(:millisecond),
        main?: match?([_ | _], body["tools"]),
        compaction?: raw =~ "Do NOT call any tools",
        about: about(body, raw =~ "Do NOT call any tools"),
        # Also in a tool's result, or in what a sub-agent brought back.
        holds_stopped?: raw =~ Rig.stopped(),
        # Codex: what its conversation holds.
        input: List.wrap(body["input"]),
        ids:
          ~r/<channel [^>]*message_id=\\*"([0-9a-f-]{36})/
          |> Regex.scan(raw)
          |> Enum.map(&List.last/1)
          |> Enum.uniq()
      }

      respond(conn, Agent.get_and_update(__MODULE__, &next(&1, call)), body)
    end
  end

  # What a request on the Claude route asks for, read from its conversation:
  # `:compaction`, `:suggestion` (of a next question, after a turn), `:helper` (a
  # sub-agent's) or `:turn`; and how the conversation ends.
  defp about(%{"messages" => [_ | _] = messages}, compaction?) do
    last = messages |> Enum.reverse() |> Enum.find(&(&1["role"] != "system"))
    tail = last |> words() |> ending(400)
    said = for %{"role" => role} = m <- messages, do: {role, words(m)}
    asked = for {"user", text} <- said, do: text

    kind =
      cond do
        compaction? -> :compaction
        tail =~ "Reply with ONLY the suggestion" -> :suggestion
        Enum.any?(asked, &(&1 =~ Rig.Model.helper_prompt())) -> :helper
        true -> :turn
      end

    %{
      kind: kind,
      in_loop?: match?([%{"type" => "tool_result"} | _], last["content"] |> List.wrap() |> Enum.reverse()),
      last_said: Enum.find_value(Enum.reverse(said), fn {role, text} -> role == "assistant" && text end),
      ending: said |> Enum.take(-4) |> Enum.map(fn {role, text} -> {role, ending(text, 160)} end),
      summary?: Enum.any?(asked, &(&1 =~ Rig.Model.summary_starts())),
      stopped_text_from_user?: Enum.any?(asked, &(&1 =~ Rig.stopped()))
    }
  end

  defp about(_body, _compaction?), do: %{kind: :turn, in_loop?: false, last_said: nil, ending: [], summary?: false, stopped_text_from_user?: false}

  defp ending(text, length), do: String.slice(text, max(String.length(text) - length, 0), length)

  # A message's own words, without what its tool calls and results hold.
  defp words(%{"content" => text}) when is_binary(text), do: text

  defp words(%{"content" => blocks}) when is_list(blocks) do
    Enum.map_join(blocks, "\n", fn
      %{"type" => "text", "text" => text} -> text
      %{"type" => type} -> "[#{type}]"
      _ -> ""
    end)
  end

  defp words(_message), do: ""

  defp next(state, call) do
    state = %{state | calls: [call | state.calls]}

    case state.scripts[call.agent] do
      nil -> {state.mode, state}
      script when is_function(script, 1) -> {script.(call.ids), state}
      script when is_function(script, 2) -> {script.(call.ids, call), state}
      [mode, _ | _] when not call.main? -> {mode, state}
      [mode, next | rest] -> {mode, put_in(state.scripts[call.agent], [next | rest])}
      [mode] -> {mode, state}
    end
  end

  defp respond(conn, {:refuse, status, code, extra}, _body),
    do: json(conn, status, %{error: Map.put(extra, :code, code)})

  defp respond(conn, {:raw, status, body}, _body), do: json(conn, status, body)

  defp respond(conn, {:own_error, status}, _body),
    do: json(conn, status, %{type: "error", error: %{type: "some_error", message: @marker}})

  defp respond(conn, {:provider_error, status}, _body),
    do: json(conn, status, %{error: %{code: "provider_error", message: @marker}})

  # What the gateway tells Codex about a conversation that is too large.
  defp respond(conn, :context_length, _body) do
    response = %{id: "resp_x", object: "response", status: "failed", output: [], error: %{code: "context_length_exceeded", message: @marker}}
    event = "event: response.failed\ndata: #{Jason.encode!(%{type: "response.failed", response: response})}\n\n"
    conn |> put_resp_content_type("text/event-stream", nil) |> send_resp(200, event)
  end

  defp respond(conn, choose, body) when is_function(choose, 1), do: respond(conn, choose.(body), body)
  defp respond(conn, :answer, _body), do: answer(conn, List.last(conn.path_info))
  defp respond(conn, :real_answer, body), do: Rig.Model.answer(conn, List.last(conn.path_info), body)

  defp respond(conn, {:after, ms, mode}, body) do
    Process.sleep(ms)
    respond(conn, mode, body)
  end

  defp respond(conn, {:trip, agent, mode}, body) do
    {:ok, _} = Platform.Hosting.AgentGuard.trip(agent, "spend")
    respond(conn, mode, body)
  end

  defp respond(conn, {:cut_off, kind}, body), do: respond(conn, {:cut_off, kind, 10}, body)

  defp respond(conn, {:cut_off, kind, input}, %{"tools" => [_ | _]} = body),
    do: Rig.Model.cut_off(conn, List.last(conn.path_info), body, kind, input)

  # A side request, such as a session title.
  defp respond(conn, {:cut_off, _, _}, body), do: respond(conn, :real_answer, body)

  defp respond(conn, mode, body) when mode in [:reply, :reply_then_cut, :summary, :summary_without_tag, :tool, :helper],
    do: apply(Rig.Model, mode, [conn, body])

  defp respond(conn, {:say, text}, body), do: Rig.Model.say(conn, body, text)
  defp respond(conn, {:codex, items, ending}, body), do: Rig.Model.codex(conn, body, items, ending)

  defp respond(conn, mode, _body) when mode in [:cut, :cut_in_call] do
    route = List.last(conn.path_info)
    half = if mode == :cut, do: Rig.Model.half(route), else: Rig.Model.half_call()

    {:ok, _conn} =
      conn
      |> put_resp_content_type("text/event-stream", nil)
      |> send_chunked(200)
      |> chunk(half)

    # How Bandit is told to close the connection without the last chunk.
    raise Bandit.TransportError, message: "cut", error: :closed
  end

  defp answer(conn, "messages") do
    json(conn, 200, %{
      type: "message",
      content: [%{type: "text", text: "On it."}],
      usage: %{input_tokens: 10, output_tokens: 2}
    })
  end

  defp answer(conn, "responses") do
    json(conn, 200, %{
      object: "response",
      output: [%{type: "message", content: [%{type: "output_text", text: "On it."}]}],
      usage: %{input_tokens: 10, output_tokens: 2}
    })
  end

  defp json(conn, status, body) do
    conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))
  end

  # Made-up models and prices.
  defp models do
    for {provider, label, wire, model} <- [
          {"anthropic", "Anthropic", "anthropic_messages", "stub-claude"},
          # A name the real Claude Code knows; the model is this stub.
          {"anthropic", "Anthropic", "anthropic_messages", "claude-sonnet-5-5"},
          {"openai", "OpenAI", "openai_responses", "stub-gpt"}
        ] do
      %{
        provider: provider,
        provider_label: label,
        wire: wire,
        model: model,
        label: model,
        good_for: "Tests",
        is_default: model == "stub-claude",
        price_per_million_micros: %{input_token: "1000000", output_token: "1000000"}
      }
    end
  end
end

defmodule Rig.Engine do
  @moduledoc """
  A stand-in for an agent's runtime and its engine. It is online in
  RuntimePresence, receives core's real attention broadcast, renders the
  `<channel>` tag from that payload the way burrow-cli's bridge does
  (`renderAttention` / `renderBatch` in src/codex/bridge.ts), and calls core's
  relay over HTTP on its route, with the whole conversation in every request.

  In `mode: :retry` it also fails the way the real ones do. As Claude Code
  2.1.354, measured on 22 Dec 2026, on a scale of 1 to 10: a 401, 408, 409, 429
  or 5xx is tried 11 times over 18 s, a 400 four times at once, a 404 twice, all
  others once; an answer with `x-should-retry: false` is the last. An answer that
  was cut off, with no tool call in it, is asked for again at once, 4 times in
  all, and then it stops. A tool call in an answer, whole or cut, starts that
  count again: the next request carries its result, and the messages that arrived
  meanwhile. An answer that breaks off is tried 11 times, as a 502 is. As
  burrow-cli 0.33.0 with Codex: a few tries, of an answer that was cut off as well,
  then one line posted as the agent. Else messages
  that arrive meanwhile wait and go out together in one request.
  """
  use GenServer

  alias Platform.Chat
  alias Platform.Federation.{AttentionDispatch, RuntimePresence}

  # The bridge's META_KEYS, in its order.
  @meta ~w(space_id message_id task_id task_status reason author author_id
           responsibility_key feature trigger_kind plan_id stage_id project_id)

  # When each try starts, in ms after the first one ended (Claude Code's own
  # times, 0 to 180 s, divided by 10).
  @tries [0, 60, 170, 400, 900, 1_800, 3_600, 7_000, 10_700, 14_400, 18_000]
  @codex_tries [0, 100, 300, 700, 1_500, 3_000]
  @bridge "Something went wrong and I couldn't finish that. Please try again in a few minutes."

  @doc "What burrow-cli posts, as the agent, for a failed Codex turn."
  def bridge, do: @bridge

  def start(agent, runtime_id, route, key) do
    state = %{
      agent: agent,
      runtime_id: runtime_id,
      route: route,
      key: key,
      mode: :auto,
      repeat: {1, 1},
      reply: :post,
      turns: [],
      held: [],
      seen: [],
      done: MapSet.new(),
      answers: [],
      turn: nil,
      tries: [],
      server: nil,
      in_loop?: false
    }

    {:ok, pid} = GenServer.start_link(__MODULE__, state)
    pid
  end

  @doc "`mode:` :auto, :hold (busy in a turn), :silent or :retry; `repeat:` {calls, at once}; `reply:` :post or :react."
  def set(pid, opts), do: GenServer.call(pid, {:set, Map.new(opts)}, 120_000)
  def info(pid), do: GenServer.call(pid, :info, 120_000)

  @doc """
  End the turn: everything held goes out as ONE request with one tag each. The
  engine is in `mode` from then on, :auto or :retry.
  """
  def release(pid, mode \\ :auto), do: GenServer.call(pid, {:release, mode}, 120_000)

  @doc "The agent's own work: a turn with no channel tag of its own."
  def own_work(pid), do: GenServer.call(pid, :own_work, 120_000)

  @impl true
  def init(state) do
    :ok = PlatformWeb.Endpoint.subscribe(AttentionDispatch.topic(state.runtime_id))
    RuntimePresence.track(state.runtime_id)
    :timer.send_interval(10_000, :heartbeat)
    {:ok, %{state | server: self()}}
  end

  @impl true
  def handle_info(:heartbeat, state) do
    RuntimePresence.touch(state.runtime_id)
    {:noreply, state}
  end

  def handle_info(%Phoenix.Socket.Broadcast{event: "attention", payload: payload}, state) do
    # What the runtime socket would have carried.
    payload = payload |> Map.take([:signal, :message]) |> Jason.encode!() |> Jason.decode!()
    state = %{state | seen: state.seen ++ [payload["signal"]]}

    case state.mode do
      :auto -> {:noreply, turn(state, [payload])}
      :hold -> {:noreply, %{state | held: state.held ++ [payload]}}
      :silent -> {:noreply, state}
      :retry when state.turn == nil -> {:noreply, begin_turn(state, [payload])}
      :retry -> {:noreply, %{state | held: state.held ++ [payload]}}
    end
  end

  # A turn of `mode: :retry` is over.
  def handle_info({ref, tries}, %{turn: {ref, payloads}} = state) do
    Process.demonitor(ref, [:flush])
    last = List.last(tries).answer
    if last == :answered, do: Enum.each(payloads, &answer(state, &1))
    if state.route == :codex and failed?(last), do: Enum.each(spaces(payloads), &say(state, &1, @bridge))
    ids = Enum.map(payloads, & &1["signal"]["message_id"])
    state = %{state | turn: nil, tries: state.tries ++ tries, done: MapSet.union(state.done, MapSet.new(ids))}

    case state.held do
      [] -> {:noreply, state}
      held -> {:noreply, begin_turn(%{state | held: []}, held)}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call({:set, opts}, _from, state), do: {:reply, :ok, Map.merge(state, opts)}

  def handle_call(:info, _from, state) do
    {:reply,
     %{
       seen: Enum.map(state.seen, & &1["message_id"]),
       reasons: Map.new(state.seen, &{&1["message_id"], &1["reason"]}),
       held: Enum.map(state.held, & &1["signal"]["message_id"]),
       done: state.done,
       answers: state.answers,
       tries: state.tries,
       idle?: state.turn == nil and state.held == []
     }, state}
  end

  # The turn that runs takes in what arrived meanwhile.
  def handle_call(:join, _from, %{held: []} = state), do: {:reply, {state.turns, []}, state}

  def handle_call(:join, _from, %{turn: {ref, payloads}, held: held} = state) do
    turns = state.turns ++ [text(held)]
    {:reply, {turns, held}, %{state | turns: turns, held: [], turn: {ref, payloads ++ held}}}
  end

  def handle_call({:release, :auto}, _from, state),
    do: {:reply, :ok, turn(%{state | held: [], mode: :auto}, state.held)}

  def handle_call({:release, :retry}, _from, state),
    do: {:reply, :ok, begin_turn(%{state | held: [], mode: :retry}, state.held)}

  def handle_call(:own_work, _from, %{mode: :retry} = state) do
    state = begin_turn(state, [], "Tidy up your notes.")
    {:reply, Enum.flat_map(state.turns, &tag_ids/1), state}
  end

  def handle_call(:own_work, _from, state) do
    state = request(%{state | turns: state.turns ++ ["Tidy up your notes."]})
    {:reply, Enum.flat_map(state.turns, &tag_ids/1), state}
  end

  defp turn(state, payloads) do
    # A real engine takes longer than this to turn a message into a request.
    Process.sleep(100)
    ids = Enum.map(payloads, & &1["signal"]["message_id"])
    state = request(%{state | turns: state.turns ++ [text(payloads)]})
    if List.last(state.answers) == :answered, do: Enum.each(payloads, &answer(state, &1))
    %{state | done: MapSet.union(state.done, MapSet.new(ids))}
  end

  defp text(payloads) do
    header =
      if length(payloads) > 1,
        do: ["#{length(payloads)} messages arrived in this space while your previous turn was running."],
        else: []

    Enum.join(header ++ Enum.map(payloads, &render/1), "\n\n")
  end

  # ── mode: :retry ────────────────────────────────────────────────────────

  defp begin_turn(state, payloads, text \\ nil) do
    state = %{state | turns: state.turns ++ [text || text(payloads)]}
    %{ref: ref} = Task.async(fn -> tries(state, payloads) end)
    %{state | turn: {ref, payloads}}
  end

  defp tries(state, payloads) do
    first = one_try(state)
    over = System.monotonic_time(:millisecond)
    later = if state.route == :codex, do: tl(@codex_tries), else: tl(@tries)
    more_tries(state, payloads, [first], over, later)
  end

  # `tries` newest first. `later`: when the next ones may start. After a tool
  # call, whole or cut, the turn goes on with its result.
  defp more_tries(state, payloads, [%{answer: {_, tool}} = last | _] = tries, _over, _later)
       when tool in [:reply, :other, :tool] do
    if last.answer == {:tool, :reply}, do: Enum.each(payloads, &answer(state, &1))
    Process.sleep(20)
    {turns, joined} = GenServer.call(state.server, :join)
    state = %{state | turns: turns, in_loop?: true}
    Enum.reverse(tries) ++ tries(state, payloads ++ joined)
  end

  defp more_tries(state, payloads, [%{answer: {:cut_off, _}} | _] = tries, over, later) do
    if cuts_in_a_row(tries) < 4 do
      Process.sleep(20)
      # Its own note comes last then, not a tool's result.
      state = %{state | in_loop?: false}
      more_tries(state, payloads, [one_try(state) | tries], over, later)
    else
      Enum.reverse(tries)
    end
  end

  defp more_tries(state, payloads, [last | _] = tries, over, later) do
    if again?(state.route, last, length(tries)) and later != [] do
      # A 400 or 404 is tried again at once.
      unless last.status in [400, 404] and state.route == :claude,
        do: Process.sleep(max(0, over + hd(later) - System.monotonic_time(:millisecond)))

      more_tries(state, payloads, [one_try(state) | tries], over, tl(later))
    else
      Enum.reverse(tries)
    end
  end

  # `tries` holds no tool call but the last one's: see above.
  defp cuts_in_a_row(tries), do: Enum.count(tries, &(&1.answer == {:cut_off, :no_tool}))

  defp again?(_route, %{answer: :answered}, _made), do: false
  defp again?(_route, %{answer: answer}, _made) when answer in [:incomplete, :broken], do: true
  defp again?(_route, %{status: 200}, _made), do: false
  defp again?(_route, %{stop?: true}, _made), do: false
  defp again?(:codex, _last, _made), do: true
  defp again?(:claude, %{status: 400}, made), do: made < 4
  defp again?(:claude, %{status: 404}, made), do: made < 2
  defp again?(:claude, %{status: status}, _made), do: status in [401, 408, 409, 429] or status >= 500

  defp one_try(state) do
    at = System.os_time(:millisecond)
    {response, answer} = exchange(state)

    %{
      at: at,
      ended: System.os_time(:millisecond),
      status: response.status,
      answer: answer,
      stop?: Req.Response.get_header(response, "x-should-retry") == ["false"],
      ids: Enum.flat_map(state.turns, &tag_ids/1)
    }
  end

  defp failed?(answer) when answer in [:answered, :ended], do: false
  defp failed?({200, _}), do: false
  defp failed?({:cut_off, _}), do: false
  defp failed?(_), do: true

  defp spaces(payloads), do: payloads |> Enum.map(& &1["signal"]["space_id"]) |> Enum.uniq()

  defp render(%{"signal" => signal, "message" => message}) do
    attrs =
      for key <- @meta,
          value = if(key in ["author", "author_id"], do: message[key], else: signal[key]),
          is_binary(value) and value != "",
          do: ~s( #{key}="#{escape(value)}")

    ~s(<channel source="burrow"#{attrs}>\n#{message["content"]}\n</channel>)
  end

  defp escape(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("\"", "&quot;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp tag_ids(text),
    do: ~r/<channel [^>]*message_id="([^"]+)"/ |> Regex.scan(text) |> Enum.map(&List.last/1)

  defp request(state) do
    {total, at_once} = state.repeat

    answers =
      1..total
      |> Task.async_stream(fn _ -> post(state) end, max_concurrency: at_once, timeout: 60_000)
      |> Enum.map(fn {:ok, answer} -> answer end)

    %{state | answers: state.answers ++ answers}
  end

  defp post(state), do: state |> exchange() |> elem(1)

  # One request, as the route's real engine makes it: with tools.
  defp exchange(%{route: :claude} = state) do
    messages = for text <- state.turns, do: %{role: "user", content: [%{type: "text", text: text}]}

    messages =
      if state.in_loop? do
        call = %{type: "tool_use", id: "toolu_1", name: "Write", input: %{}}
        result = %{type: "tool_result", tool_use_id: "toolu_1", content: "done"}
        messages ++ [%{role: "assistant", content: [call]}, %{role: "user", content: [result]}]
      else
        messages
      end

    body = %{
      model: "x",
      max_tokens: 1024,
      stream: true,
      messages: messages,
      tools: [%{name: "burrow_reply", input_schema: %{type: "object"}}]
    }

    case send_to("/v1/messages", [{"x-api-key", state.key}], body) do
      :broken -> {%Req.Response{status: 200}, :broken}
      %{status: 200, body: body} = response -> {response, whole(body)}
      %{status: status, body: body} = response -> {response, {status, Jason.decode!(body)["error"]["type"]}}
    end
  end

  defp exchange(%{route: :codex} = state) do
    input =
      for text <- state.turns,
          do: %{type: "message", role: "user", content: [%{type: "input_text", text: text}]}

    # What the real one says of a turn's call.
    headers = [
      {"authorization", "Bearer " <> state.key},
      {"thread-id", "rig"},
      {"x-codex-turn-metadata", Jason.encode!(%{request_kind: "turn"})}
    ]

    tools = [%{type: "function", name: "burrow_reply", parameters: %{type: "object"}}]
    body = %{model: "x", stream: true, input: input, tools: tools}

    case send_to("/openai/v1/responses", headers, body) do
      :broken ->
        {%Req.Response{status: 200}, :broken}

      %{status: 200, body: "event: response.created\n" <> _ = sse} = response ->
        if sse =~ ~s("output":[]) and sse =~ "event: response.completed\n",
          do: {response, {200, "empty turn"}},
          else: {response, {200, "unexpected stream"}}

      # A cut answer that core gave an end (task 01a2ad97-697c).
      %{status: 200, body: "event: response.output_item.added\n" <> _ = sse} = response ->
        {response, if(sse =~ Rig.codex_stopped(), do: :ended, else: {200, "unexpected stream"})}

      %{status: 200, body: "event: response.incomplete\n" <> _} = response ->
        {response, :incomplete}

      %{status: 200} = response ->
        {response, :answered}

      %{status: status, body: body} = response ->
        {response, {status, Jason.decode!(body)["error"]["code"]}}
    end
  end

  # What a whole answer on the Claude route is to the engine. `:ended`: core's own
  # words, which end the turn as any answer does; the model posted nothing.
  defp whole(body) do
    tool? = body =~ ~s("type":"tool_use")

    cond do
      body =~ Rig.stopped() -> :ended
      body =~ ~s("stop_reason":"max_tokens") -> {:cut_off, if(tool?, do: :tool, else: :no_tool)}
      tool? -> {:tool, if(body =~ ~s("name":"burrow_reply"), do: :reply, else: :other)}
      true -> :answered
    end
  end

  # `:broken` when core closed the connection before the answer's end.
  defp send_to(path, headers, body) do
    answer =
      Req.post("http://127.0.0.1:4000/api/agents/llm" <> path,
        headers: [{"content-type", "application/json"} | headers],
        body: Jason.encode!(body),
        decode_body: false,
        retry: false,
        receive_timeout: 60_000
      )

    case answer do
      {:ok, response} -> response
      {:error, _exception} -> :broken
    end
  end

  # The gateway answered, so the agent does what its instructions say.
  defp answer(state, %{"signal" => signal}) do
    case state.reply do
      :post ->
        say(state, signal["space_id"], "On it.")

      :react ->
        me = Chat.get_agent_participant(signal["space_id"], state.agent.id)

        {:ok, _} =
          Chat.add_reaction(%{
            message_id: signal["message_id"],
            participant_id: me.id,
            emoji: "👍"
          })
    end
  end

  defp say(state, space_id, text) do
    me = Chat.get_agent_participant(space_id, state.agent.id)

    {:ok, _} =
      Chat.post_message(%{
        space_id: space_id,
        participant_id: me.id,
        content_type: "text",
        content: text
      })
  end
end

defmodule Rig.Watch do
  @moduledoc "Hears a space's busy broadcasts, each with its time."

  def start(space) do
    {:ok, pid} =
      Agent.start_link(fn -> [] end)

    test = self()

    spawn_link(fn ->
      :ok = Platform.Chat.PubSub.subscribe(space.id)
      send(test, {:listening, self()})
      listen(pid)
    end)

    receive do
      {:listening, _} -> pid
    end
  end

  defp listen(pid) do
    receive do
      {:agent_busy, %{busy: busy}} ->
        event = {System.os_time(:millisecond), if(is_map(busy), do: :busy, else: :clear)}
        Agent.update(pid, &[event | &1])

      _ ->
        :ok
    end

    listen(pid)
  end

  @doc "`{ms, :busy | :clear}`, oldest first."
  def events(pid), do: Agent.get(pid, &Enum.reverse/1)
end

defmodule Rig do
  @moduledoc "People, agents, posts, and what each message got."
  import Ecto.Query

  alias Platform.Agents.NativeAgents
  alias Platform.Chat
  alias Platform.Chat.{AttentionRouter, Message, ReplyFailure}
  alias Platform.Chat.ReplyFailure.Watchdog
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Hosting.GatewayRoute
  alias Platform.Repo

  @token "bgw_stub_" <> String.duplicate("0", 32)

  def say(line \\ ""), do: IO.puts("E2E " <> line)

  def check(what, ok?, seen \\ nil) do
    Process.put(:checks, Process.get(:checks, 0) + 1)
    unless ok?, do: Process.put(:failed, Process.get(:failed, 0) + 1)
    say("  #{if ok?, do: "ok  ", else: "FAIL"} #{what}#{unless ok?, do: "; got " <> inspect(seen, charlists: :as_lists)}")
  end

  def link(overrides \\ %{}) do
    {:ok, {:stored, _}} =
      GatewayRoute.apply_link(
        Map.merge(
          %{agent_credits: true, gateway: %{base_url: Rig.Cloud.base_url(), token: @token}},
          overrides
        )
      )

    :ok
  end

  def person(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Platform.Accounts.User{
      email: "rig-#{System.os_time()}-#{n}@example.com",
      name: name,
      oidc_sub: "rig-#{System.os_time()}-#{n}"
    })
  end

  @doc "A metered agent on `route`, online through its stand-in engine."
  def agent(owner, name, route) do
    model = if route == :claude, do: "stub-claude", else: "stub-gpt"

    # Slugs are unique across the passes' one database; the name is what people read.
    unique = "#{name} #{System.os_time(:millisecond)}#{System.unique_integer([:positive])}"

    {:ok, agent, runtime} =
      NativeAgents.create(owner.id, %{name: unique, usage: :metered, model: model})

    agent = agent |> Platform.Agents.Agent.changeset(%{name: name}) |> Repo.update!()
    {:ok, key, agent} = RelayKey.mint(agent)
    engine = Rig.Engine.start(agent, runtime.runtime_id, route, key)
    %{id: agent.id, name: name, slug: agent.slug, row: agent, route: route, engine: engine}
  end

  def channel(name, people, agents) do
    {:ok, space} =
      Chat.create_space(%{
        name: name,
        slug: "rig-#{System.unique_integer([:positive])}-#{System.os_time()}",
        kind: "channel"
      })

    for person <- people do
      {:ok, _} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: person.id,
          display_name: person.name,
          joined_at: DateTime.utc_now()
        })
    end

    for agent <- agents do
      {:ok, _} = Chat.ensure_space_agent(space.id, agent.id, role: "member")
      {:ok, _} = Chat.add_agent_participant(space.id, agent.row, display_name: agent.name)
    end

    space
  end

  def dm(person, agent, text) do
    {:ok, space, message} = Chat.post_to_agent_dm(person.id, agent.id, text)
    drain()
    {space, message}
  end

  def post(space, author, text) do
    participant =
      Enum.find(Chat.list_participants(space.id), &(&1.participant_id == author.id)) ||
        raise("#{author.name} is not in the space")

    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: text
      })

    drain()
    message
  end

  # The router has decided about everything posted so far.
  def drain, do: :ok = GenServer.call(AttentionRouter, :__drain__, 60_000)

  def wait(what, fun, ms \\ 60_000) do
    cond do
      fun.() ->
        :ok

      ms <= 0 ->
        say("  FAIL timed out waiting for #{what}")
        System.halt(1)

      true ->
        Process.sleep(100)
        wait(what, fun, ms - 100)
    end
  end

  @doc "Wait until the engine has had the answer to its calls for `message`."
  def handled(agent, message) do
    wait("#{agent.name}'s call for #{message.id}", fn ->
      MapSet.member?(Rig.Engine.info(agent.engine).done, message.id)
    end)
  end

  def held(agent, message) do
    wait("#{agent.name} to hold #{message.id}", fn ->
      message.id in Rig.Engine.info(agent.engine).held
    end)
  end

  @doc "Every message in `space`, oldest first."
  def messages(space),
    do: Repo.all(from(m in Message, where: m.space_id == ^space.id, order_by: m.id))

  def lines(space), do: space |> messages() |> Enum.filter(&ReplyFailure.notice?/1)

  @doc "`{message id, text}` of each line, in the order of the messages."
  def told(space),
    do: space |> lines() |> Enum.map(&{&1.metadata["message_id"], &1.content}) |> Enum.sort()

  def show(title, space) do
    names = Map.new(Chat.list_participants(space.id), &{&1.id, &1.display_name})
    say("  #{title}")
    all = messages(space)

    for message <- all, not ReplyFailure.notice?(message), message.content_type == "text" do
      say("    #{message.id}  #{names[message.participant_id]}: #{message.content}")

      for line <- all,
          ReplyFailure.notice?(line),
          line.metadata["message_id"] == message.id do
        say("      line #{line.id} (message_id #{line.metadata["message_id"]})")
        for text <- String.split(line.content, "\n"), do: say("        | #{text}")
      end
    end
  end

  def watched(agents) do
    ids = Enum.map(agents, & &1.id)
    Enum.filter(Watchdog.watches(), &(&1.agent_id in ids))
  end

  # ── The passes ─────────────────────────────────────────────────────────

  # Typed out here, never taken from the code under test.
  def headline(name), do: "#{name} couldn't reply to this message.\n"
  def out_of_credits(name),
    do: headline(name) <> "#{name} can't reply: this install has no agent credits left. Ask an admin."

  @refused {:refuse, 402, "out_of_credits", %{}}

  def pass("1") do
    say("Case 1. Two DMs from one person, back to back, each refused: a line under each,")
    say("        on both routes, for every code.")

    causes = [
      {"out_of_credits", @refused, 402,
       &"#{&1} can't reply: this install has no agent credits left. Ask an admin."},
      {"monthly_cap_reached", {:refuse, 402, "monthly_cap_reached", %{mode: "prepaid"}}, 402,
       &"#{&1} can't reply: this install reached its monthly limit. Ask an admin to raise it."},
      {"price_not_configured", {:refuse, 404, "price_not_configured", %{}}, 404,
       &"#{&1} can't reply: its model isn't available right now."},
      {"gateway_provider_unavailable", {:refuse, 503, "gateway_provider_unavailable", %{}}, 503,
       &"#{&1} can't reply right now: the model service is down."},
      {"agent_paused", :paused, 403,
       &"#{&1} is paused for spending too fast. Ask an admin to resume it."},
      {"agent_usage_off", :suspended, 403,
       fn _ -> "Agent usage is off for this install. Ask an admin." end}
    ]

    for {{cause, how, status, line}, n} <- Enum.with_index(causes, 1) do
      say()
      say("-- #{cause}")
      link()
      person = person("Pat")
      agents = [agent(person, "Ada #{n}", :claude), agent(person, "Cody #{n}", :codex)]

      case how do
        :paused ->
          Rig.Cloud.set(:answer)
          for a <- agents, do: {:ok, _} = Platform.Hosting.AgentGuard.trip(a.row, "spend")

        :suspended ->
          Rig.Cloud.set(:answer)
          link(%{ai_usage_suspended: true})

        mode ->
          Rig.Cloud.set(mode)
      end

      for agent <- agents do
        {space, first} = dm(person, agent, "first question")
        handled(agent, first)
        {_, second} = dm(person, agent, "second question")
        handled(agent, second)
        show("DM with #{agent.name} (#{agent.route})", space)

        expected = headline(agent.name) <> line.(agent.name)
        want = [{first.id, expected}, {second.id, expected}]
        check("exactly one line under each message, with today's words", told(space) == want, told(space))

        answers = Rig.Engine.info(agent.engine).answers

        if agent.route == :codex do
          check("Codex got two HTTP 200 empty turns", answers == [{200, "empty turn"}, {200, "empty turn"}], answers)
        else
          check("Claude got HTTP #{status} twice", match?([{^status, _}, {^status, _}], answers), answers)
        end

        calls = Rig.Cloud.calls(agent.id)
        want = if how in [:paused, :suspended], do: 0, else: 2
        check("gateway calls: #{want}", calls == want, calls)
      end
    end

    link()
  end

  def pass("2") do
    say("Case 2. Two people at once; two messages in one request; the agent's own work.")
    Rig.Cloud.set(@refused)
    {a, b} = {person("Pat"), person("Robin")}
    ada = agent(a, "Ada", :claude)
    cody = agent(a, "Cody", :codex)

    for agent <- [ada, cody] do
      say()
      say("-- both DM #{agent.name} (#{agent.route}) back to back")
      {space_a, first} = dm(a, agent, "a question from Pat")
      {space_b, second} = dm(b, agent, "a question from Robin")
      for message <- [first, second], do: handled(agent, message)
      show("Pat's DM", space_a)
      show("Robin's DM", space_b)
      check("Pat's DM has its line", told(space_a) == [{first.id, out_of_credits(agent.name)}], told(space_a))
      check("Robin's DM has its line", told(space_b) == [{second.id, out_of_credits(agent.name)}], told(space_b))
    end

    say()
    say("-- both mention Cody in a channel while it is held in a turn: ONE request, two tags")
    space = channel("Rig two tags", [a, b], [cody])
    Rig.Engine.set(cody.engine, mode: :hold)
    first = post(space, a, "@#{cody.slug} can you look at this?")
    second = post(space, b, "@#{cody.slug} and at this?")
    for message <- [first, second], do: held(cody, message)
    before = Rig.Cloud.calls(cody.id)
    :ok = Rig.Engine.release(cody.engine)
    show("the channel", space)
    check("one request for both", Rig.Cloud.calls(cody.id) - before == 1, Rig.Cloud.calls(cody.id) - before)
    want = for m <- [first, second], do: {m.id, out_of_credits("Cody")}
    check("one line under Pat's message and one under Robin's", told(space) == want, told(space))

    for agent <- [ada, cody] do
      say()
      say("-- #{agent.name}'s own work is refused while a new DM from Pat waits")
      Rig.Engine.set(agent.engine, mode: :hold)
      {space, message} = dm(a, agent, "one more thing")
      held(agent, message)
      before = length(lines(space))
      in_body = Rig.Engine.own_work(agent.engine)
      check("the refused request did not carry the waiting DM", message.id not in in_body, in_body)
      check("it added no line", length(lines(space)) == before, told(space))
      :ok = Rig.Engine.release(agent.engine)
      show("Pat's DM", space)
      mine = Enum.filter(told(space), &(elem(&1, 0) == message.id))
      check("the DM's own refused request gave it one line", mine == [{message.id, out_of_credits(agent.name)}], mine)
      check("and no other line was added", length(lines(space)) == before + 1, told(space))
    end
  end

  def pass("3") do
    say("Case 3, part 1. 20 messages nobody addressed to the agent: at most one line. A")
    say("        mention inside the same window (300 s) gets its own.")
    {a, b} = {person("Pat"), person("Robin")}

    for {name, route} <- [{"Ada", :claude}, {"Cody", :codex}] do
      {agent, space, opener} = held_channel(a, b, name, route)
      ambient = for n <- 1..10, p <- [a, b], do: post(space, p, "chatter #{n} from #{p.name}")
      for message <- ambient, do: handled(agent, message)
      reasons = Rig.Engine.info(agent.engine).reasons
      check("all 20 reached the agent unaddressed", Enum.all?(ambient, &(reasons[&1.id] == "active_agent")), reasons)
      mention = post(space, b, "@#{agent.slug} are you there?")
      handled(agent, mention)
      show("the channel, #{route}", space)
      ids = Enum.map(told(space), &elem(&1, 0))
      check("the answered opener has none", opener.id not in ids, ids)
      check("the 20 share exactly one line, under the first", Enum.count(ambient, &(&1.id in ids)) == 1 and hd(ambient).id in ids, ids)
      check("the mention has its own line", Enum.count(ids, &(&1 == mention.id)) == 1, ids)
      check("gateway calls: 22", Rig.Cloud.calls(agent.id) == 22, Rig.Cloud.calls(agent.id))
    end
  end

  def pass("3-short-window") do
    window = Platform.Chat.ReplyFailure.dedupe_window_ms()
    say("Case 3, part 2. The limit still expires (window #{window} ms for this pass).")
    {a, b} = {person("Pat"), person("Robin")}

    for {name, route} <- [{"Ada", :claude}, {"Cody", :codex}] do
      {agent, space, _opener} = held_channel(a, b, name, route)
      first = post(space, a, "chatter, first")
      handled(agent, first)
      second = post(space, b, "chatter, inside the window")
      handled(agent, second)
      Process.sleep(window + 500)
      third = post(space, a, "chatter, after the window")
      handled(agent, third)
      show("the channel, #{route}", space)
      ids = Enum.map(told(space), &elem(&1, 0))
      check("lines under the first and the third only", ids == [first.id, third.id], ids)
    end
  end

  def pass("4") do
    say("Case 4. A provider outage, 30 requests per message, five at a time, and a watchdog")
    say("        shortened to #{Watchdog.window_ms()} ms (busy limit #{Watchdog.busy_max_ms()} ms).")
    outage = %{provider: "openai", provider_label: "OpenAI"}
    # The 90 requests must not pause the agent.
    Application.put_env(:platform, Platform.Hosting.AgentGuard, max_requests_per_min: 10_000)
    [a, b, c] = Enum.map(["Pat", "Robin", "Sam"], &person/1)

    for {name, route} <- [{"Ada", :claude}, {"Cody", :codex}] do
      say()
      say("-- #{name} (#{route})")
      Rig.Cloud.set({:refuse, 503, "gateway_provider_unavailable", outage})
      agent = agent(a, name, route)
      Rig.Engine.set(agent.engine, repeat: {30, 5})
      space = channel("Rig outage", [b, c], [agent])
      dm = Task.async(fn -> dm(a, agent, "a question") end)
      mention = post(space, b, "@#{agent.slug} can you help?")
      ambient = post(space, c, "I had that too")
      {dm_space, dm} = Task.await(dm, 60_000)

      # The watchdog works in this pass: nobody calls for this one.
      control = agent(a, name <> " Control", route)
      Rig.Engine.set(control.engine, mode: :silent)
      {control_space, unheard} = dm(a, control, "a question nobody sees")

      for message <- [dm, mention, ambient], do: handled(agent, message)
      wait("the watchdog's verdicts", fn -> watched([agent, control]) == [] end, 120_000)
      Process.sleep(1_000)
      show("Pat's DM", dm_space)
      show("the channel", space)
      show("the control's DM", control_space)
      say("  gateway calls: #{Rig.Cloud.calls(agent.id)}")
      down = headline(name) <> "#{name} can't reply right now: OpenAI's model service is down."
      check("90 requests reached the gateway", Rig.Cloud.calls(agent.id) == 90, Rig.Cloud.calls(agent.id))
      check("one line under the DM", told(dm_space) == [{dm.id, down}], told(dm_space))
      {addressed, rest} = Enum.split_with(told(space), &(elem(&1, 0) == mention.id))
      check("one line under the mention", addressed == [{mention.id, down}], addressed)
      check("at most one line for the message nobody addressed", rest in [[], [{ambient.id, down}]], rest)

      check(
        "control: the watchdog posts its own line where nothing else did",
        match?([{id, _}] when id == unheard.id, told(control_space)) and
          elem(hd(told(control_space)), 1) =~ "Something went wrong before",
        told(control_space)
      )
    end

    notes(a)
  end

  def pass("5") do
    say("Case 5, part 1. Two failing agents address each other, 10 messages each way.")
    Rig.Cloud.set(@refused)
    person = person("Pat")
    ada = agent(person, "Ada", :claude)
    cody = agent(person, "Cody", :codex)
    space = channel("Rig two agents", [person], [ada, cody])

    sent =
      for n <- 1..10, {from, to} <- [{ada, cody}, {cody, ada}] do
        {to, post(space, from, "@#{to.slug} ping #{n}")}
      end

    for {to, message} <- sent, do: handled(to, message)
    {dm_space, dm} = dm(person, cody, "are you there?")
    handled(cody, dm)
    drain()
    Process.sleep(1_000)
    show("the channel", space)
    show("Pat's DM with Cody", dm_space)
    by_agent = Enum.frequencies_by(lines(space), & &1.metadata["agent_id"])
    check("at most one line per agent for the 20 messages", by_agent == %{ada.id => 1, cody.id => 1}, by_agent)

    for agent <- [ada, cody] do
      want = for {to, message} <- sent, to.id == agent.id, do: message.id
      want = if agent == cody, do: want ++ [dm.id], else: want
      seen = Rig.Engine.info(agent.engine).seen
      check("no line woke #{agent.name}: it was handed only the messages sent to it", Enum.sort(seen) == Enum.sort(want), seen)
    end

    check("the person's DM has its own line, inside the window", told(dm_space) == [{dm.id, out_of_credits("Cody")}], told(dm_space))

    for {name, route} <- [{"Bea", :claude}, {"Dex", :codex}], reply <- [:post, :react] do
      say()
      how = if reply == :post, do: "answers a DM", else: "answers a DM with a reaction only"
      say("Case 5, part 2. #{name} (#{route}) #{how}, then its own work is refused.")
      Rig.Cloud.set(:answer)
      agent = agent(person("Pat"), name, route)
      Rig.Engine.set(agent.engine, reply: reply)
      {space, message} = dm(person("Pat"), agent, "thanks")
      handled(agent, message)
      Rig.Cloud.set(@refused)
      in_body = Rig.Engine.own_work(agent.engine)
      show("the DM", space)
      check("the refused request still carried the DM's tag", message.id in in_body, in_body)
      check("the refused request reached the gateway", Rig.Cloud.calls(agent.id) == 2, Rig.Cloud.calls(agent.id))
      check("the answered DM has no line", told(space) == [], told(space))
    end
  end

  # Core's times on the engines' scale of 1 to 10. A key main does not read.
  # `decide_ms`, really 5 s, is only halved: the tries after a 400 come "at once",
  # so what lies between them is the machine's own time, which does not scale. The
  # same goes for `cut_ms`, really 10 s: the next call after a cut answer comes at once.
  @scaled [retry_ms: 6_000, decide_ms: 2_500, quiet_ms: 6_000, cut_ms: 3_000]

  def pass("6") do
    say("Case 6. A failed call is explained once, soon after the engine's last try, and the")
    say("        agent is never called busy after that. Engines retry as the real ones do,")
    say("        on a scale of 1 to 10, and so do core's limits: #{inspect(@scaled)}.")
    say("        Watchdog #{Watchdog.window_ms()} ms, its limit #{Watchdog.busy_max_ms()} ms.")
    Application.put_env(:platform, :reply_failure_engine_retry, @scaled)
    pat = person("Pat")
    down = &"#{&1} can't reply right now: the model service is down."
    wrong = &"Something went wrong before #{&1} could reply."
    refused = {:refuse, 503, "gateway_provider_unavailable", %{}}

    # {what, the stub's mode, how Claude Code takes it, core's words on Claude}
    failures = [
      {"a provider's own 400", {:own_error, 400}, :decide, wrong},
      {"a provider's own 500", {:own_error, 500}, :retry, down},
      {"provider_error at 502", {:provider_error, 502}, :retry, down},
      {"provider_error at 401", {:provider_error, 401}, :once, down},
      {"provider_error at 402", {:provider_error, 402}, :once, down},
      {"provider_error at 429", {:provider_error, 429}, :retry, down},
      {"a refused gateway_provider_unavailable", refused, :once, down}
    ]

    for {failures, n, break, mend} <- [
          {failures, 0, fn -> :ok end, fn -> :ok end},
          {[{"the gateway is down", :answer, :retry, down}], length(failures), &Rig.Cloud.down/0, &Rig.Cloud.up/0}
        ] do
      Rig.Cloud.set(:answer)

      chats =
        for {{_, mode, _, _} = failure, i} <- Enum.with_index(failures, n + 1),
            {name, route} <- [{"Ada #{i}", :claude}, {"Cody #{i}", :codex}] do
          agent = agent(pat, name, route)
          space = opened(pat, agent)
          Rig.Cloud.script(agent.id, [mode])
          %{failure: failure, agent: agent, space: space, watch: Rig.Watch.start(space)}
        end

      break.()
      # All at once: each has an agent and a DM of its own.
      chats = for chat <- chats, do: Map.put(chat, :message, pat |> dm(chat.agent, "a question") |> elem(1))
      Process.sleep(Watchdog.busy_max_ms() + 2 * Watchdog.window_ms() + 3_000)
      mend.()
      Enum.each(chats, &judge/1)
    end
  end

  def pass("7") do
    say("Case 7. Who is told, and who is not. The scale of case 6: #{inspect(@scaled)}.")
    Application.put_env(:platform, :reply_failure_engine_retry, @scaled)
    down = &(headline(&1) <> "#{&1} can't reply right now: the model service is down.")
    [pat, robin] = for name <- ["Pat", "Robin"], do: person(name)

    for {name, route} <- [{"Ada", :claude}, {"Cody", :codex}] do
      say()
      say("-- #{name} (#{route}): a try that succeeds after failures")

      for {what, script} <- [
            {"502, 502, 502, then an answer", List.duplicate({:provider_error, 502}, 3) ++ [:answer]},
            {"400, then an answer", [{:own_error, 400}, :answer]}
          ] do
        agent = agent(pat, name, route)
        space = opened(pat, agent)
        Rig.Cloud.script(agent.id, script)
        {_, message} = dm(pat, agent, "a question")
        handled(agent, message)
        Process.sleep(@scaled[:quiet_ms] + 2_000)
        show("#{what}: Pat's DM", space)
        tries = Rig.Engine.info(agent.engine).tries
        check("the last of #{length(script)} tries was answered", {length(tries), List.last(tries).answer} == {length(script), :answered}, brief(tries))
        check("the engine was never told to stop", not Enum.any?(tries, & &1.stop?), brief(tries))
        check("no line from core, and the agent posted only its answer", {told(space), mine(space, agent, message)} == {[], ["On it."]}, texts(space))
      end

      say()
      say("-- #{name} (#{route}): while Pat's message fails, Robin writes two more")
      agent = agent(pat, name, route)
      space_p = opened(pat, agent)
      space_r = opened(robin, agent)
      Rig.Cloud.script(agent.id, [{:provider_error, 502}])
      {_, first} = dm(pat, agent, "a question from Pat")
      Process.sleep(500)
      {_, second} = dm(robin, agent, "a question from Robin")
      {_, third} = dm(robin, agent, "and another from Robin")
      for message <- [first, second, third], do: handled(agent, message)
      Process.sleep(@scaled[:quiet_ms] + 2_000)
      show("Pat's DM", space_p)
      show("Robin's DM", space_r)
      tries = Rig.Engine.info(agent.engine).tries
      {pats, both} = Enum.split_with(tries, &(second.id not in &1.ids))
      say("  tries for Pat's message: #{length(pats)}; for the queue: #{length(both)}")

      check(
        "the queue went out in one turn, with the tag of Pat's message still in it",
        both != [] and Enum.all?(both, &([first.id, second.id, third.id] -- &1.ids == [])),
        brief(both)
      )

      if route == :claude do
        check("one line under Pat's message, though later requests carried its tag", told(space_p) == [{first.id, down.(name)}], told(space_p))
        check("one line under each of Robin's", told(space_r) == [{second.id, down.(name)}, {third.id, down.(name)}], told(space_r))
        check("the queue got its lines on its first try", length(both) == 1, brief(both))
        check("the agent itself posted nothing", {mine(space_p, agent, first), mine(space_r, agent, second)} == {[], []})
      else
        check("no line from core", {told(space_p), told(space_r)} == {[], []}, {told(space_p), told(space_r)})
        check("one post of the bridge in each DM", {mine(space_p, agent, first), mine(space_r, agent, second)} == {[Rig.Engine.bridge()], [Rig.Engine.bridge()]}, {texts(space_p), texts(space_r)})
      end

      say()
      say("-- #{name} (#{route}): the turn fails, and the queued message is answered")
      agent = agent(pat, name, route)
      space_p = opened(pat, agent)
      space_r = opened(robin, agent)
      {:ok, late} = Agent.start_link(fn -> nil end)
      # Answers as soon as the queued message is in the request.
      Rig.Cloud.script(agent.id, fn ids ->
        if Agent.get(late, & &1) in ids, do: :answer, else: {:provider_error, 502}
      end)

      {_, first} = dm(pat, agent, "a question from Pat")
      {:ok, _, second} = Chat.post_to_agent_dm(robin.id, agent.id, "a question from Robin")
      Agent.update(late, fn _ -> second.id end)
      drain()
      for message <- [first, second], do: handled(agent, message)
      Process.sleep(@scaled[:quiet_ms] + 2_000)
      show("Pat's DM", space_p)
      show("Robin's DM", space_r)
      explained = if route == :claude, do: {[{first.id, down.(name)}], []}, else: {[], [Rig.Engine.bridge()]}
      check("Pat has one explanation", {told(space_p), mine(space_p, agent, first)} == explained, texts(space_p))
      check("Robin has an answer and no line", {told(space_r), mine(space_r, agent, second)} == {[], ["On it."]}, texts(space_r))
    end

    say()
    say("-- Ada (claude): her own work fails while nobody waits")
    agent = agent(pat, "Ada", :claude)
    space = opened(pat, agent)

    for {what, mode, count, header} <- [
          {"the service is out (502)", {:provider_error, 502}, 11, false},
          {"our account with the provider is refused (402)", {:provider_error, 402}, 1, true}
        ] do
      Rig.Cloud.script(agent.id, [mode])
      before = length(Rig.Engine.info(agent.engine).tries)
      in_body = Rig.Engine.own_work(agent.engine)
      wait("her own work", fn -> Rig.Engine.info(agent.engine).idle? end)
      tries = Enum.drop(Rig.Engine.info(agent.engine).tries, before)
      say("  #{what}: #{inspect(brief(tries))}")
      check("the request still carried the answered DM's tag", in_body != [], in_body)
      check("#{count} #{if count == 1, do: "try", else: "tries"}", length(tries) == count, length(tries))
      check(if(header, do: "told to stop: no retry repairs our account", else: "never told to stop"), Enum.map(tries, & &1.stop?) == List.duplicate(header, count), brief(tries))
    end

    Process.sleep(@scaled[:quiet_ms] + 2_000)
    check("no line for it", told(space) == [], told(space))
  end

  # Typed out here, never taken from the code under test.
  def ran_out(name),
    do: "#{name} ran out of room before finishing an answer. Try asking for one part at a time."

  @doc "The words with which core ends a turn, towards the engine only."
  def stopped,
    do:
      "My last answers were each cut off at the output limit, so I stopped here. " <>
        "I will not send the same long call again. " <>
        "Long content goes in several smaller parts, one call each."

  def codex_stopped, do: "My last answer was cut off at the output limit, so I stopped here."
  def codex_went_on, do: "The rest of this answer was cut off at the output limit."

  def pass("10") do
    say("Case 10. Answers that were cut off. Once the engine has given up, everyone the turn")
    say("         was for reads one line. The scale of case 6: #{inspect(@scaled)}.")
    say("         Watchdog #{Watchdog.window_ms()} ms, its limit #{Watchdog.busy_max_ms()} ms.")
    Application.put_env(:platform, :reply_failure_engine_retry, @scaled)
    Rig.Cloud.set(:answer)
    [pat, robin] = for name <- ["Pat", "Robin"], do: person(name)
    thinking = {:cut_off, :thinking}
    slow = @scaled[:cut_ms] + 2_000

    # {what, route, script for the agent, the line, the agent's own posts, requests}
    chats =
      for {{what, route, script, line, posts, count}, i} <-
            Enum.with_index(
              [
                {"four cut thinking answers", :claude, fn _ -> [thinking] end, :ran_out, [], 4},
                {"four cut text answers", :claude, fn _ -> [{:cut_off, :text}] end, :ran_out, [], 4},
                {"three cut and then a good one, which takes long", :claude,
                 fn _ -> [thinking, thinking, thinking, {:after, slow, :answer}] end, nil, ["On it."], 4},
                {"a reply already posted, then four cut answers", :claude, fn _ -> [:reply, thinking] end, nil, ["On it."], 5},
                # Slow enough for the guard to stay out of it.
                # Core ends that one itself (task 01a29e24; case 12): 6 and the ended one.
                {"half a file write, again and again", :claude, fn _ -> [{:after, 1_500, {:cut_off, :write}}] end, :ended, [], 7},
                {"a cut answer, then a refusal by the guard", :claude, fn row -> [{:trip, row, thinking}] end, :paused, [], 2},
                # One, and no second try (task 01a2ad97-697c; case 16).
                {"a cut answer on the Codex route", :codex, fn _ -> [thinking] end, :ended, [], 1}
              ],
              1
            ) do
        agent = agent(pat, "Ada #{i}", route)
        space = opened(pat, agent)
        Rig.Cloud.script(agent.id, script.(agent.row))
        %{what: what, agent: agent, space: space, line: line, posts: posts, count: count, watch: Rig.Watch.start(space)}
      end

    both = agent(pat, "Bea", :claude)
    both_space = channel("Rig one turn", [pat, robin], [both])
    both_watch = Rig.Watch.start(both_space)
    Rig.Cloud.script(both.id, [thinking])
    Rig.Engine.set(both.engine, mode: :hold)

    middle = agent(pat, "Cleo", :claude)
    [space_p, space_r] = for person <- [pat, robin], do: opened(person, middle)
    [watch_p, watch_r] = Enum.map([space_p, space_r], &Rig.Watch.start/1)
    Rig.Cloud.script(middle.id, [{:after, 400, thinking}])

    own = agent(pat, "Dina", :claude)
    own_space = opened(pat, own)
    Rig.Cloud.script(own.id, [thinking])

    # All at once: each has an agent of its own.
    chats = for chat <- chats, do: Map.put(chat, :message, pat |> dm(chat.agent, "a question") |> elem(1))
    in_body = Rig.Engine.own_work(own.engine)

    asked = for person <- [pat, robin], do: post(both_space, person, "@#{both.slug} a question from #{person.name}")
    for message <- asked, do: held(both, message)
    :ok = Rig.Engine.release(both.engine, :retry)

    {_, first} = dm(pat, middle, "a question from Pat")
    Process.sleep(600)
    {_, second} = dm(robin, middle, "a question from Robin")

    Process.sleep(Watchdog.busy_max_ms() + 2 * Watchdog.window_ms() + 3_000)
    Enum.each(chats, &judge_cut/1)

    for %{line: :ended, agent: agent, space: space, message: message} <- chats do
      waited = System.os_time(:millisecond) - ms(message.inserted_at)
      say("  #{agent.name}, #{secs(waited)} after the question:")
      calls = if agent.route == :codex, do: 1, else: 6
      check("#{calls} gateway calls", made(agent, message) == calls, made(agent, message))
      check("past its limit, the watchdog watches nothing here any more and has added nothing", waited > Watchdog.busy_max_ms() + Watchdog.window_ms() and watched([agent]) == [] and length(lines(space)) == 1, {waited, watched([agent]), told(space)})
    end

    say()
    say("-- two people waiting on the same turn: Bea (claude)")
    show("the channel", both_space)
    tries = Rig.Engine.info(both.engine).tries
    say("  requests (ms, status, told to stop): #{inspect(brief(tries))}")
    check("one turn: 4 requests, each with both messages", length(tries) == 4 and Enum.all?(tries, &(Enum.map(asked, fn m -> m.id end) -- &1.ids == [])), brief(tries))
    check("one line under each message", told(both_space) == (for m <- asked, do: {m.id, ran_out("Bea")}), told(both_space))
    for line <- lines(both_space), do: check_after_cut(ms(line.inserted_at), tries)
    quiet_after(both_space, both_watch)

    say()
    say("-- Robin writes while Pat's turn is being cut, and Robin's own turn is cut as well: Cleo (claude)")
    show("Pat's DM", space_p)
    show("Robin's DM", space_r)
    # Without the hello that opened Robin's DM.
    tries = Enum.filter(Rig.Engine.info(middle.engine).tries, &(first.id in &1.ids))
    {pats, robins} = Enum.split_with(tries, &(second.id not in &1.ids))
    say("  requests of Pat's turn: #{inspect(brief(pats))}; of Robin's: #{inspect(brief(robins))}")
    check("Pat's turn: 4 requests; then Robin's: 4 more, with Pat's tag in them too", {length(pats), length(robins)} == {4, 4}, {length(pats), length(robins)})
    check("one line under Pat's message, never a second", told(space_p) == [{first.id, ran_out("Cleo")}], told(space_p))
    check("one line under Robin's", told(space_r) == [{second.id, ran_out("Cleo")}], told(space_r))

    with [pats_line] <- lines(space_p), [robins_line] <- lines(space_r), [begins | _] <- robins do
      check("Pat's came when Robin's turn began", (ms(pats_line.inserted_at) - begins.at) in 0..1_500, ms(pats_line.inserted_at) - begins.at)
      check_after_cut(ms(robins_line.inserted_at), robins)
    end

    quiet_after(space_p, watch_p)
    quiet_after(space_r, watch_r)

    say()
    say("-- the agent's own work is cut four times while nobody waits: Dina (claude)")
    show("Pat's DM", own_space)
    tries = Rig.Engine.info(own.engine).tries
    check("4 requests, which still carried the answered DM's tag", length(tries) == 4 and in_body != [], {length(tries), in_body})
    check("no line", told(own_space) == [], told(own_space))
  end

  def pass("12") do
    say("Case 12, part 1. Turns that core ends itself: after 6 cut-off answers in a row the")
    say("         next request gets core's own answer and no gateway call. The scale of case 6:")
    say("         #{inspect(@scaled)}.")
    say("         Watchdog #{Watchdog.window_ms()} ms, its limit #{Watchdog.busy_max_ms()} ms.")
    Application.put_env(:platform, :reply_failure_engine_retry, @scaled)
    Rig.Cloud.set(:answer)
    [pat, robin] = for name <- ["Pat", "Robin"], do: person(name)
    # Slow enough for the guard's 60 requests a minute to stay out of it.
    cut = {:after, 1_500, {:cut_off, :write}}
    thinking = {:after, 1_000, {:cut_off, :thinking}}
    until_all_is_over = Watchdog.busy_max_ms() + 2 * Watchdog.window_ms() + 3_000

    # {what, route, script, the line, the agent's own posts, requests, gateway calls}
    chats =
      for {{what, route, script, line, posts, count, calls}, i} <-
            Enum.with_index(
              [
                {"cut file writes", :claude, [cut], :ended, [], 7, 6},
                {"cut answers with a whole tool call in each", :claude, [{:after, 1_500, {:cut_off, :whole_call}}], :ended, [], 7, 6},
                {"five cut file writes and then a good answer", :claude, List.duplicate(cut, 5) ++ [:answer], nil, ["On it."], 6, 6},
                # Where this limit meets the silence rule of case 10, from both sides.
                {"three cut thinking answers, then cut file writes", :claude, List.duplicate(thinking, 3) ++ [cut], :ended, [], 7, 6},
                {"five cut file writes, then cut thinking answers", :claude, List.duplicate(cut, 5) ++ [thinking], :ran_out, [], 9, 9},
                {"streams that break in a text", :claude, [:cut], :broke, [], 11, 11},
                {"streams that break in a tool call", :claude, [:cut_in_call], :broke, [], 11, 11},
                {"a cut answer on the Codex route", :codex, [cut], :ended, [], 1, 1}
              ],
              1
            ) do
        agent = agent(pat, "Ada #{i}", route)
        space = opened(pat, agent)
        Rig.Cloud.script(agent.id, script)
        %{what: what, agent: agent, space: space, line: line, posts: posts, count: count, calls: calls, watch: Rig.Watch.start(space)}
      end

    both = agent(pat, "Bea", :claude)
    both_space = channel("Rig one turn", [pat, robin], [both])
    both_watch = Rig.Watch.start(both_space)
    Rig.Cloud.script(both.id, [cut])
    Rig.Engine.set(both.engine, mode: :hold)

    middle = agent(pat, "Cleo", :claude)
    [space_p, space_r] = for person <- [pat, robin], do: opened(person, middle)
    [watch_p, watch_r] = Enum.map([space_p, space_r], &Rig.Watch.start/1)
    Rig.Cloud.script(middle.id, [cut])

    own = agent(pat, "Dina", :claude)
    own_space = opened(pat, own)
    Rig.Cloud.script(own.id, [cut])
    own_before = Rig.Cloud.calls(own.id)

    restarted = agent(pat, "Eve", :claude)
    restarted_space = opened(pat, restarted)
    Rig.Cloud.script(restarted.id, [cut])

    # All at once: each has an agent of its own.
    chats = for chat <- chats, do: Map.put(chat, :message, pat |> dm(chat.agent, "a question") |> elem(1))
    in_body = Rig.Engine.own_work(own.engine)

    asked = for person <- [pat, robin], do: post(both_space, person, "@#{both.slug} a question from #{person.name}")
    for message <- asked, do: held(both, message)
    :ok = Rig.Engine.release(both.engine, :retry)

    {_, first} = dm(pat, middle, "a question from Pat")
    Process.sleep(4_000)
    {_, second} = dm(robin, middle, "a question from Robin")

    Process.sleep(until_all_is_over)
    Enum.each(chats, &judge_cut/1)

    say()
    say("-- two people waiting on the same turn: Bea (claude)")
    show("the channel", both_space)
    tries = Rig.Engine.info(both.engine).tries
    say("  requests (ms, status, told to stop): #{inspect(brief(tries))}")
    check("6 gateway calls, each with both messages", Enum.map(asked, &made(both, &1)) == [6, 6], Enum.map(asked, &made(both, &1)))
    check("one line under each message", told(both_space) == (for m <- asked, do: {m.id, ran_out("Bea")}), told(both_space))
    check_ended(told_at(both_space), tries)
    quiet_after(both_space, both_watch)

    say()
    say("-- Robin writes in the middle of Pat's turn and joins it: Cleo (claude)")
    show("Pat's DM", space_p)
    show("Robin's DM", space_r)
    {pats, joined} = Enum.split_with(Rig.Cloud.log(middle.id), &(second.id not in &1.ids))
    pats = Enum.filter(pats, &(first.id in &1.ids))
    say("  gateway calls before Robin's message was in the turn: #{length(pats)}; with it: #{length(joined)}")
    check("Robin wrote while Pat's turn ran", length(pats) in 1..5, length(pats))
    check("the new message starts the count again: 6 more, and the end", length(joined) == 6 and Enum.all?(joined, &(first.id in &1.ids)), length(joined))
    check("one line under Pat's message", told(space_p) == [{first.id, ran_out("Cleo")}], told(space_p))
    check("one line under Robin's", told(space_r) == [{second.id, ran_out("Cleo")}], told(space_r))
    check_ended(told_at(space_r), Rig.Engine.info(middle.engine).tries)
    quiet_after(space_p, watch_p)
    quiet_after(space_r, watch_r)

    say()
    say("-- the agent's own work while nobody waits: Dina (claude)")
    show("Pat's DM", own_space)
    calls = Rig.Cloud.calls(own.id) - own_before
    tries = Rig.Engine.info(own.engine).tries
    check("6 gateway calls, which still carried the answered DM's tag", calls == 6 and in_body != [], {calls, in_body})
    check("core ended it", tries != [] and List.last(tries).answer == :ended, brief(tries))
    check("no line", told(own_space) == [], told(own_space))

    say()
    say("-- the limit's process is restarted in the middle: Eve (claude)")
    {_, message} = dm(pat, restarted, "a question")
    poll("3 cut answers", fn -> made(restarted, message) >= 3 end)
    # Not there on a commit before this limit.
    if limit = Process.whereis(Platform.Hosting.CutAnswerLimit), do: Process.exit(limit, :kill)
    at_restart = made(restarted, message)

    # Meanwhile, with the first agent: what comes after a turn that was ended.
    %{agent: ada, space: space, message: ended, watch: watch} = hd(chats)
    Rig.Cloud.script(ada.id, [:answer])
    {_, next} = dm(pat, ada, "another question")
    poll("its answer", fn -> mine(space, ada, next) != [] end)
    Process.sleep(1_000)
    answered = {made(ada, next), mine(space, ada, next)}
    Rig.Cloud.script(ada.id, [cut])
    {_, third} = dm(pat, ada, "a third question")

    Process.sleep(until_all_is_over)

    show("Pat's DM", restarted_space)
    more = made(restarted, message) - at_restart
    check("at most 6 more gateway calls after the restart (one may have been running)", at_restart >= 3 and more in 1..7, {at_restart, more})
    check("one line", told(restarted_space) == [{message.id, ran_out("Eve")}], told(restarted_space))

    say()
    say("-- after a turn that was ended: a message that is answered, and one that is cut again: #{ada.name} (claude)")
    show("Pat's DM", space)
    check("the next message: one gateway call, and its own answer", answered == {1, ["On it."]}, answered)
    calls = made(ada, third)
    check("the one after it: 6 gateway calls of its own", calls == 6, calls)
    check("and one line of its own", told(space) == [{ended.id, ran_out(ada.name)}, {third.id, ran_out(ada.name)}], told(space))
    quiet_after(space, watch)
  end

  def pass("12-long") do
    say("Case 12, part 2. Long turns: ended at the 20th cut answer, and never before. The")
    say("         watchdog's limit is #{Watchdog.busy_max_ms()} ms here, so that it stays out of it.")
    Application.put_env(:platform, :reply_failure_engine_retry, @scaled)
    Rig.Cloud.set(:answer)
    pat = person("Pat")
    in_turn = [{:after, 900, {:cut_off, :write}}, {:after, 200, :tool}]
    # 12 cut answers, each after five good calls.
    six = List.duplicate({:after, 100, :tool}, 5) ++ [{:after, 500, {:cut_off, :write}}]

    for {what, name, script, line, posts, count, calls, guard} <- [
          {"a cut file write and a good tool call in turn", "Ada", List.flatten(List.duplicate(in_turn, 50)), :ended, [], 40, 39, []},
          # More than the guard's 60 requests in a minute.
          {"a long job, 60 good tool calls with a cut answer after every fifth", "Bea", List.flatten(List.duplicate(six, 12)) ++ [:answer], nil,
           ["On it."], 73, 73, [max_requests_per_min: 10_000]}
        ] do
      Application.put_env(:platform, Platform.Hosting.AgentGuard, guard)
      agent = agent(pat, name, :claude)
      space = opened(pat, agent)
      Rig.Cloud.script(agent.id, script)
      watch = Rig.Watch.start(space)
      {_, message} = dm(pat, agent, "a long question")
      poll("the end of the turn", fn -> MapSet.member?(Rig.Engine.info(agent.engine).done, message.id) end, 200_000)
      Process.sleep(@scaled[:cut_ms] + 2_000)
      judge_cut(%{what: what, agent: agent, space: space, line: line, posts: posts, count: count, calls: calls, watch: watch, message: message})
    end
  end

  # When the first line of `space` came, in ms.
  defp told_at(space), do: List.first(for line <- lines(space), do: ms(line.inserted_at))

  # As `wait/3`, but a check that fails instead of the end of the run.
  defp poll(what, fun, ms \\ 30_000) do
    cond do
      fun.() -> :ok
      ms <= 0 -> check("#{what} came in time", false)
      true -> Process.sleep(50) && poll(what, fun, ms - 50)
    end
  end

  # Everything cases 10 and 12 ask of one DM.
  defp judge_cut(%{agent: agent, space: space, message: message} = chat) do
    tries = Rig.Engine.info(agent.engine).tries ++ running(agent, message)
    posts = mine(space, agent, message)

    say()
    say("-- #{chat.what}: #{agent.name} (#{agent.route})")
    show("Pat's DM", space)
    for post <- posts, do: say("      #{agent.name} posted: #{post}")
    say("  requests (ms, status, told to stop): #{inspect(brief(tries))}")

    words =
      case chat.line do
        nil -> nil
        ran_out when ran_out in [:ran_out, :ended] -> ran_out(agent.name)
        broke when broke in [:broke, :watchdog] -> headline(agent.name) <> "Something went wrong before #{agent.name} could reply."
        :paused -> headline(agent.name) <> "#{agent.name} is paused for spending too fast. Ask an admin to resume it."
      end

    if words,
      do: check("exactly one line, in these words", told(space) == [{message.id, words}], told(space)),
      else: check("no line from core", told(space) == [], told(space))

    check("the agent posted #{inspect(chat.posts)}", posts == chat.posts, posts)

    if chat.count == :many,
      do: check("it went on past the watchdog's limit", length(tries) > 10, length(tries)),
      else: check("#{chat.count} requests", length(tries) == chat.count, length(tries))

    if chat[:calls], do: check("#{chat.calls} gateway calls", made(agent, message) == chat.calls, made(agent, message))

    told_to_stop = if chat.line == :paused, do: [false, true], else: List.duplicate(false, length(tries))
    check("the engine was told to stop only by a refusal", Enum.map(tries, & &1.stop?) == told_to_stop, brief(tries))
    at = List.first(for line <- lines(space), do: ms(line.inserted_at))

    case chat.line do
      :ran_out ->
        check_after_cut(at, tries)
        events = Rig.Watch.events(chat.watch)
        check("before the line the agent was called busy, so this hears it", at != nil and Enum.any?(events, fn {t, e} -> e == :busy and t < at end), events)

      :watchdog ->
        limit = Watchdog.busy_max_ms()
        waited = at && at - ms(message.inserted_at)
        check("it is the watchdog's, at its limit", waited != nil and waited in (limit - 500)..(limit + 2 * Watchdog.window_ms() + 2_000), waited)

      :ended ->
        check_ended(at, tries)

      :broke ->
        late = at && at - List.last(tries).ended
        quiet = @scaled[:quiet_ms]
        check("it came #{quiet} ms after the last try, not before", late != nil and late in (quiet - 200)..(quiet + 1_500), late)

      _ ->
        :ok
    end

    quiet_after(space, chat.watch)
  end

  # The model calls that reached the gateway for `message`.
  defp made(agent, message), do: Enum.count(Rig.Cloud.log(agent.id), &(message.id in &1.ids))

  # `at`: when the line came: during the request that core ended the turn with. Not
  # by a time from its start: that is the machine's speed, and on the Codex route the
  # gateway's own answer is in it.
  defp check_ended(at, tries) do
    last = List.last(tries)
    check("core answered the last request itself, and that was the end", last != nil and last[:answer] == :ended, last)
    check("the line came with it", at != nil and last != nil and at in last.at..(last.ended + 200), at && last && {at - last.at, last.ended - last.at})
  end

  # `at`: when the line came. It must come `cut_ms` after the last answer.
  defp check_after_cut(at, tries) do
    late = at && tries != [] && at - List.last(tries).ended
    if late, do: say("  the line came #{secs(late)} after the last answer")
    cut_ms = @scaled[:cut_ms]
    check("it came #{cut_ms} ms after the last answer, not before", is_integer(late) and late in (cut_ms - 200)..(cut_ms + 1_500), late)
  end

  # Nobody is called busy once the message is explained or answered.
  defp quiet_after(space, watch) do
    ends = for m <- messages(space), ReplyFailure.notice?(m) or m.author_agent_id != nil, do: {ms(m.inserted_at), ReplyFailure.notice?(m)}
    {last, line?} = Enum.max(ends, fn -> {0, false} end)
    # As in case 6: core's line clears busy itself, a post does with the next check.
    within = if line?, do: 1_000, else: Watchdog.window_ms() + 1_000
    after_it = for t <- busy_after(watch, last, within), do: t - last
    check("never called busy after it", last > 0 and after_it == [], after_it)
    check("a page opened now shows nobody busy", Watchdog.busy_in_space(space.id) == %{}, Watchdog.busy_in_space(space.id))
  end

  @doc """
  When the agent was wrongly called busy after `at`, a line's time. A check of the
  watchdog that was running already may say busy once more while the line is being
  saved; core takes that back at once. So what counts is the last word `within` ms
  after the line: it must be clear, whenever the busy before it was said, and no
  busy may follow.
  """
  def busy_after(watch, at, within \\ 1_000) do
    {soon, rest} = watch |> Rig.Watch.events() |> Enum.split_with(fn {t, _} -> t <= at + within end)
    standing = for {t, :busy} <- Enum.take(soon, -1), do: t
    standing ++ for {t, :busy} <- rest, do: t
  end

  # The requests of a turn that is not over: the engine knows them only then.
  defp running(agent, message) do
    if Rig.Engine.info(agent.engine).idle?,
      do: [],
      else: for(call <- Rig.Cloud.log(agent.id), message.id in call.ids, do: %{at: call.at, status: 200, stop?: false, ids: call.ids})
  end

  # A DM that works: the person was answered in it once. From here on the engine
  # retries as the real one does.
  defp opened(person, agent) do
    {space, hello} = dm(person, agent, "hello")
    handled(agent, hello)
    Rig.Engine.set(agent.engine, mode: :retry)
    space
  end

  @doc "What the agent itself posted in `space` after `message`."
  def mine(space, agent, message),
    do: for(m <- messages(space), m.author_agent_id == agent.id, m.id > message.id, do: m.content)

  def texts(space), do: space |> messages() |> Enum.map(& &1.content)

  def brief(tries), do: Enum.map(tries, &{&1.at - hd(tries).at, &1.status, &1.stop?})

  def ms(at), do: DateTime.to_unix(at, :millisecond)

  def secs(ms), do: "#{Float.round(ms / 1000, 1)} s"

  # Everything case 6 asks of one DM.
  defp judge(%{failure: {what, _mode, kind, words}, agent: agent, space: space, message: message} = chat) do
    refused? = what =~ "refused"
    tries = Rig.Engine.info(agent.engine).tries
    {first, last} = {hd(tries), List.last(tries)}
    lines = lines(space)
    posts = for m <- messages(space), m.author_agent_id == agent.id, m.id > message.id, do: m
    explained = List.first(lines ++ posts)
    at = explained && ms(explained.inserted_at)
    # How long a call takes depends on the machine, so the limits below do too.
    took = last.ended - last.at
    events = Rig.Watch.events(chat.watch)

    say()
    say("-- #{what}: #{agent.name} (#{agent.route})")
    show("Pat's DM", space)
    for m <- posts, do: say("      #{agent.name} posted: #{m.content}")
    say("  tries (ms, status, told to stop): #{inspect(brief(tries))}")
    if at, do: say("  explained #{secs(at - first.at)} after the first try, #{secs(at - last.at)} after the last began")
    say("  the last try took #{secs(took)}, the slowest #{secs(tries |> Enum.map(&(&1.ended - &1.at)) |> Enum.max())}")
    say("  busy broadcasts: #{inspect(for {t, what} <- events, do: {t - first.at, what})}")

    if agent.route == :claude or refused? do
      check("exactly one line of core's, in these words", told(space) == [{message.id, headline(agent.name) <> words.(agent.name)}], told(space))
      check("and nothing from the agent", posts == [], texts(space))
    else
      check("exactly one post, the bridge's", Enum.map(posts, & &1.content) == [Rig.Engine.bridge()], texts(space))
      check("and no line from core", lines == [], told(space))
    end

    # Always sooner than core's fallback (`quiet_ms`), however slow the machine is.
    wait = if kind == :decide and agent.route == :claude, do: @scaled[:decide_ms], else: 0
    soon = wait + min(took + 1_500, @scaled[:quiet_ms] - 1_000)
    check("it came with the last try or right after (#{secs(soon)}), never before it", at != nil and (at - last.at) in 0..soon, at && at - last.at)

    if agent.route == :claude do
      case kind do
        :decide -> check("Claude Code made 4 tries", length(tries) == 4, length(tries))
        :once -> check("Claude Code made 1 try", length(tries) == 1, length(tries))
        # How many fit in depends on the machine. Core sees a try fail at some moment
        # between its start and its end, hence the two outer edges.
        :retry -> check("the last of #{length(tries)} tries is the first that failed #{secs(@scaled[:retry_ms])} or more after the first one did", length(tries) > 1 and Enum.at(tries, -2).at - first.ended < @scaled[:retry_ms] and last.ended - first.at >= @scaled[:retry_ms], brief(tries))
      end

      check(if(kind == :decide, do: "none was told to stop", else: "only the last was told to stop"), Enum.map(tries, & &1.stop?) == List.duplicate(false, length(tries) - 1) ++ [kind != :decide], brief(tries))
      if kind == :retry, do: check("before the line the agent was called busy, so this hears it", Enum.any?(events, fn {t, e} -> e == :busy and at != nil and t < at end), events)
    end

    # Core's line clears busy itself. After the agent's own post, as after any
    # answer, the watchdog's next check does it.
    within = if lines == [], do: Watchdog.window_ms() + 1_000, else: 1_000
    after_it = for t <- busy_after(chat.watch, at || first.at, within), do: t - (at || first.at)
    taken_back = for {t, :busy} <- events, at != nil and t > at, do: t - at
    if after_it == [] and taken_back != [], do: say("  busy was said #{inspect(taken_back, charlists: :as_lists)} ms after the line and taken back at once")
    check("never called busy after it", at != nil and after_it == [], after_it)
    check("a page opened now shows nobody busy", Watchdog.busy_in_space(space.id) == %{}, Watchdog.busy_in_space(space.id))
    stored = inspect(for(m <- messages(space), do: {m.content, m.metadata}), limit: :infinity, printable_limit: :infinity)
    check("the provider's text is nowhere in the chat or its metadata", not String.contains?(stored, Rig.Cloud.marker()))
  end

  # A channel where the agent holds the conversation: it was mentioned and
  # answered, so what people post next reaches it although nobody addressed it.
  # From here on the gateway refuses.
  defp held_channel(a, b, name, route) do
    say()
    say("-- #{name} (#{route})")
    Rig.Cloud.set(:answer)
    agent = agent(a, name, route)
    space = channel("Rig ambient", [a, b], [agent])
    opener = post(space, a, "@#{agent.slug} hello")
    handled(agent, opener)
    Rig.Cloud.set(@refused)
    {agent, space, opener}
  end

  # Not checks: a failure that is not a refusal, with an engine that tries once
  # and core's real limits. Case 6 checks these.
  defp notes(person) do
    passed_through = {:raw, 400, %{type: "error", error: %{type: "invalid_request_error", message: "no"}}}

    for {what, prepare} <- [
          {"the provider's own error is passed through", fn -> Rig.Cloud.set(passed_through) end},
          {"the gateway cannot be reached",
           fn -> link(%{gateway: %{base_url: "http://127.0.0.1:9/api/gateway/v1", token: @token}}) end}
        ],
        {name, route} <- [{"Ada", :claude}, {"Cody", :codex}] do
      link()
      agent = agent(person, name, route)
      prepare.()
      {space, message} = dm(person, agent, "a question")
      handled(agent, message)
      at_once = told(space)
      wait("the watchdog's verdict", fn -> watched([agent]) == [] end, 120_000)
      Process.sleep(1_000)
      later = Enum.map(told(space), &elem(&1, 1))
      say()
      say("note (not a check): #{what}, #{route}: the engine got #{inspect(Rig.Engine.info(agent.engine).answers)};")
      say("     lines at once #{inspect(at_once)}, after the watchdog's limit #{inspect(later)}")
    end

    link()
  end
end

# Rig.Model, the stub's answers to the real engines, and Rig.Real, cases 8, 9, 11 and 13.
Code.require_file("real_engines.exs", __DIR__)

# ── Start ────────────────────────────────────────────────────────────────

config = Application.get_env(:platform, PlatformWeb.Endpoint)

Application.put_env(
  :platform,
  PlatformWeb.Endpoint,
  Keyword.merge(config, server: true, watchers: [], code_reloader: false)
)

{:ok, _} = Application.ensure_all_started(:platform)
:ok = Rig.Cloud.start()

# Linked, as Burrow Cloud's poll would leave it; the poller itself is not started.
Application.put_env(:platform, :burrow_cloud_link, url: "http://127.0.0.1:4999", token: "blt_unused")
:ok = Rig.link()
true = Platform.Hosting.AgentUsage.metered_available?()

Rig.say("")
Rig.say("notice window: #{Platform.Chat.ReplyFailure.dedupe_window_ms()} ms")
case System.fetch_env!("E2E_PASS") do
  pass when pass in ~w(8 9 11 13 14 14-codex 15 15-codex 16) -> Rig.Real.pass(pass)
  pass -> Rig.pass(pass)
end

{checks, failed} = {Process.get(:checks, 0), Process.get(:failed, 0)}
Rig.say("")
Rig.say("Case #{System.fetch_env!("E2E_PASS")} done: #{checks - failed} of #{checks} checks ok")
System.halt(if failed == 0 and checks > 0, do: 0, else: 1)
