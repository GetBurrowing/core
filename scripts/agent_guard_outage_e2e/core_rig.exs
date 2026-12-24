# The core side of scripts/agent-guard-outage-e2e.sh (tasks 01a29bff, 01a29e90, 01a29e21): core's dev
# server, a stub usage gateway on 127.0.0.1, and the cases named in E2E_CASES.
# The agents are real: they run in the agent host's container, which connects
# here. Lines starting `E2E ` are the result; the rest is core's own log. Exits
# non-zero when a check failed.
#
# It uses only functions main also has, so it runs against main as the control.
if Mix.env() != :dev, do: raise("dev only")

defmodule Rig.Cloud do
  @moduledoc """
  Burrow Cloud's usage gateway: notes every model call, and answers what `set/1`
  says: to everybody, or to one agent with `set/2`. A call told to `:hold` waits
  for `release/2`. `down/0` closes the port, so a connection is refused; `black_hole/0`
  leaves it open with a full queue, so a connection is never made, until `reachable/0`.
  """
  @behaviour Plug
  import Plug.Conn

  @port 4999
  @reply ~r/(^|_)burrow_reply$/
  @tag ~r/<channel [^>]*space_id=\\?"([0-9a-f-]{36})/

  def base_url, do: "http://127.0.0.1:#{@port}/api/gateway/v1"

  def start do
    {:ok, _} = Agent.start_link(fn -> %{mode: :answer, modes: %{}, held: [], calls: [], log: [], rests: [], server: nil, hole: []} end, name: __MODULE__)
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

  def black_hole do
    down()
    {:ok, listen} = :gen_tcp.listen(@port, ip: {127, 0, 0, 1}, backlog: 0, reuseaddr: true)
    # Nobody accepts, so these fill the queue. The kernel drops what comes next.
    filling = for _ <- 1..3, {:ok, socket} <- [:gen_tcp.connect({127, 0, 0, 1}, @port, [], 500)], do: socket
    {:error, :timeout} = :gen_tcp.connect({127, 0, 0, 1}, @port, [], 2_000)
    Agent.update(__MODULE__, &%{&1 | hole: [listen | filling]})
  end

  def reachable do
    for socket <- Agent.get(__MODULE__, & &1.hole), do: :gen_tcp.close(socket)
    Agent.update(__MODULE__, &%{&1 | hole: []})
    up()
  end

  @doc """
  `{status, code}`, `:answer`, or one of the ways not to answer, or not at once:

    * `:hang`: take the request and send nothing. With E2E_ANSWER_START_S the
      gateway gives up itself after that many seconds, with a 502, and says so in
      its model list, as the real one does;
    * `:comments`: a comment every 10 s, for ever;
    * `:accepted`: "the call was accepted", and nothing more;
    * `{:late, seconds}`: comments, "accepted", and the answer after that long;
    * `{:pause, seconds}`: the answer begins at once, and goes on after that long;
    * `{:pinged_pause, seconds}`: the same, with a keep-alive event every 10 s.
  """
  def set(mode), do: Agent.update(__MODULE__, &%{&1 | mode: mode})

  @doc "As `set/1` or `:hold`, for one agent only; the others get what `set/1` said."
  def set(mode, agent_id),
    do: Agent.update(__MODULE__, &put_in(&1.modes[agent_id], mode))

  @doc "How many calls are held open now."
  def held, do: Agent.get(__MODULE__, &length(&1.held))

  @doc """
  Answer that many held calls, the oldest first, all at the same moment. `sizes`
  has one number for each: what the call costs, in millicredits.
  """
  def release(sizes) do
    count = length(sizes)

    pids =
      Agent.get_and_update(__MODULE__, fn state ->
        {go, stay} = state.held |> Enum.reverse() |> Enum.split(count)
        {go, %{state | held: Enum.reverse(stay)}}
      end)

    ^count = length(pids)
    for {pid, size} <- Enum.zip(pids, sizes), do: send(pid, {:release, size})
    :ok
  end

  @doc """
  Each model call of `agent_id`, oldest first: `%{at, path, stream?, tools?, ids}`,
  `ids` being the chat messages its body carries.
  """
  def log(agent_id), do: for({^agent_id, call} <- Agent.get(__MODULE__, &Enum.reverse(&1.log)), do: call)

  @doc "When the rest of each paused answer went out, in ms, and whether core was still there."
  def rests(agent_id), do: for({^agent_id, at, there?} <- Agent.get(__MODULE__, &Enum.reverse(&1.rests)), do: {at, there?})

  @doc "When each model call of `agent_id` arrived, in ms, oldest first."
  def calls(agent_id) do
    for {^agent_id, at} <- Agent.get(__MODULE__, &Enum.reverse(&1.calls)), do: at
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{method: "GET", path_info: path} = conn, _opts) do
    case List.last(path) do
      "models" -> json(conn, 200, %{default_model: "claude-sonnet-5-5", models: models()})
      "balance" -> json(conn, 200, %{used_pct: 0, monthly_limit_millicredits: 50_000})
      "usage" -> json(conn, 200, %{by_agent: []})
      _ -> json(conn, 404, %{})
    end
  end

  # Meeting transcription goes to the same host, and names no agent.
  def call(%{path_info: path} = conn, opts) do
    if List.last(path) == "transcriptions",
      do: json(conn, 200, %{text: "hello"}),
      else: model_call(conn, opts)
  end

  defp model_call(conn, _opts) do
    {:ok, body, conn} = read_body(conn, length: 40_000_000)
    [agent_id] = get_req_header(conn, "x-burrow-agent-ref")
    path = List.last(conn.path_info)
    call = {agent_id, System.os_time(:millisecond)}
    asked = Jason.decode!(body)

    entry = %{
      at: elem(call, 1),
      path: path,
      stream?: asked["stream"] == true,
      tools?: match?([_ | _], asked["tools"]),
      ids: ~r/ message_id=\\?"([0-9a-f-]{36})/ |> Regex.scan(body, capture: :all_but_first) |> List.flatten() |> Enum.uniq()
    }

    # Not inside the function: that runs in the Agent.
    pid = self()

    mode =
      Agent.get_and_update(__MODULE__, fn state ->
        take(%{state | log: [{agent_id, entry} | state.log]}, call, pid)
      end)

    case mode do
      {way, seconds} when way in [:late, :pause, :pinged_pause] ->
        Process.put(:way, {way, seconds * 1000})
        answer(conn, path, asked, {10, 2})

      {status, code} -> json(conn, status, %{error: %{code: code, message: "stub"}})
      :hang -> hang(conn)
      :comments -> conn |> open() |> comments(:infinity)
      :accepted -> conn |> open() |> accepted() |> comments(:infinity, nil)
      :hold -> answer(conn, path, asked, released())
      :answer -> answer(conn, path, asked, {10, 2})
    end
  end

  defp hang(conn) do
    case answer_start_ms() do
      nil ->
        Process.sleep(:infinity)

      ms ->
        Process.sleep(ms)
        json(conn, 502, %{error: %{code: "provider_error", message: "stub"}})
    end
  end

  defp answer_start_ms do
    case System.get_env("E2E_ANSWER_START_S", "") do
      "" -> nil
      seconds -> String.to_integer(seconds) * 1000
    end
  end

  defp open(conn), do: conn |> put_resp_content_type("text/event-stream", nil) |> send_chunked(200)

  defp accepted(conn) do
    {:ok, conn} = chunk(conn, IO.iodata_to_binary(events([{"response.created", %{response: %{id: "resp_accepted"}}}])))
    conn
  end

  # For `ms`, or until core hangs up.
  defp comments(conn, ms, comment \\ ": still here\n\n")
  defp comments(conn, ms, _comment) when is_integer(ms) and ms <= 0, do: conn
  defp comments(_conn, :infinity, nil), do: Process.sleep(:infinity)

  defp comments(conn, ms, comment) do
    case chunk(conn, comment) do
      {:ok, conn} ->
        step = min(ms, 10_000)
        Process.sleep(step)
        comments(conn, if(ms == :infinity, do: ms, else: ms - step), comment)

      {:error, _} ->
        conn
    end
  end

  defp take(state, {agent_id, _at} = call, pid) do
    mode = Map.get(state.modes, agent_id, state.mode)
    held = if mode == :hold, do: [pid | state.held], else: state.held
    {mode, %{state | calls: [call | state.calls], held: held}}
  end

  # At the stub's prices 1000 tokens, in or out, cost a millicredit.
  defp released do
    receive do
      {:release, size} -> {(size - 1) * 1000, 1000}
    end
  end

  # The model answers the newest channel message with one `burrow_reply`, then
  # ends the turn.
  defp answer(conn, "responses", body, {input, output}) do
    tools =
      Enum.flat_map(body["tools"] || [], fn
        %{"type" => "namespace"} = t -> Enum.map(t["tools"], &Map.put(&1, "ns", t["name"]))
        t -> [t]
      end)

    reply = Enum.find(tools, &(&1["name"] == "burrow_reply"))

    {after_message, _} =
      (body["input"] || [])
      |> List.wrap()
      |> Enum.reverse()
      |> Enum.split_while(&(not is_map(&1) or &1["role"] != "user"))

    answered? = Enum.any?(after_message, &(&1["type"] == "function_call_output"))
    n = System.unique_integer([:positive])

    call =
      with false <- answered? or is_nil(reply), space when is_binary(space) <- space(body["input"]) do
        item = %{
          type: "function_call",
          id: "fc_#{n}",
          call_id: "call_#{n}",
          name: "burrow_reply",
          status: "completed",
          arguments: Jason.encode!(%{space_id: space, content: "On it."})
        }

        item = if reply["ns"], do: Map.put(item, :namespace, reply["ns"]), else: item
        [{"response.output_item.done", %{output_index: 0, item: item}}]
      else
        _ -> []
      end

    usage = %{input_tokens: input, output_tokens: output, total_tokens: input + output}

    sse(
      conn,
      [{"response.created", %{response: %{id: "resp_#{n}"}}}] ++
        call ++ [{"response.completed", %{response: %{id: "resp_#{n}", usage: usage}}}]
    )
  end

  defp answer(conn, "messages", body, usage) do
    {since, before} =
      (body["messages"] || [])
      |> Enum.reverse()
      |> Enum.split_while(&(&1["role"] != "user" or is_nil(space(&1))))

    used =
      for %{"content" => [_ | _] = blocks} <- since,
          %{"type" => "tool_use", "name" => name} <- blocks,
          do: name

    tools = body["tools"] || []
    tool = Enum.find(tools, &(&1["name"] =~ @reply))
    searched? = "ToolSearch" in used

    block =
      cond do
        before == [] or Enum.any?(used, &(&1 =~ @reply)) ->
          %{type: "text", text: "Done."}

        tool != nil and (searched? or tool["defer_loading"] != true) ->
          use_tool(tool["name"], %{space_id: space(hd(before)), content: "On it."})

        not searched? and Enum.any?(tools, &(&1["name"] == "ToolSearch")) ->
          named = Regex.run(~r/mcp__[A-Za-z0-9_-]+__burrow_reply/, Jason.encode!(body))
          query = if named, do: "select:" <> hd(named), else: "burrow_reply"
          use_tool("ToolSearch", %{query: query, max_results: 5})

        true ->
          %{type: "text", text: "Done."}
      end

    if body["stream"], do: sse(conn, message(block, usage)), else: json(conn, 200, whole(block, usage))
  end

  defp answer(conn, _count_tokens, _body, _usage), do: json(conn, 200, %{input_tokens: 10})

  defp space(term) do
    case Regex.scan(@tag, Jason.encode!(term)) do
      [] -> nil
      found -> found |> List.last() |> List.last()
    end
  end

  defp use_tool(name, input),
    do: %{type: "tool_use", id: "toolu_#{System.unique_integer([:positive])}", name: name, input: input}

  defp stop(%{type: "tool_use"}), do: "tool_use"
  defp stop(_), do: "end_turn"

  defp whole(block, {input, output}) do
    %{
      id: "msg_#{System.unique_integer([:positive])}",
      type: "message",
      role: "assistant",
      model: "claude-sonnet-5-5",
      content: [block],
      stop_reason: stop(block),
      stop_sequence: nil,
      usage: %{input_tokens: input, output_tokens: output}
    }
  end

  defp message(block, {_input, output} = usage) do
    {empty, delta} =
      if block.type == "tool_use",
        do:
          {%{block | input: %{}},
           %{type: "input_json_delta", partial_json: Jason.encode!(block.input)}},
        else: {%{block | text: ""}, %{type: "text_delta", text: block.text}}

    start = %{whole(block, usage) | content: [], stop_reason: nil}

    [
      {"message_start", %{message: start}},
      {"content_block_start", %{index: 0, content_block: empty}},
      {"content_block_delta", %{index: 0, delta: delta}},
      {"content_block_stop", %{index: 0}},
      {"message_delta",
       %{delta: %{stop_reason: stop(block), stop_sequence: nil}, usage: %{output_tokens: output}}},
      {"message_stop", %{}}
    ]
  end

  defp sse(conn, events) do
    case Process.delete(:way) do
      nil ->
        conn |> put_resp_content_type("text/event-stream", nil) |> send_resp(200, events(events))

      {:late, ms} ->
        conn = conn |> open() |> comments(20)
        # Only OpenAI's wire has this one.
        conn = if match?([{"response.created", _} | _], events), do: accepted(conn), else: conn
        conn |> comments(ms - 20) |> chunk(IO.iodata_to_binary(events(events)))
        conn

      # "Accepted" alone is no beginning, so the OpenAI answer gets a real first event.
      {way, ms} ->
        {first, rest} = Enum.split(events, 1)
        begun = if match?([{"response.created", _}], first), do: first ++ [thinking()], else: first
        conn = open(conn)
        {:ok, conn} = chunk(conn, IO.iodata_to_binary(events(begun)))
        if way == :pinged_pause, do: comments(conn, ms, keep_alive(events)), else: Process.sleep(ms)
        # Core that hung up would show with the second one at the latest.
        first = chunk(conn, IO.iodata_to_binary(events(Enum.drop(rest, -1))))
        Process.sleep(200)
        last = chunk(conn, IO.iodata_to_binary(events(Enum.take(rest, -1))))
        there? = match?({{:ok, _}, {:ok, _}}, {first, last})
        [agent_id] = get_req_header(conn, "x-burrow-agent-ref")
        Agent.update(__MODULE__, &%{&1 | rests: [{agent_id, System.os_time(:millisecond), there?} | &1.rests]})
        conn
    end
  end

  # As each provider sends them.
  defp keep_alive([{"response.created", _} | _]), do: IO.iodata_to_binary(events([{"keepalive", %{}}]))
  defp keep_alive(_events), do: IO.iodata_to_binary(events([{"ping", %{}}]))

  defp thinking,
    do: {"response.output_item.added", %{output_index: 0, item: %{type: "reasoning", id: "rs_stub", summary: []}}}

  defp events(events) do
    Enum.map(events, fn {type, data} ->
      "event: #{type}\ndata: #{Jason.encode!(Map.put(data, :type, type))}\n\n"
    end)
  end

  defp json(conn, status, body),
    do: conn |> put_resp_content_type("application/json") |> send_resp(status, Jason.encode!(body))

  # Made-up prices, so low that no case comes near the guard's spend limit.
  defp models do
    for {provider, label, wire, model} <- [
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
        is_default: provider == "anthropic",
        price_per_million_micros: %{input_token: "1000000", output_token: "1000000"}
      }
      |> Map.merge(if ms = answer_start_ms(), do: %{answer_start_ms: ms}, else: %{})
    end
  end
end

defmodule Rig.Relay do
  @moduledoc """
  What reached core's relay, seen from outside it through Phoenix's telemetry:
  one row per finished request, with status 500 for one that raised. It also keeps each agent's newest relay key, in
  memory only, so that a plain client can call as a running agent.
  """

  def start do
    {:ok, _} = Agent.start_link(fn -> %{rows: [], keys: %{}} end, name: __MODULE__)

    :telemetry.attach_many(
      "rig-relay",
      [[:phoenix, :router_dispatch, :stop], [:phoenix, :router_dispatch, :exception]],
      &__MODULE__.handle/4,
      nil
    )
  end

  def handle([_, _, how], %{duration: duration}, %{conn: conn}, _config) do
    with "/api/agents/llm/" <> _ <- conn.request_path,
         key = key_of(conn),
         {:ok, agent} <- conn.private[:agent_llm_relay_agent] || Platform.Hosting.AgentUsage.RelayKey.verify(key) do
      now = System.os_time(:millisecond)

      row = %{
        agent: agent.id,
        at: now - System.convert_time_unit(duration, :native, :millisecond),
        over: now,
        path: List.last(conn.path_info),
        status: if(how == :stop, do: conn.status, else: 500),
        broken?: how != :stop,
        carried: conn.private[:agent_llm_relay_carried] || [],
        should_retry: List.first(Plug.Conn.get_resp_header(conn, "x-should-retry"))
      }

      Agent.update(__MODULE__, fn state ->
        %{state | rows: [row | state.rows], keys: Map.put(state.keys, agent.id, key)}
      end)
    end
  end

  defp key_of(conn) do
    case {Plug.Conn.get_req_header(conn, "authorization"), Plug.Conn.get_req_header(conn, "x-api-key")} do
      {["Bearer " <> key], _} -> key
      {_, [key]} -> key
      _ -> nil
    end
  end

  def key(agent_id), do: Agent.get(__MODULE__, & &1.keys[agent_id])

  @doc "The agent's requests, oldest first, without Claude Code's token counting."
  def rows(agent_id) do
    for row <- Agent.get(__MODULE__, &Enum.reverse(&1.rows)),
        row.agent == agent_id and row.path != "count_tokens",
        do: row
  end
end

defmodule Rig.Watch do
  @moduledoc "Hears a space's busy broadcasts, each with its time."

  def start(space_id) do
    {:ok, events} = Agent.start_link(fn -> [] end)
    parent = self()

    spawn_link(fn ->
      :ok = Platform.Chat.PubSub.subscribe(space_id)
      send(parent, {:listening, self()})
      listen(events)
    end)

    receive do: ({:listening, _} -> events)
  end

  defp listen(events) do
    receive do
      {:agent_busy, %{busy: busy}} ->
        event = {System.os_time(:millisecond), is_map(busy)}
        Agent.update(events, &[event | &1])

      _ ->
        :ok
    end

    listen(events)
  end

  @doc """
  When "is busy" was said, or still stood, later than a second after `at`: a check
  that ran while the line was being saved may still say it.
  """
  def busy_after(events, at) do
    {soon, later} = events |> Agent.get(&Enum.reverse/1) |> Enum.split_with(fn {t, _} -> t <= at + 1_000 end)
    for {t, true} <- Enum.take(soon, -1) ++ later, do: t - at
  end
end

defmodule Rig.Log do
  @moduledoc """
  Core's own log as a `:logger` handler sees it: the lines about a full pool, and
  every crash report.
  """

  def start do
    :ets.new(__MODULE__, [:named_table, :public, :ordered_set])
    :ok = :logger.add_handler(:rig_log, __MODULE__, %{level: :warning})
  end

  def log(%{msg: msg, meta: meta}, _config) do
    text =
      case msg do
        {:string, text} -> IO.chardata_to_string(text)
        {:report, report} -> inspect(report, limit: 20)
        {format, args} -> format |> :io_lib.format(args) |> IO.chardata_to_string()
      end

    kind =
      cond do
        text =~ "pool full" -> :pool_full
        meta[:crash_reason] -> :crash
        true -> nil
      end

    if kind, do: :ets.insert(__MODULE__, {{div(meta.time, 1000), make_ref()}, kind, text})
  end

  @doc "`{at_ms, text}` of each line of `kind` since then, oldest first."
  def lines(kind, since),
    do: for({{at, _}, ^kind, text} <- :ets.tab2list(__MODULE__), at >= since, do: {at, text})
end

defmodule Rig do
  @moduledoc "People, agents, messages, and what each space shows."
  import Ecto.Query

  alias Platform.{AgentHost, Chat, Repo, Tenancy}
  alias Platform.Agents.{Agent, NativeAgents}
  alias Platform.Chat.{AttentionRouter, Message, ReplyFailure}
  alias Platform.Hosting.{AgentGuard, GatewayRoute}
  alias Platform.Hosting.AgentUsage.RelayKey

  # Typed out: what people read. The first is burrow-cli's, posted as the agent.
  @bridge "Something went wrong and I couldn't finish that. Please try again in a few minutes."

  def bridge, do: @bridge

  def service_down(name),
    do:
      "#{name} couldn't reply to this message.\n" <>
        "#{name} can't reply right now: the model service is down."

  def paused_line(name),
    do:
      "#{name} couldn't reply to this message.\n" <>
        "#{name} is paused for spending too fast. Ask an admin to resume it."

  # ── Output ──────────────────────────────────────────────────────────────

  def say(line \\ ""), do: IO.puts("E2E " <> line)

  def check(what, ok?, seen \\ nil) do
    Process.put(:checks, Process.get(:checks, 0) + 1)
    unless ok?, do: Process.put(:failed, Process.get(:failed, 0) + 1)
    say("  #{if ok?, do: "ok  ", else: "FAIL"} #{what}#{unless ok?, do: "; got " <> inspect(seen)}")
    ok?
  end

  def time(what, ms), do: say("  time #{what}: #{secs(ms)} [load #{load()}]")
  def secs(ms), do: "#{Float.round(ms / 1000, 1)} s"

  def load do
    load =
      case File.read("/proc/loadavg") do
        {:ok, text} -> text |> String.split() |> Enum.take(3) |> Enum.join(" ")
        _ -> "?"
      end

    "#{load}, cpu avg60 #{pressure()}"
  end

  defp pressure do
    with {:ok, text} <- File.read("/proc/pressure/cpu"),
         [_, avg60] <- Regex.run(~r/^some .*avg60=([\d.]+)/m, text),
         do: avg60,
         else: (_ -> "?")
  end

  def now, do: System.os_time(:millisecond)

  def wait(seconds, fun) do
    deadline = now() + seconds * 1000
    poll(deadline, fun)
  end

  defp poll(deadline, fun) do
    cond do
      value = fun.() ->
        value

      now() > deadline ->
        nil

      true ->
        Process.sleep(100)
        poll(deadline, fun)
    end
  end

  # ── People and agents ───────────────────────────────────────────────────

  def link do
    {:ok, {:stored, _}} =
      GatewayRoute.apply_link(%{
        agent_credits: true,
        gateway: %{base_url: Rig.Cloud.base_url(), token: "bgw_stub_" <> String.duplicate("0", 32)}
      })

    :ok
  end

  def person(name, role \\ "member") do
    n = "#{System.os_time()}-#{System.unique_integer([:positive])}"

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "rig-#{n}@example.com",
        name: name,
        oidc_sub: "rig-#{n}"
      })

    %Tenancy.OrgMembership{}
    |> Tenancy.OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Tenancy.get_root_org().id,
      role: role
    })
    |> Repo.insert!()

    user
  end

  @doc "A credits agent on Codex or Claude Code. Not started."
  def agent(owner, name, engine) do
    model = if engine == :codex, do: "stub-gpt", else: "claude-sonnet-5-5"
    {:ok, agent, _} = NativeAgents.create(owner.id, %{name: name, usage: :metered, model: model})
    %{id: agent.id, name: agent.name, engine: engine, row: agent}
  end

  @doc "Start `agent` on the agent host, and see it answer a message."
  def start!(agent, owner) do
    :ok = AgentHost.start_agent(agent.row)
    began = now()

    unless wait(180, fn -> match?(%{state: "running"}, status(agent)) end),
      do: raise("#{agent.name} did not start: #{inspect(status(agent))}")

    # A message that arrives while the engine is still launching is lost.
    ready? =
      Enum.any?(1..6, fn _ ->
        {space, _} = dm(owner, agent, "Are you there?")
        wait(30, fn -> Enum.any?(shown(space), &(&1.from == :agent)) end)
      end)

    unless ready?, do: raise("#{agent.name} runs but does not answer")

    # Its turn goes on after the answer. The case must not break into that.
    wait(60, fn -> now() - List.last(Rig.Cloud.calls(agent.id)) > 5_000 end)
    say("  #{agent.name} (#{agent.engine}) runs and answered, #{secs(now() - began)} after its start")
    agent
  end

  def stop(agent), do: AgentHost.stop_agent(agent.row)

  defp status(agent) do
    case AgentHost.status(agent.id) do
      nil -> nil
      status -> %{status | state: to_string(status.state)}
    end
  end

  def mint(agent) do
    {:ok, key, _} = RelayKey.mint(agent.row)
    key
  end

  # ── Messages ────────────────────────────────────────────────────────────

  def dm(person, agent, text) do
    {:ok, space, message} = Chat.post_to_agent_dm(person.id, agent.id, text)
    :ok = GenServer.call(AttentionRouter, :__drain__, 60_000)
    {space, message}
  end

  @doc "All a space shows that its people did not write, oldest first."
  def shown(space) do
    people =
      for p <- Chat.list_participants(space.id), p.participant_type == "user", do: p.id

    for m <- Repo.all(from(m in Message, where: m.space_id == ^space.id, order_by: m.id)),
        m.participant_id not in people do
      %{
        at: DateTime.to_unix(m.inserted_at, :millisecond),
        from: if(ReplyFailure.notice?(m), do: :core, else: :agent),
        of: m.metadata["message_id"],
        text: m.content
      }
    end
  end

  def print(space, since) do
    for m <- shown(space),
        do: say("      +#{secs(m.at - since)} #{m.from}: #{inspect(m.text)}")
  end

  # ── The agent's row, and calling as an agent ────────────────────────────

  @doc "What the guard's pause wrote in the agent's row; empty when it isn't paused."
  def usage(agent),
    do: Repo.get!(Agent, agent.id).metadata["usage"] |> Map.take(["paused_at", "paused_reason"])

  def paused?(agent), do: usage(agent) != %{}

  @doc "When the agent's wait ends, by the guard's own clock, or nil. Never set on main."
  def waiting?(agent) do
    case :ets.lookup(AgentGuard, {:wait, agent.id}) do
      [{_, until, _}] -> until > System.monotonic_time(:millisecond)
      _ -> false
    end
  end

  def guard(opts), do: Application.put_env(:platform, AgentGuard, opts)
  def guard_defaults, do: Application.delete_env(:platform, AgentGuard)

  @doc "The guard's count of `agent`'s failed calls. It deletes a 5-minute step that is over."
  def failed_calls(agent),
    do: AgentGuard |> :ets.match({{:failed, agent.id, :_}, :"$1"}) |> List.flatten() |> Enum.sum()

  @doc "One request of a plain HTTP client, with no message of anybody's in it."
  def client(agent, key, timeout \\ 60_000) do
    {path, headers, body} =
      if agent.engine == :codex,
        do:
          {"/openai/v1/responses", [{"authorization", "Bearer " <> key}],
           %{model: "x", stream: true, input: [%{type: "message", role: "user", content: "work"}]}},
        else:
          {"/v1/messages", [{"x-api-key", key}],
           %{model: "x", max_tokens: 64, stream: true, messages: [%{role: "user", content: "work"}]}}

    Req.post!("http://127.0.0.1:4000/api/agents/llm" <> path,
      headers: [{"content-type", "application/json"} | headers],
      body: Jason.encode!(body),
      decode_body: false,
      retry: false,
      # A pool of the client's own: it is not what is to run out of connections.
      finch: [size: 100],
      receive_timeout: timeout
    )
  end

  @doc "`count` calls of `agent` held open at the gateway, as tasks."
  def hold(agent, count) do
    key = mint(agent)
    Rig.Cloud.set(:hold, agent.id)
    for _ <- 1..count, do: Task.async(fn -> client(agent, key, 900_000).status end)
  end

  @doc "A meeting's audio through core's transcription relay."
  def transcribe do
    token = "rig-transcriber"
    System.put_env("MEETING_AGENT_TOKEN", token)

    Req.post!("http://127.0.0.1:4000/api/meetings/stt/v1/audio/transcriptions",
      headers: [{"authorization", "Bearer " <> token}, {"content-type", "multipart/form-data; boundary=rig"}],
      body: "--rig\r\ncontent-disposition: form-data; name=\"model\"\r\n\r\nstub\r\n--rig--\r\n",
      retry: false
    )
  end

  @doc "True once fewer than `spent` ms of the clock's `step` have gone by."
  def early_in?(step, spent), do: rem(now(), step) < spent
end

defmodule Cases do
  @moduledoc "The cases of scripts/agent-guard-outage-e2e.sh. See its header."
  import Rig

  alias Platform.Hosting.AgentGuard
  alias Platform.Repo

  def run("1", ctx) do
    say("Case 1. An outage at the default limits: three people, one Codex agent.")
    people = for name <- ["Alice", "Bob", "Carol"], do: person(name)

    rounds =
      for {what, down, up} <- [
            {"refused connections", &Rig.Cloud.down/0, &Rig.Cloud.up/0},
            {"HTTP 500", fn -> Rig.Cloud.set({500, "internal"}) end, fn -> Rig.Cloud.set(:answer) end}
          ] do
        agent = agent(ctx.admin, "Ada #{length(Process.get(:rounds, [])) + 1}", :codex)
        Process.put(:rounds, [agent | Process.get(:rounds, [])])
        say(" The gateway answers with #{what}.")
        start!(agent, ctx.admin)
        # The guard counts by the clock's minute: the whole burst goes into one.
        wait(70, fn -> early_in?(60_000, 3_000) end)
        down.()
        since = now()
        spaces = for p <- people, do: p |> dm(agent, "Question from #{p.name}") |> elem(0)
        wait(240, fn -> Enum.all?(spaces, &(shown(&1) != [])) end)
        Process.sleep(5_000)

        rows = for r <- Rig.Relay.rows(agent.id), r.at >= since, do: r
        in_minute = Enum.count(rows, &(div(&1.at, 60_000) == div(since, 60_000)))
        {first, last} = rows |> Enum.map(& &1.at) |> Enum.min_max()
        time("#{length(rows)} tries from first to last, #{in_minute} in one minute", last - first)
        for space <- spaces, do: print(space, since)

        check("more than 60 tries fell into one minute", in_minute > 60, in_minute)
        check("the agent isn't paused", not paused?(agent), usage(agent))

        for {space, p} <- Enum.zip(spaces, people) do
          texts = for m <- shown(space), do: {m.from, m.text}
          check("#{p.name} has one line, the bridge's", texts == [{:agent, bridge()}], texts)
        end

        up.()
        again = now()

        for {p, space} <- Enum.zip(people, spaces) do
          {^space, _} = p |> dm(agent, "And now, says #{p.name}") |> same_space(space)
        end

        answered = fn space ->
          Enum.any?(shown(space), &(&1.at >= again and &1.from == :agent and &1.text == "On it."))
        end

        wait(90, fn -> Enum.all?(spaces, answered) end)

        for {space, p} <- Enum.zip(spaces, people),
            do: check("#{p.name} writes again and is answered", answered.(space), texts(space))

        {agent, spaces, since}
      end

    say(" Three more minutes, for late second lines.")
    Process.sleep(180_000)

    for {agent, spaces, since} <- rounds do
      for {space, p} <- Enum.zip(spaces, people) do
        texts = texts(space)

        ok? =
          texts == [bridge(), "On it."] and
            not Enum.any?(texts, &(&1 =~ ~r/paused|spending too fast/))

        check("#{agent.name}, #{p.name}: one line, one answer, nothing about a pause", ok?, texts)
        unless ok?, do: print(space, since)
      end

      check("#{agent.name} still isn't paused", not paused?(agent), usage(agent))
      stop(agent)
    end
  end

  def run("2", ctx) do
    say("Case 2. The limit for failed calls, scaled down to 40 calls and a 30 s wait.")
    [alice, bob, carol, dave] = for n <- ["Alice", "Bob", "Carol", "Dave"], do: person(n)
    agent = ctx.admin |> agent("Bea", :codex) |> start!(ctx.admin)
    guard(max_failed: 40, failed_wait_s: 30)
    # Not at the edge of the guard's 5-minute step.
    wait(120, fn -> early_in?(300_000, 200_000) end)
    Rig.Cloud.set({500, "internal"})
    since = now()
    {space_a, a} = dm(alice, agent, "Question from Alice")
    {space_b, b} = dm(bob, agent, "Question from Bob")

    waiting? = wait(90, fn -> waiting?(agent) end) == true
    began = now()
    check("two failing turns reach the limit", waiting?, usage(agent))
    time("the first message to the start of the wait", began - since)

    {space_c, c} = dm(carol, agent, "Question from Carol")
    {space_d, d} = dm(dave, agent, "Question from Dave")
    all = [{space_a, a, "Alice"}, {space_b, b, "Bob"}, {space_c, c, "Carol"}, {space_d, d, "Dave"}]
    wait(25, fn -> Enum.all?(all, fn {space, _, _} -> shown(space) != [] end) end)
    Process.sleep(3_000)
    calls = Enum.count(Rig.Cloud.calls(agent.id), &(&1 >= since))
    Rig.Cloud.set(:answer)
    for {space, _, _} <- all, do: print(space, since)

    # One call of the other turn can be on its way when the limit is reached.
    check("the gateway got 40 calls, and none after the limit", calls in 40..41, calls)
    lines = for {space, _, name} <- all, do: {name, for(m <- shown(space), do: {m.from, m.text})}

    for {name, line} <- lines,
        do: check("#{name} has one line, core's", line == [{:core, service_down(agent.name)}], line)

    for {_, message, name} <- [{space_c, c, "Carol"}, {space_d, d, "Dave"}] do
      statuses = for r <- Rig.Relay.rows(agent.id), message.id in r.carried, r.at < began + 28_000, do: r.status
      check("#{name}'s message, sent during the wait, made one request", statuses == [200], statuses)
    end

    check("the agent isn't paused", not paused?(agent), usage(agent))

    wait(60, fn -> not waiting?(agent) end)
    time("the wait", now() - began)
    again = now()
    for {p, {space, _, _}} <- Enum.zip([alice, bob, carol, dave], all), do: p |> dm(agent, "And now?") |> same_space(space)

    answered = fn space ->
      Enum.any?(shown(space), &(&1.at >= again and &1.from == :agent and &1.text == "On it."))
    end

    wait(60, fn -> Enum.all?(all, fn {space, _, _} -> answered.(space) end) end)
    Process.sleep(20_000)

    for {space, _, name} <- all do
      texts = texts(space)

      check(
        "#{name} writes again and is answered; nobody resumed anything",
        texts == [service_down(agent.name), "On it."],
        texts
      )
    end

    guard_defaults()
    stop(agent)
  end

  def run("3", ctx) do
    say("Case 3. The default limit, on both routes: 1000 failed calls, then 180 s.")
    agents = for {n, e} <- [{"Cleo", :claude}, {"Cody", :codex}], do: agent(ctx.admin, n, e)
    # All of it in one 5-minute step of the guard.
    wait(320, fn -> early_in?(300_000, 30_000) end)
    Rig.Cloud.set({500, "internal"})

    agents
    |> Enum.map(fn agent -> Task.async(fn -> limit_and_wait(agent, mint(agent)) end) end)
    |> Task.await_many(600_000)
    |> Enum.zip(agents)
    |> Enum.each(fn {seen, agent} ->
      say(" #{agent.name} (#{agent.engine})")
      time("1000 failed calls", seen.loop_ms)
      check("the gateway got 1000 calls", seen.calls == 1000, seen.calls)
      check("calls went on during the wait and none reached it", seen.refused > 100 and seen.during == 0, seen)
      time("the wait, while calls kept coming", seen.wait_ms || 0)
      check("the next call went through after 180 s", (seen.wait_ms || 0) in 178_000..184_000, seen.wait_ms)
      check("the agent was never paused", not paused?(agent), usage(agent))
    end)

    Rig.Cloud.set(:answer)
  end

  def run("4", ctx) do
    say("Case 4. The default limit for successful calls, on both routes.")
    member = person("Mia")

    for {name, engine} <- [{"Dora", :codex}, {"Dina", :claude}] do
      agent = ctx.admin |> agent(name, engine) |> start!(ctx.admin)
      say(" #{name} (#{engine})")
      key = Rig.Relay.key(agent.id)
      wait(70, fn -> early_in?(60_000, 1_000) end)
      since = now()
      # One after the other, as a loop would.
      for _ <- 1..61, do: client(agent, key)
      time("61 calls", now() - since)
      calls = Enum.count(Rig.Cloud.calls(agent.id), &(&1 >= since))
      check("60 reached the gateway, the 61st didn't", calls == 60, calls)
      check("the agent is paused for \"requests\"", usage(agent)["paused_reason"] == "requests", usage(agent))

      asked = now()
      {space, message} = dm(member, agent, "Hello?")
      wait(60, fn -> shown(space) != [] end)
      Process.sleep(60_000)
      print(space, asked)
      check("a person reads the paused line once, also a minute later", texts(space) == [paused_line(name)], texts(space))
      tries = Enum.count(Rig.Relay.rows(agent.id), &(&1.at >= asked and &1.status in [200, 403]))
      say("  the engine made #{tries} request(s) for #{String.slice(message.id, 0, 8)}")
      check("it is still paused", paused?(agent), usage(agent))
      check("a member can't resume it", AgentGuard.resume(member, agent.row) == {:error, :forbidden})
      {:ok, _} = AgentGuard.resume(ctx.admin, Repo.get!(Platform.Agents.Agent, agent.id))
      again = now()
      dm(member, agent, "And now?")
      answered = fn -> Enum.any?(shown(space), &(&1.at >= again and &1.text == "On it.")) end
      wait(90, answered)
      check("after an admin's Resume it answers", answered.(), texts(space))
      stop(agent)
    end
  end

  def run("5", ctx) do
    say("Case 5. Real Claude Code against a waiting agent (40 failed calls, a 60 s wait).")
    agent = ctx.admin |> agent("Eve", :claude) |> start!(ctx.admin)
    alice = person("Alice")
    guard(max_failed: 40, failed_wait_s: 60)
    wait(120, fn -> early_in?(300_000, 200_000) end)
    Rig.Cloud.set({500, "internal"})
    key = Rig.Relay.key(agent.id)
    for _ <- 1..40, do: client(agent, key)
    began = now()
    check("40 failed calls make the agent wait", waiting?(agent))
    calls = length(Rig.Cloud.calls(agent.id))

    {space, message} = dm(alice, agent, "Question from Alice")
    wait(30, fn -> shown(space) != [] end)
    # Claude Code's own retries of a 503 would come within seconds.
    Process.sleep(max(50_000 - (now() - began), 0))
    print(space, began)
    rows = for r <- Rig.Relay.rows(agent.id), message.id in r.carried, do: {r.status, r.should_retry}
    check("Claude Code made one request, told not to retry", rows == [{503, "false"}], rows)
    check("Alice has one line, core's", texts(space) == [service_down(agent.name)], texts(space))
    check("no call reached the gateway", length(Rig.Cloud.calls(agent.id)) == calls)

    Rig.Cloud.set(:answer)
    wait(60, fn -> not waiting?(agent) end)
    dm(alice, agent, "And now?")
    wait(90, fn -> length(texts(space)) > 1 end)
    Process.sleep(10_000)
    check("after the wait it answers, with nobody resuming it", texts(space) == [service_down(agent.name), "On it."], texts(space))
    check("the agent was never paused", not paused?(agent), usage(agent))
    guard_defaults()
    stop(agent)
  end

  @eight ~w(Alice Bob Carol Dave Erin Frank Grace Heidi)

  def run("6", ctx) do
    say("Case 6. All 50 connections to the gateway are busy; eight people write to one Codex agent.")
    people = for name <- @eight, do: person(name)
    agent = ctx.admin |> agent("Hal", :codex) |> start!(ctx.admin)
    holders = for {n, e} <- [{"Ivy", :claude}, {"Jon", :codex}], do: agent(ctx.admin, n, e)
    calls = Enum.flat_map(holders, &hold(&1, 25))
    wait(30, fn -> Rig.Cloud.held() == 50 end)
    check("exactly 50 calls are held at the gateway", Rig.Cloud.held() == 50, Rig.Cloud.held())

    since = now()
    spaces = for p <- people, do: p |> dm(agent, "Question from #{p.name}") |> elem(0)
    time("eight people wrote", now() - since)

    transcribed = transcribe()
    check("transcription is answered meanwhile", {transcribed.status, transcribed.body} == {200, %{"text" => "hello"}}, transcribed.status)
    balance = Platform.Hosting.AgentUsage.balance()
    check("so is the balance", match?({:ok, %{"used_pct" => 0}}, balance), balance)

    wait(330, fn -> Enum.all?(spaces, &(shown(&1) != [])) end)
    Process.sleep(5_000)
    tries = for r <- Rig.Relay.rows(agent.id), r.at >= since, do: r
    {first, last} = tries |> Enum.map(& &1.at) |> Enum.min_max(fn -> {since, since} end)
    say("  #{length(tries)} tries at core's relay, #{failed_calls(agent)} failed calls in the guard's current 5-minute step")
    time("the first try to the last", last - first)

    for {space, p} <- Enum.zip(spaces, people) do
      for m <- shown(space), do: say("      #{p.name} +#{secs(m.at - since)} #{m.from}: #{inspect(m.text)}")
    end

    check("more than 60 tries", length(tries) > 60, length(tries))
    check("each was answered 502", Enum.all?(tries, &(&1.status == 502)), Enum.frequencies_by(tries, & &1.status))
    reached = Enum.count(Rig.Cloud.calls(agent.id), &(&1 >= since))
    check("none of them reached the gateway", reached == 0, reached)
    check("the 50 are still held", Rig.Cloud.held() == 50, Rig.Cloud.held())
    check("the agent isn't paused", not paused?(agent), usage(agent))

    for {space, p} <- Enum.zip(spaces, people) do
      lines = for m <- shown(space), do: {m.from, m.text}
      check("#{p.name} has one line, the bridge's", lines == [{:agent, bridge()}], lines)
    end

    # By the clock's minutes, as core counts them: two lines may be seconds apart.
    minutes = :pool_full |> Rig.Log.lines(since) |> Enum.frequencies_by(fn {at, _} -> div(at, 60_000) end)
    say("  \"pool full\" in core's log: #{Enum.sum(Map.values(minutes))} line(s) in #{map_size(minutes)} minute(s)")
    check("the full pool is logged, at most once a minute", minutes != %{} and Enum.all?(minutes, fn {_, n} -> n == 1 end), minutes)

    # One connection is enough.
    Rig.Cloud.release([1])
    [{first_space, alice} | others] = Enum.zip(spaces, people)
    again = now()
    alice |> dm(agent, "And now, says Alice") |> same_space(first_space)
    answered = fn {space, _} -> Enum.any?(shown(space), &(&1.at >= again and &1.from == :agent and &1.text == "On it.")) end
    wait(90, fn -> answered.({first_space, alice}) end)
    check("with one connection free Alice writes again and is answered", answered.({first_space, alice}), texts(first_space))
    check("the other 49 are still held", Rig.Cloud.held() == 49, Rig.Cloud.held())

    Rig.Cloud.release(List.duplicate(1, 49))
    statuses = Task.await_many(calls, 60_000)
    check("the 50 held calls were answered", statuses == List.duplicate(200, 50), Enum.frequencies(statuses))
    for {space, p} <- others, do: p |> dm(agent, "And now, says #{p.name}") |> same_space(space)
    wait(120, fn -> Enum.all?(others, answered) end)

    say(" Three more minutes, for late second lines.")
    Process.sleep(180_000)

    for {space, p} <- Enum.zip(spaces, people) do
      texts = texts(space)
      ok? = texts == [bridge(), "On it."]
      check("#{p.name}: one line, one answer, nothing about a pause", ok?, texts)
      unless ok?, do: print(space, since)
    end

    for a <- [agent | holders], do: check("#{a.name} was never paused, and nobody resumed anything", not paused?(a), usage(a))
    crashes = Rig.Log.lines(:crash, since)
    check("no crash report in core's log", crashes == [], {length(crashes), crashes |> List.first() |> inspect() |> String.slice(0, 300)})
    stop(agent)
  end

  def run("7", ctx) do
    say("Case 7. 50 charged calls of one agent end at the same moment, on both routes.")

    for {name, engine} <- [{"Kit", :claude}, {"Lou", :codex}] do
      agent = agent(ctx.admin, name, engine)
      say(" #{name} (#{engine})")
      guard(max_requests_per_min: 1000)

      for round <- 1..4 do
        {sum, statuses} = charge_together(agent)
        check("round #{round}: 50 answers", statuses == List.duplicate(200, 50), Enum.frequencies(statuses))
        spend = AgentGuard.window_spend(agent.id)
        check("round #{round}: the guard has all of #{sum} millicredits", spend == sum, spend)
        AgentGuard.clear(agent.id)
      end

      check("the agent isn't paused", not paused?(agent), usage(agent))
      guard(max_requests_per_min: 1000, max_millicredits: Enum.sum(sizes()) - 1)
      charge_together(agent)
      check("with the limit just below the sum it is paused for \"spend\"", usage(agent)["paused_reason"] == "spend", usage(agent))
      Rig.Cloud.set(:answer, agent.id)
      calls = length(Rig.Cloud.calls(agent.id))
      client(agent, mint(agent))
      check("its next call does not reach the gateway", length(Rig.Cloud.calls(agent.id)) == calls)
      guard_defaults()
    end
  end

  # ── A call that gets no answer (task 01a29e21), at core's real limits ───

  # From the first message to the last line, and what the watchdog allows an agent.
  @line_within_ms 330_000
  @watchdog_ms 31 * 60_000

  def run("silent", ctx) do
    say("Case silent. The gateway takes every request and never answers. Real Codex.")
    unanswered(ctx, "Fay", :codex, fn -> Rig.Cloud.set(:hang) end)
  end

  def run("silent-claude", ctx) do
    say("Case silent-claude. The same with real Claude Code.")
    unanswered(ctx, "Finn", :claude, fn -> Rig.Cloud.set(:hang) end)
  end

  def run("silent-kept-alive", ctx) do
    say("Case silent-kept-alive. Something keeps coming, but never an answer. Real Codex.")
    say(" Comments for ever.")
    unanswered(ctx, "Flo", :codex, fn -> Rig.Cloud.set(:comments) end)
    say(" \"The call was accepted\", and then nothing.")
    unanswered(ctx, "Fred", :codex, fn -> Rig.Cloud.set(:accepted) end)
  end

  def run("unreachable", ctx) do
    say("Case unreachable. No connection to the gateway is ever made, and none is refused.")
    unanswered(ctx, "Gus", :codex, &Rig.Cloud.black_hole/0, &Rig.Cloud.reachable/0)
  end

  def run("slow", ctx) do
    say("Case slow. Answers that are late, or pause, and arrive. Both engines at once.")
    pat = person("Pat")
    agents = for {n, e} <- [{"Sam", :codex}, {"Sue", :claude}], do: ctx.admin |> agent(n, e) |> start!(ctx.admin)

    for {what, way} <- [
          {"The first event comes after 230 s, comments before it.", {:late, 230}},
          {"The answer begins at once, then pauses for 280 s.", {:pause, 280}}
        ] do
      say(" #{what}")
      since = now()

      chats =
        for agent <- agents do
          {_, seconds} = way
          Rig.Cloud.set(way, agent.id)
          {space, message} = dm(pat, agent, "Take your time")
          arrived? = fn -> Enum.any?(asked(agent, since), &(message.id in &1.ids and &1.tools?)) end
          check("#{agent.name}'s call reached the gateway", wait(30, arrived?) == true)
          # What follows in the same turn is quick again.
          Rig.Cloud.set(:answer, agent.id)
          %{agent: agent, space: space, message: message, since: since, seconds: seconds}
        end

      wait(620, fn -> Enum.all?(chats, &(posted(&1) != [])) end)
      say(" Two more minutes, for a late line.")
      Process.sleep(120_000)

      for chat <- chats do
        say("  #{chat.agent.name} (#{chat.agent.engine}), #{chat.seconds} s")
        timeline(chat.agent, since, [{chat.space, chat.message, "Pat"}])
        texts = for m <- posted(chat), do: {m.from, m.text}
        check("one answer and nothing else", texts == [{:agent, "On it."}], texts)
        # The slow call, and no other until its answer was there.
        tries = for c <- asked(chat.agent, since), chat.message.id in c.ids, c.tools?, c.at < since + chat.seconds * 1000, do: c

        check(
          "from one request, and not before the gateway sent it",
          match?([_], tries) and hd(posted(chat)).at >= hd(tries).at + chat.seconds * 1000,
          length(tries)
        )

        check("the agent doesn't wait and isn't paused", not waiting?(chat.agent) and not paused?(chat.agent), usage(chat.agent))
      end
    end

    Enum.each(agents, &stop/1)
  end

  def run("long-pause", ctx) do
    say("Measurement. An answer that begins and then pauses for longer than the engines wait. Both at once.")
    pat = person("Pat")
    agents = for {n, e} <- [{"Pia", :codex}, {"Pip", :claude}], do: ctx.admin |> agent(n, e) |> start!(ctx.admin)

    for {what, {_, seconds} = way} <- [{"Nothing comes for 400 s.", {:pause, 400}}, {"A keep-alive event comes every 10 s, for 400 s.", {:pinged_pause, 400}}] do
      say(" #{what}")
      since = now()

      chats =
        for agent <- agents do
          Rig.Cloud.set(way, agent.id)
          {space, message} = dm(pat, agent, "Take your time")
          wait(30, fn -> Enum.any?(asked(agent, since), &(message.id in &1.ids and &1.tools?)) end)
          Rig.Cloud.set(:answer, agent.id)
          %{agent: agent, space: space, message: message}
        end

      rest = fn agent -> for {at, there?} <- Rig.Cloud.rests(agent.id), at >= since, do: {at, there?} end
      wait(seconds + 60, fn -> Enum.all?(agents, &(rest.(&1) != [])) end)
      Process.sleep(20_000)

      for chat <- chats do
        say("  #{chat.agent.name} (#{chat.agent.engine})")
        timeline(chat.agent, since, [{chat.space, chat.message, "Pat"}])
        [first | later] = for c <- asked(chat.agent, since), chat.message.id in c.ids, c.tools?, do: c

        case Enum.filter(later, &(&1.at < first.at + seconds * 1000)) do
          [] ->
            say("  it waited for the rest")

          [next | _] ->
            time("until it gave the call up and sent another", next.at - first.at)
            say("  that one was #{if next.stream?, do: "streamed", else: "NOT streamed"} and carried #{if next.ids == first.ids, do: "the same messages", else: "other messages"}")
        end

        for {at, there?} <- rest.(chat.agent),
            do: say("  the gateway sent the rest of the first answer after #{secs(at - first.at)}; core #{if there?, do: "read it to its end", else: "hung up then"}")

        check("Pat has one answer", for(m <- posted(chat), do: m.text) == ["On it."], texts(chat.space))
      end
    end

    Enum.each(agents, &stop/1)
  end

  def run("one-hangs", ctx) do
    say("Case one-hangs. One call hangs while the agent answers somebody else. Real Codex.")
    [alice, bob] = for n <- ["Alice", "Bob"], do: person(n)
    agent = ctx.admin |> agent("Hope", :codex) |> start!(ctx.admin)
    Rig.Cloud.set(:hang)
    since = now()
    {space_a, a} = dm(alice, agent, "Question from Alice")
    check("Alice's call hangs", wait(30, fn -> Enum.any?(asked(agent, since), &(a.id in &1.ids)) end) == true)
    Rig.Cloud.set(:answer)

    # Until well after core has given Alice's call up.
    {space_b, bobs, waited?} =
      Enum.reduce(1..9, {nil, [], false}, fn n, {_, messages, waited?} ->
        {space, message} = dm(bob, agent, "Question #{n} from Bob")
        wait(40, fn -> waiting?(agent) end)
        {space, messages ++ [message], waited? or waiting?(agent)}
      end)

    names = [{space_a, a, "Alice"}] ++ for m <- bobs, do: {space_b, m, "Bob"}
    timeline(agent, since, names)
    check("the agent never waited", not waited?)
    bob_reads = for m <- shown(space_b), do: {m.from, m.text}
    check("Bob reads only answers, one to each", bob_reads == List.duplicate({:agent, "On it."}, 9), bob_reads)
    alice_reads = for m <- shown(space_a), do: {m.from, m.text}

    check(
      "Alice has an answer, or exactly one line",
      alice_reads in [[{:agent, "On it."}], [{:core, service_down(agent.name)}]],
      alice_reads
    )

    check("the agent isn't paused", not paused?(agent), usage(agent))
    stop(agent)
  end

  # Three people write at once, and the first again 10 s later, while the gateway is
  # as `break` made it.
  defp unanswered(ctx, name, engine, break, mend \\ fn -> Rig.Cloud.set(:answer) end) do
    people = for n <- ["Alice", "Bob", "Carol"], do: person(n)
    agent = ctx.admin |> agent(name, engine) |> start!(ctx.admin)
    break.()
    since = now()
    [{space_a, _, _} | _] = asked = for p <- people, do: p |> dm(agent, "Question from #{p.name}") |> Tuple.insert_at(2, p.name)
    watches = Map.new(asked, fn {space, _, _} -> {space.id, Rig.Watch.start(space.id)} end)
    Process.sleep(10_000)
    # In the same space as the first: the bridge hands it on when that turn ends.
    {^space_a, again} = people |> hd() |> dm(agent, "Another question from Alice, 10 s later") |> same_space(space_a)
    asked = asked ++ [{space_a, again, "Alice, 10 s later"}]

    all_told? = fn -> Enum.all?(asked, fn {space, message, _} -> told(space, message) != [] end) end

    to_the_cap? = System.get_env("E2E_TO_THE_CAP") == "1"
    until = since + if(to_the_cap?, do: @watchdog_ms, else: @line_within_ms + 60_000)

    for minute <- 1..32, not all_told?.(), now() < until do
      wait(min(60, div(until - now(), 1000) + 1), all_told?)
      if rem(minute, 5) == 0, do: say("  #{secs(now() - since)} [load #{load()}]")
    end

    over = now()
    left = if to_the_cap?, do: max(until - over, 120_000), else: 120_000
    say("  #{if all_told?.(), do: "everybody has a line", else: "NOT everybody has a line"} after #{secs(over - since)}; watching #{div(left, 1000)} s more")
    Process.sleep(left)

    timeline(agent, since, asked)
    lines = for {space, message, who} <- asked, do: {who, message, told(space, message), watches[space.id]}

    for {who, _message, lines, _watch} <- lines do
      texts = for m <- lines, do: {m.from, m.text}
      check("#{who}: one line, core's", texts == [{:core, service_down(agent.name)}], texts)
    end

    ats = for {_, _, lines, _} <- lines, do: for(m <- lines, do: m.at - since) |> List.first()
    check("the last within 330 s of the first message", Enum.all?(ats, &(&1 != nil and &1 <= @line_within_ms)), ats)
    if Enum.all?(ats), do: time("the first line", Enum.min(ats))
    if Enum.all?(ats), do: time("the last line", Enum.max(ats))

    beside = for {space, _} <- asked |> Enum.map(&{elem(&1, 0), 0}) |> Enum.uniq(), m <- shown(space), m.from == :agent, do: m.text
    check("nothing from the agent or its bridge beside them", beside == [], beside)

    busy = for {who, _, [line | _], watch} <- Enum.drop(lines, 1), t <- Rig.Watch.busy_after(watch, line.at), do: {who, t}
    check("nobody is told that it is busy after their last line", busy == [], busy)
    check("the agent isn't paused", not paused?(agent), usage(agent))

    mend.()
    wait(200, fn -> not waiting?(agent) end)
    people |> hd() |> dm(agent, "And now?")
    answered? = fn -> Enum.any?(shown(space_a), &(&1.at > over and &1.from == :agent and &1.text == "On it.")) end
    wait(120, answered?)
    check("after the wait, with the gateway well again, the next message is answered", answered?.(), texts(space_a))
    check("and nobody resumed anything", not paused?(agent), usage(agent))
    stop(agent)
  end

  # The lines under one message.
  defp told(space, message), do: for(m <- shown(space), m.of == message.id, do: m)

  defp asked(agent, since), do: for(c <- Rig.Cloud.log(agent.id), c.at >= since, c.path != "count_tokens", do: c)

  # What a chat shows since the message.
  defp posted(%{space: space, message: message}) do
    sent = DateTime.to_unix(message.inserted_at, :millisecond)
    for m <- shown(space), m.at >= sent, do: m
  end

  # Every request and every line with its time; a request also with what it carried,
  # how long core's relay took and what the engine was given.
  defp timeline(agent, since, asked) do
    calls = asked(agent, since)

    requests =
      # The host asks for the model list to test the agent's key.
      for row <- Rig.Relay.rows(agent.id), row.over >= since, row.path != "models" do
        call = Enum.find(calls, &(&1.at >= row.at and &1.at <= row.over and (row.carried == [] or &1.ids == row.carried)))
        ids = if call, do: call.ids, else: row.carried
        who = for {_, m, name} <- asked, m.id in ids, do: name

        kind =
          case call do
            nil -> "never reached the gateway"
            call -> "#{if call.stream?, do: "streamed", else: "NOT STREAMED"}#{unless call.tools?, do: ", no tools"}"
          end

        got = if row.broken?, do: "broken off", else: "#{row.status}"

        {row.at,
         "#{row.path}, #{kind}, carries #{inspect(who)}: #{got} after #{secs(row.over - row.at)}" <>
           ", x-should-retry #{row.should_retry || "-"}"}
      end

    spaces = asked |> Enum.map(&elem(&1, 0)) |> Enum.uniq_by(& &1.id)
    of = Map.new(asked, fn {_, m, name} -> {m.id, name} end)

    lines =
      for space <- spaces, m <- shown(space), m.at >= since,
          do: {m.at, "  #{m.from} writes#{if m.of, do: " under #{of[m.of] || "?"}"}: #{inspect(m.text)}"}

    # Still open at core's relay, so without a row there.
    open =
      for call <- calls, not Enum.any?(Rig.Relay.rows(agent.id), &(call.at >= &1.at and call.at <= &1.over)) do
        who = for {_, m, name} <- asked, m.id in call.ids, do: name
        {call.at, "#{call.path}, #{if call.stream?, do: "streamed", else: "NOT STREAMED"}, carries #{inspect(who)}: still open, or its engine has gone"}
      end

    for {at, what} <- Enum.sort(requests ++ open ++ lines), do: say("      +#{secs(at - since)} #{what}")
    :ok
  end

  # All different, so that a lost charge cannot be hidden by a double one.
  defp sizes, do: Enum.to_list(1..50)

  defp charge_together(agent) do
    calls = hold(agent, 50)
    wait(30, fn -> Rig.Cloud.held() == 50 end)
    Rig.Cloud.release(Enum.shuffle(sizes()))
    {Enum.sum(sizes()), Task.await_many(calls, 60_000)}
  end

  # 1000 calls, 20 at once, then one a second until the gateway gets one again.
  defp limit_and_wait(agent, key) do
    since = now()

    1..1000
    |> Task.async_stream(fn _ -> client(agent, key).status end, max_concurrency: 20, timeout: 60_000)
    |> Stream.run()

    began = now()
    calls = length(Rig.Cloud.calls(agent.id))
    {refused, wait_ms} = until_through(agent, key, calls, began, 0)

    during = Enum.count(Rig.Cloud.calls(agent.id), &(&1 > began and &1 < began + 178_000))
    %{loop_ms: began - since, calls: calls, refused: refused, during: during, wait_ms: wait_ms}
  end

  defp until_through(agent, key, calls, began, refused) do
    client(agent, key)

    cond do
      length(Rig.Cloud.calls(agent.id)) > calls ->
        {refused, now() - began}

      now() - began > 240_000 ->
        {refused, nil}

      true ->
        Process.sleep(1_000)
        until_through(agent, key, calls, began, refused + 1)
    end
  end

  defp texts(space), do: for(m <- shown(space), do: m.text)

  defp same_space({%{id: id}, message}, %{id: id} = space), do: {space, message}
end

config = Application.get_env(:platform, PlatformWeb.Endpoint)

Application.put_env(
  :platform,
  PlatformWeb.Endpoint,
  Keyword.merge(config, server: true, watchers: [], code_reloader: false)
)

{:ok, _} = Application.ensure_all_started(:platform)
Rig.Cloud.start()
Rig.Relay.start()
Rig.Log.start()
Application.put_env(:platform, :burrow_cloud_link, url: "http://127.0.0.1:4999", token: "blt_unused")
Rig.link()

unless Rig.wait(180, &Platform.AgentHost.connected?/0), do: raise("the agent host did not connect")
Rig.say("core is up and the agent host is connected [load #{Rig.load()}]")
ctx = %{admin: Rig.person("Pat", "admin")}

for name <- String.split(System.fetch_env!("E2E_CASES")) do
  try do
    Cases.run(name, ctx)
  rescue
    error -> Rig.check("case #{name} ran to its end", false, Exception.message(error))
  catch
    :exit, reason ->
      Rig.check("case #{name} ran to its end", false, reason |> inspect() |> String.slice(0, 300))
  end

  Rig.guard_defaults()
  Rig.say("Case #{name} done")
end

{checks, failed} = {Process.get(:checks, 0), Process.get(:failed, 0)}
Rig.say(if failed == 0, do: "ALL PASSED (#{checks} checks)", else: "#{failed} of #{checks} checks FAILED")
System.halt(if failed == 0, do: 0, else: 1)
