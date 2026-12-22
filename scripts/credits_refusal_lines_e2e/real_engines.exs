# Cases 8 and 9 of scripts/credits-refusal-lines-e2e.sh (task 01a29c1b): the same
# relay and stub gateway as rig.exs, with a REAL Claude Code and a REAL Codex. They
# run in the agent host's own image, started by core as every hosted agent is, so
# their environment, key and channel are the product's. Core's limits are the
# real ones.

defmodule Rig.Model do
  @moduledoc """
  The stub gateway's answers to a real engine: it replies "On it." to the newest
  channel message with `burrow_reply`, then ends the turn. The shapes are those of
  scripts/agent_guard_outage_e2e/core_rig.exs.
  """
  import Plug.Conn

  @reply ~r/(^|_)burrow_reply$/
  @tag ~r/<channel [^>]*space_id=\\?"([0-9a-f-]{36})/

  @doc "The first half of an answer, for a stream that breaks off."
  def half("responses") do
    n = System.unique_integer([:positive])

    events([
      {"response.created", %{response: %{id: "resp_#{n}"}}},
      {"response.output_item.added",
       %{output_index: 0, item: %{type: "message", id: "msg_#{n}", role: "assistant", content: []}}},
      {"response.output_text.delta", %{output_index: 0, content_index: 0, item_id: "msg_#{n}", delta: "HALF"}}
    ])
  end

  def half("messages"),
    do: %{type: "text", text: "HALF"} |> message() |> Enum.take(3) |> events()

  def answer(conn, "responses", body) do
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

    usage = %{input_tokens: 10, output_tokens: 2, total_tokens: 12}

    sse(
      conn,
      [{"response.created", %{response: %{id: "resp_#{n}"}}}] ++
        call ++ [{"response.completed", %{response: %{id: "resp_#{n}", usage: usage}}}]
    )
  end

  def answer(conn, "messages", body) do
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

    if body["stream"], do: sse(conn, message(block)), else: json(conn, whole(block))
  end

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

  defp whole(block) do
    %{
      id: "msg_#{System.unique_integer([:positive])}",
      type: "message",
      role: "assistant",
      model: "claude-sonnet-5-5",
      content: [block],
      stop_reason: stop(block),
      stop_sequence: nil,
      usage: %{input_tokens: 10, output_tokens: 2}
    }
  end

  defp message(block) do
    {empty, delta} =
      if block.type == "tool_use",
        do: {%{block | input: %{}}, %{type: "input_json_delta", partial_json: Jason.encode!(block.input)}},
        else: {%{block | text: ""}, %{type: "text_delta", text: block.text}}

    start = %{whole(block) | content: [], stop_reason: nil}

    [
      {"message_start", %{message: start}},
      {"content_block_start", %{index: 0, content_block: empty}},
      {"content_block_delta", %{index: 0, delta: delta}},
      {"content_block_stop", %{index: 0}},
      {"message_delta",
       %{delta: %{stop_reason: stop(block), stop_sequence: nil}, usage: %{output_tokens: 2}}},
      {"message_stop", %{}}
    ]
  end

  defp events(events) do
    Enum.map(events, fn {type, data} ->
      "event: #{type}\ndata: #{Jason.encode!(Map.put(data, :type, type))}\n\n"
    end)
  end

  defp sse(conn, events),
    do: conn |> put_resp_content_type("text/event-stream", nil) |> send_resp(200, events(events))

  defp json(conn, body),
    do: conn |> put_resp_content_type("application/json") |> send_resp(200, Jason.encode!(body))
end

defmodule Rig.Real do
  @moduledoc "Cases 8 and 9. See the header of the script."
  import Rig, except: [wait: 2, wait: 3, agent: 3, pass: 1]

  alias Platform.AgentHost
  alias Platform.Agents.NativeAgents

  def pass("8") do
    say("Case 8. Real Claude Code, core's real limits: #{limits()}.")
    begin()
    down = &(headline(&1) <> "#{&1} can't reply right now: the model service is down.")
    wrong = &(headline(&1) <> "Something went wrong before #{&1} could reply.")
    [pat, robin] = for name <- ["Pat", "Robin"], do: person(name)

    with_agent("Ada", :claude, "502 for every call; Robin writes 20 s after Pat", fn agent ->
      Rig.Cloud.script(agent.id, [{:provider_error, 502}])
      {space_p, first, watch, since} = ask(pat, agent)
      Process.sleep(20_000)
      {space_r, second} = dm(robin, agent, "Question from Robin")
      wait(240, fn -> lines(space_r) != [] end)
      # Long enough for the longest pause between two of its tries, 40 s.
      Process.sleep(60_000)
      calls = timeline(agent, since, %{first.id => "Pat", second.id => "Robin"}, [space_p, space_r])
      pane(agent)

      {pats, later} = Enum.split_with(calls, &(second.id not in &1.ids))
      check("one line under Pat's message", told(space_p) == [{first.id, down.(agent.name)}], told(space_p))
      check("one line under Robin's", told(space_r) == [{second.id, down.(agent.name)}], told(space_r))
      line = told_at(space_p)
      check("Pat's came one to two minutes after the first failure", line != nil and (line - hd(pats).at) in 60_000..120_000, line && line - hd(pats).at)
      check("with the last try of that turn, and not before it", line != nil and (line - List.last(pats).at) in 0..2_000, line && line - List.last(pats).at)
      check("after it, one request: the queue's, which is no retry", length(later) == 1 and Enum.all?(calls -- later, &(line != nil and &1.at <= line)), length(later))
      late = told_at(space_r)
      check("Robin's came within 10 s of Pat's", late != nil and line != nil and (late - line) in 0..10_000, late && line && late - line)
      busy = for {t, :busy} <- Rig.Watch.events(watch), line == nil or t > line, do: t - since
      check("nobody was told that it is busy after Pat's line", busy == [], busy)
    end)

    with_agent("Bea", :claude, "a provider's own 400", fn agent ->
      Rig.Cloud.script(agent.id, [{:own_error, 400}])
      {space, message, _watch, since} = ask(pat, agent)
      wait(120, fn -> lines(space) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("one line", told(space) == [{message.id, wrong.(agent.name)}], told(space))
      line = told_at(space)
      check("within 10 s of the last try, and after it", line != nil and (line - List.last(calls).at) in 0..10_000, line && line - List.last(calls).at)
    end)

    with_agent("Cleo", :claude, "502 three times, then an answer", fn agent ->
      Rig.Cloud.script(agent.id, List.duplicate({:provider_error, 502}, 3) ++ [:real_answer])
      {space, message, _watch, since} = ask(pat, agent)
      wait(120, fn -> mine(space, agent, message) != [] end)
      Process.sleep(75_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("the fourth try went through", length(calls) >= 4, length(calls))
      check("Pat has the model's answer", mine(space, agent, message) == ["On it."], texts(space))
      check("and no line, a minute later too", told(space) == [], told(space))
    end)

    with_agent("Eve", :claude, "every answer breaks off after its first bytes", fn agent ->
      Rig.Cloud.script(agent.id, [:cut])
      {space, message, _watch, since} = ask(pat, agent)
      wait(480, fn -> lines(space) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("one line", told(space) == [{message.id, wrong.(agent.name)}], told(space))
      line = told_at(space)
      last = List.last(calls).at
      check("a minute after the last try: no header could be sent", line != nil and (line - last) in 59_000..65_000, line && line - last)
    end)

    with_agent("Dina", :claude, "provider_error at 401", fn agent ->
      Rig.Cloud.script(agent.id, [{:provider_error, 401}])
      {space, message, _watch, since} = ask(pat, agent)
      wait(60, fn -> lines(space) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("one line", told(space) == [{message.id, down.(agent.name)}], told(space))
      line = told_at(space)
      check("at once: one try, and the line with it", length(calls) == 1 and line != nil and (line - hd(calls).at) in 0..2_000, {length(calls), line && line - hd(calls).at})
      screen = pane(agent)
      check("the screen shows the failed call", screen =~ "API Error", screen)
      check("and doesn't ask for a login", not (screen =~ ~r{/login|log ?in}i), screen)
      check("core doesn't take the agent for signed out", state(agent) == "running", state(agent))
    end)
  end

  def pass("9") do
    say("Case 9. Real Codex, and a stream that breaks partway: core closes the connection.")
    begin()
    pat = person("Pat")

    with_agent("Cody", :codex, "the stream breaks once, the next one is whole", fn agent ->
      Rig.Cloud.script(agent.id, [:cut, :real_answer])
      {space, message, _watch, since} = ask(pat, agent)
      wait(120, fn -> mine(space, agent, message) != [] end)
      Process.sleep(20_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("Codex tried again", length(calls) >= 2, length(calls))
      check("core had closed the first connection", closed(agent, since) == 1, closed(agent, since))
      check("Pat has the answer, and nothing else", {told(space), mine(space, agent, message)} == {[], ["On it."]}, texts(space))
    end)

    with_agent("Dex", :codex, "every stream breaks", fn agent ->
      Rig.Cloud.script(agent.id, [:cut])
      {space, message, _watch, since} = ask(pat, agent)
      wait(240, fn -> mine(space, agent, message) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("Codex tried again", length(calls) >= 2, length(calls))
      check("core closed each connection", closed(agent, since) == length(calls), closed(agent, since))
      check("Pat has exactly one line, the bridge's", {told(space), mine(space, agent, message)} == {[], [Rig.Engine.bridge()]}, texts(space))
    end)
  end

  # ── The agents ──────────────────────────────────────────────────────────

  defp begin do
    Rig.Relay.start()
    # The script waits for this line to start the agents' container.
    say("the agents' container can start")
    unless wait(300, &AgentHost.connected?/0), do: raise("the agent host did not connect")
    Rig.Cloud.set(:real_answer)
  end

  defp limits do
    if Code.ensure_loaded?(Platform.Chat.ReplyFailure.FailedCalls),
      do: inspect(apply(Platform.Chat.ReplyFailure.FailedCalls, :config, [])),
      else: "none"
  end

  defp with_agent(name, engine, title, fun) do
    say()
    say("-- #{name} (#{engine}): #{title}")
    owner = person("Olive")
    model = if engine == :codex, do: "stub-gpt", else: "claude-sonnet-5-5"
    {:ok, row, _} = NativeAgents.create(owner.id, %{name: name, usage: :metered, model: model})
    agent = %{id: row.id, name: row.name, row: row}

    try do
      start!(agent, owner)
      fun.(agent)
    rescue
      error -> check("it ran to its end", false, Exception.message(error))
    end

    AgentHost.stop_agent(row)
  end

  defp start!(agent, owner) do
    :ok = AgentHost.start_agent(agent.row)
    unless wait(180, fn -> state(agent) == "running" end), do: raise("it did not start: #{inspect(state(agent))}")

    # A message that arrives while the engine is still launching is lost.
    ready? =
      Enum.any?(1..6, fn _ ->
        {space, hello} = dm(owner, agent, "Are you there?")
        wait(30, fn -> mine(space, agent, hello) != [] end)
      end)

    unless ready?, do: raise("it runs but does not answer")
    # Its turn goes on after the answer. The case must not break into that.
    wait(60, fn -> now() - List.last(Rig.Cloud.log(agent.id)).at > 5_000 end)
    say("  it runs, and has answered a first message")
  end

  defp state(agent) do
    case AgentHost.status(agent.id) do
      nil -> nil
      status -> to_string(status.state)
    end
  end

  defp ask(person, agent) do
    {:ok, space} = Platform.Chat.find_or_create_dm(person.id, "agent", agent.id)
    watch = Rig.Watch.start(space)
    since = now()
    {_, message} = dm(person, agent, "Question from #{person.name}")
    {space, message, watch, since}
  end

  # ── What happened ───────────────────────────────────────────────────────

  # Prints every request and every line with its time. Returns the main calls.
  defp timeline(agent, since, names, spaces) do
    rows = Rig.Relay.rows(agent.id)
    calls = for call <- Rig.Cloud.log(agent.id), call.at >= since, do: call

    requests =
      for call <- calls do
        row = rows |> Enum.filter(&(&1.at <= call.at and call.at <= &1.over)) |> Enum.max_by(& &1.at, fn -> nil end)
        who = for {id, name} <- names, id in call.ids, do: name
        kind = if call.main?, do: "main call", else: "side request, no tools"
        got = if row, do: "#{row.status}#{if row.should_retry == "false", do: ", told to stop"}", else: "?"
        {call.at, "#{kind}, carries #{inspect(Enum.sort(who))}: #{got}"}
      end

    posts =
      for space <- spaces, m <- messages(space), ms(m.inserted_at) >= since, m.author_agent_id == agent.id or m.content_type == "system" do
        {ms(m.inserted_at), "#{if m.content_type == "system", do: "LINE", else: "#{agent.name} posts"}: #{inspect(m.content)}"}
      end

    for {at, what} <- Enum.sort(requests ++ posts), do: say("  +#{secs(at - since)}  #{what}")
    Enum.filter(calls, & &1.main?)
  end

  # Requests the relay ended by closing the connection.
  defp closed(agent, since),
    do: Enum.count(Rig.Relay.rows(agent.id), &(&1.at >= since and is_binary(&1.status)))

  defp told_at(space) do
    case lines(space) do
      [line | _] -> ms(line.inserted_at)
      [] -> nil
    end
  end

  defp pane(agent) do
    case AgentHost.recent_output(agent.id, lines: 40) do
      {:ok, %{hidden: nil, lines: lines}} ->
        say("  its screen:")
        for line <- lines, String.trim(line) != "", do: say("    | #{line}")
        Enum.join(lines, "\n")

      other ->
        say("  its screen: #{inspect(other)}")
        inspect(other)
    end
  end

  defp now, do: System.os_time(:millisecond)

  defp wait(seconds, fun), do: poll(now() + seconds * 1000, fun)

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
end

defmodule Rig.Relay do
  @moduledoc """
  What core's relay answered, seen through Phoenix's telemetry. A connection the
  relay closed shows as an exception, whose conn is the one from before the
  relay: no agent in it. One agent runs at a time, so those are its own.
  """

  def start do
    {:ok, _} = Agent.start_link(fn -> [] end, name: __MODULE__)
    events = for last <- [:stop, :exception], do: [:phoenix, :router_dispatch, last]
    :telemetry.attach_many("rig-relay", events, &__MODULE__.handle/4, nil)
  end

  def handle([_, _, last], %{duration: duration}, %{conn: conn}, _config) do
    if String.starts_with?(conn.request_path, "/api/agents/llm/") do
      over = System.os_time(:millisecond)

      agent_id =
        case conn.private[:agent_llm_relay_agent] do
          {:ok, agent} -> agent.id
          _ -> nil
        end

      row = %{
        agent: agent_id,
        at: over - System.convert_time_unit(duration, :native, :millisecond) - 1,
        over: over,
        status: if(last == :exception, do: "broken off, connection closed", else: conn.status),
        should_retry: List.first(Plug.Conn.get_resp_header(conn, "x-should-retry"))
      }

      Agent.update(__MODULE__, &[row | &1])
    end
  end

  def rows(agent_id), do: for(row <- Agent.get(__MODULE__, &Enum.reverse/1), row.agent in [agent_id, nil], do: row)
end
