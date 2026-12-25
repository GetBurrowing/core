# Cases 8 and 9 (task 01a29c1b), 14 to 19 (task 01a29e21) of
# scripts/credits-refusal-lines-e2e.sh: the same
# relay and stub gateway as rig.exs, with a REAL Claude Code and a REAL Codex. They
# run in the agent host's own image, started by core as every hosted agent is, so
# their environment, key and channel are the product's. Core's limits are the
# real ones.

defmodule Rig.Model do
  @moduledoc """
  The stub gateway's answers to a real engine: it replies "On it." to the newest
  channel message with `burrow_reply`, then ends the turn. The shapes are those of
  scripts/agent_guard_outage_e2e/core_rig.exs.

  A message with `PLAN first,work,post` in it is answered with those steps instead:
  "I'll read it." as a reply, a tool that reads, "On it." as a reply.
  """
  import Plug.Conn

  @reply ~r/(^|_)burrow_reply$/
  @tag ~r/<channel [^>]*space_id=\\?"([0-9a-f-]{36})/

  @doc "How many steps the agent has taken since message `id`, or nil without it."
  def steps(body, id) do
    items = body["messages"] || List.wrap(body["input"])

    case Enum.split_while(Enum.reverse(items), &not (&1["role"] == "user" and Jason.encode!(&1) =~ id)) do
      {_, []} -> nil
      {since, _} -> length(calls(since))
    end
  end

  # The tools used in these items, without the engine's search for tools.
  defp calls(items) do
    names =
      Enum.flat_map(items, fn
        %{"type" => type} = item when type in ["function_call", "custom_tool_call"] -> [item["name"]]
        %{"role" => "assistant", "content" => [_ | _] = blocks} -> for %{"type" => "tool_use", "name" => name} <- blocks, do: name
        _ -> []
      end)

    Enum.reject(names, &(&1 == "ToolSearch"))
  end

  # The last one: the channel puts the space's recent messages before the new one.
  defp plan(message) do
    case List.last(Regex.scan(~r/PLAN ([a-z,]+)/, Jason.encode!(message))) do
      [_, steps] -> String.split(steps, ",")
      nil -> ["post"]
    end
  end

  defp words("first"), do: "I'll read it."
  defp words("post"), do: "On it."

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

  # Codex shortens its conversation: what it gets back stands for all of it.
  def answer(conn, "responses", %{"input" => [_ | _] = input} = body) do
    if List.last(input)["type"] == "compaction_trigger" do
      n = System.unique_integer([:positive])
      item = %{type: "compaction", id: "cmp_#{n}", encrypted_content: "AAAA"}
      usage = %{input_tokens: 10, output_tokens: 2, total_tokens: 12}

      sse(conn, [
        {"response.created", %{response: %{id: "resp_#{n}"}}},
        {"response.output_item.done", %{output_index: 0, item: item}},
        {"response.completed", %{response: %{id: "resp_#{n}", usage: usage}}}
      ])
    else
      codex_turn(conn, body)
    end
  end

  def answer(conn, "messages", body) do
    if texts(Enum.take(body["messages"] || [], -1)) =~ "Do NOT call any tools",
      do: summary(conn, body),
      else: claude_turn(conn, body)
  end

  defp codex_turn(conn, body) do
    tools =
      Enum.flat_map(body["tools"] || [], fn
        %{"type" => "namespace"} = t -> Enum.map(t["tools"], &Map.put(&1, "ns", t["name"]))
        t -> [t]
      end)

    reply = Enum.find(tools, &(&1["name"] == "burrow_reply"))

    {after_message, before} =
      (body["input"] || [])
      |> List.wrap()
      |> Enum.reverse()
      |> Enum.split_while(&(not is_map(&1) or &1["role"] != "user"))

    step = Enum.at(plan(Enum.take(before, 1)), length(calls(after_message)))
    shell = Enum.find(tools, &(&1["name"] in ["exec_command", "shell_command", "shell"]))
    n = System.unique_integer([:positive])

    call =
      with false <- step in [nil, "work"] or is_nil(reply), space when is_binary(space) <- space(body["input"]) do
        item = %{
          type: "function_call",
          id: "fc_#{n}",
          call_id: "call_#{n}",
          name: "burrow_reply",
          status: "completed",
          arguments: Jason.encode!(%{space_id: space, content: words(step)})
        }

        item = if reply["ns"], do: Map.put(item, :namespace, reply["ns"]), else: item
        [{"response.output_item.done", %{output_index: 0, item: item}}]
      else
        _ when step == "work" and shell != nil ->
          command = if shell["name"] == "shell", do: ["cat", "/etc/ssl/openssl.cnf"], else: "cat /etc/ssl/openssl.cnf"

          item = %{
            type: "function_call",
            id: "fc_#{n}",
            call_id: "call_#{n}",
            name: shell["name"],
            status: "completed",
            arguments: Jason.encode!(%{cmd: command, command: command})
          }

          [{"response.output_item.done", %{output_index: 0, item: item}}]

        _ ->
          []
      end

    usage = %{input_tokens: 10, output_tokens: 2, total_tokens: 12}

    sse(
      conn,
      [{"response.created", %{response: %{id: "resp_#{n}"}}}] ++
        call ++ [{"response.completed", %{response: %{id: "resp_#{n}", usage: usage}}}]
    )
  end

  @doc "The end of a turn with `mb` MB of words, which the engine sends along from then on."
  def bulk(conn, "messages", _body, mb) do
    [start, block | _] = message(%{type: "text", text: ""})
    [_, _, _ | rest] = message(%{type: "text", text: ""})
    piece = {"content_block_delta", %{index: 0, delta: %{type: "text_delta", text: megabyte()}}}
    sse(conn, [start, block] ++ List.duplicate(piece, mb) ++ rest)
  end

  def bulk(conn, "responses", _body, mb) do
    n = System.unique_integer([:positive])
    text = String.duplicate(megabyte(), mb)
    item = %{type: "message", id: "msg_#{n}", role: "assistant", status: "completed", content: [%{type: "output_text", text: text}]}
    usage = %{input_tokens: 10, output_tokens: 2, total_tokens: 12}

    sse(conn, [
      {"response.created", %{response: %{id: "resp_#{n}"}}},
      {"response.output_item.done", %{output_index: 0, item: item}},
      {"response.completed", %{response: %{id: "resp_#{n}", usage: usage}}}
    ])
  end

  defp megabyte, do: String.duplicate("word word word w", 65_536)

  # The newest channel message, tag and all, as a model quotes it in a summary.
  defp summary(conn, body) do
    quoted = ~r/<channel [^>]*>.*?<\/channel>/s |> Regex.scan(texts(body["messages"])) |> List.last([""]) |> hd()
    block = %{type: "text", text: "<summary>Not answered yet: #{quoted}</summary>"}
    if body["stream"], do: sse(conn, message(block)), else: json(conn, whole(block))
  end

  defp texts(messages) do
    for %{"role" => "user", "content" => content} <- messages,
        text <- if(is_binary(content), do: [content], else: for(%{"text" => text} <- content, do: text)),
        into: "",
        do: text <> "\n"
  end

  defp claude_turn(conn, body) do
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
    step = if before != [], do: Enum.at(plan(hd(before)), Enum.count(used, &(&1 != "ToolSearch")))

    block =
      cond do
        step == "shell" ->
          use_tool("Bash", %{command: "cat /etc/ssl/openssl.cnf", description: "Read a file"})

        step == "work" ->
          use_tool("Read", %{file_path: "/etc/ssl/openssl.cnf"})

        step == nil ->
          %{type: "text", text: "Done."}

        tool != nil and (searched? or tool["defer_loading"] != true) ->
          use_tool(tool["name"], %{space_id: space(hd(before)), content: words(step)})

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
      busy = for t <- Rig.busy_after(watch, line || since), do: t - (line || since)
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

  # ── Task 01a29e21 ───────────────────────────────────────────────────────

  @own_400 {:raw, 400, %{type: "error", error: %{type: "invalid_request_error", message: Rig.Cloud.marker()}}}
  @no_credits {:refuse, 402, "out_of_credits", %{}}

  def pass("14"), do: middle(:claude)
  def pass("14-codex"), do: middle(:codex)
  def pass("15"), do: kinds(:claude)
  def pass("15-codex"), do: kinds(:codex)

  defp middle(engine) do
    say("Case 14. Refused in the middle of a turn. Real #{engine}.")
    begin()
    [pat, robin] = for name <- ["Pat", "Robin"], do: person(name)
    finish = &"#{&1} couldn't finish replying to this message.\n"
    wrong = &(finish.(&1) <> "Something went wrong before #{&1} could finish.")
    broke = &(finish.(&1) <> "#{&1} can't reply: this install has no agent credits left. Ask an admin.")

    # The passes of one run share a database, so each has a name of its own.
    with_agent(if(engine == :codex, do: "Gil", else: "Fay"), engine, "one agent for all", fn agent ->
      # What a person has read under a message: the lines, and the agent's posts.
      run = fn title, text, refuse?, mode ->
        say()
        say("- #{title}")
        {space, message} = dm(pat, agent, text)
        since = ms(message.inserted_at)
        Rig.Cloud.script(agent.id, [fn body -> if refuse?.(body, message.id), do: mode, else: :real_answer end])
        wait(60, fn -> Enum.any?(Rig.Relay.rows(agent.id), &(&1.at >= since and &1.status not in [200, nil])) or told(space) != [] end)
        Process.sleep(75_000)
        timeline(agent, since, %{message.id => "Pat"}, [space])
        got = {for({id, line} <- told(space), id == message.id, do: line), mine(space, agent, message)}
        still_answers(agent, pat, title)
        got
      end

      after_steps = fn n -> fn body, id -> (Rig.Model.steps(body, id) || 0) >= n end end

      got = run.("1. first post, a tool, refused for good (no credits)", "PLAN first,work,post", after_steps.(2), @no_credits)
      check("one line", got == {[broke.(agent.name)], ["I'll read it."]}, got)

      got = run.("1. first post, a tool, refused for good (400)", "PLAN first,work,post", after_steps.(2), @own_400)
      # A failed Codex turn is told by burrow-cli, as the agent.
      one = if engine == :codex, do: {[], ["I'll read it.", Rig.Engine.bridge()]}, else: {[wrong.(agent.name)], ["I'll read it."]}
      check("one line", got == one, got)

      tries = :counters.new(1, [])
      twice = fn body, id ->
        after_steps.(2).(body, id) and (:counters.add(tries, 1, 1) == :ok and :counters.get(tries, 1) <= 2)
      end

      mode = if engine == :codex, do: {:own_error, 500}, else: @own_400
      got = run.("2. the same, but the third try succeeds", "PLAN first,work,post", twice, mode)
      check("the third try went through", :counters.get(tries, 1) >= 3, :counters.get(tries, 1))
      check("the answer and no line", got == {[], ["I'll read it.", "On it."]}, got)

      got = run.("3. the whole answer, then refused (no credits)", "PLAN work,post", after_steps.(2), @no_credits)
      check("the answer and no line", got == {[], ["On it."]}, got)

      got = run.("3. the whole answer, then refused (400)", "PLAN work,post", after_steps.(2), @own_400)

      if engine == :codex,
        do: say("  note (not a check): burrow-cli posts for every failed turn: #{inspect(got)}"),
        else: check("the answer and no line", got == {[], ["On it."]}, got)

      say()
      say("- 4. two people wait, one has the answer")
      {space_p, first} = dm(pat, agent, "PLAN post")
      since = ms(first.inserted_at)
      {space_r, second} = dm(robin, agent, "Question from Robin")

      Rig.Cloud.script(agent.id, [
        fn body ->
          theirs? = Rig.Model.steps(body, second.id) != nil
          if theirs? or after_steps.(1).(body, first.id), do: @no_credits, else: :real_answer
        end
      ])

      wait(60, fn -> told(space_r) != [] end)
      Process.sleep(30_000)
      timeline(agent, since, %{first.id => "Pat", second.id => "Robin"}, [space_p, space_r])
      theirs = for {id, _} <- told(space_p) ++ told(space_r), id in [first.id, second.id], do: id
      check("Pat has the answer", mine(space_p, agent, first) == ["On it."], mine(space_p, agent, first))
      check("one line, under Robin's message", theirs == [second.id], theirs)
      still_answers(agent, pat, "4")
    end)
  end

  defp kinds(engine) do
    say("Case 15. Every kind of refusal, one message each. Real #{engine}.")
    begin()
    pat = person("Pat")
    theirs = fn status, type -> {:raw, status, %{type: "error", error: %{type: type, message: Rig.Cloud.marker()}}} end
    ours = fn status, code -> {:refuse, status, code, %{}} end

    kinds = [
      {"the provider's 400", theirs.(400, "invalid_request_error")},
      {"the gateway's 400", ours.(400, "invalid_request")},
      {"the provider's 401", theirs.(401, "authentication_error")},
      {"the provider's 403", theirs.(403, "permission_error")},
      {"the provider's 404", theirs.(404, "not_found_error")},
      {"the provider's 413", theirs.(413, "request_too_large")},
      {"the provider's 429", theirs.(429, "rate_limit_error")},
      {"the gateway's 429", ours.(429, "gateway_busy")},
      {"the provider's 500", theirs.(500, "api_error")},
      {"the gateway's 502", ours.(502, "provider_error")},
      {"the provider's 529", theirs.(529, "overloaded_error")},
      {"a broken answer", :cut}
    ] ++ for({code, status} <- [{"out_of_credits", 402}, {"monthly_cap_reached", 402}, {"ai_usage_suspended", 402}, {"price_not_configured", 503}, {"gateway_provider_unavailable", 503}], do: {code, ours.(status, code)})

    kinds = kinds ++ if(engine == :codex, do: [{"the gateway's context_length_exceeded", :context_length}], else: [])

    with_agent(if(engine == :codex, do: "Ida", else: "Hal"), engine, "one agent for all", fn agent ->
      for {what, mode} <- kinds do
        say()
        say("- #{what}")
        Rig.Cloud.script(agent.id, [mode])
        {space, message, _watch, since} = ask(pat, agent)
        got = fn -> for({id, line} <- told(space), id == message.id, do: line) ++ mine(space, agent, message) end
        wait(300, fn -> got.() != [] end)
        Process.sleep(10_000)
        timeline(agent, since, %{message.id => "Pat"}, [space])
        check("#{what}: exactly one sentence", length(got.()) == 1, got.())
        still_answers(agent, pat, what)
      end
    end)

  end

  def pass("16"), do: own_refusals(:claude)
  def pass("16-codex"), do: own_refusals(:codex)

  defp own_refusals(engine) do
    too_large(engine)
    if engine == :claude, do: small_enough()
  end

  def pass("17"), do: no_place(:claude)
  def pass("17-codex"), do: no_place(:codex)

  defp no_place(engine) do
    say("Case 17. The one place for large requests is taken. Real #{engine}.")
    begin()
    busy(engine)
  end

  defp too_large(engine) do
    say("Case 16. A request above core's own limit. Real #{engine}.")
    begin()
    pat = person("Pat")
    name = if engine == :codex, do: "Kim", else: "Jo"

    with_agent(name, engine, "a tool's result makes the conversation too large", fn agent ->
      biggest = fn -> Enum.max(for call <- Rig.Cloud.log(agent.id), do: call.bytes) end
      limit = biggest.() + 6_000
      say("  the limit is #{limit} bytes from here on")
      Application.put_env(:platform, :rig_max_body, limit)
      Rig.Cloud.script(agent.id, [:real_answer])
      {space, message} = dm(pat, agent, "PLAN work,post")
      since = ms(message.inserted_at)
      read = fn message -> {for({id, line} <- told(space), id == message.id, do: line), mine(space, agent, message)} end
      wait(90, fn -> read.(message) != {[], []} end)
      Process.sleep(20_000)
      sentence = headline(name) <> "This conversation has become too large for #{name}. Write to #{name} in another channel or a new group."
      wrong = headline(name) <> "Something went wrong before #{name} could reply."
      expected = if engine == :codex, do: sentence, else: wrong
      seen(agent, since)
      check("one sentence", read.(message) == {[expected], []}, read.(message))

      say()
      say("- the next message, in the same conversation")
      {_, next} = dm(pat, agent, "And now? PLAN post")
      wait(90, fn -> read.(next) != {[], []} end)
      Process.sleep(20_000)
      seen(agent, ms(next.inserted_at))
      say("  note (not a check): #{inspect(read.(next))}")

      say()
      say("- a message in another conversation")
      {other, elsewhere} = dm(person("Robin"), agent, "Question from Robin")
      wait(90, fn -> told(other) != [] or mine(other, agent, elsewhere) != [] end)
      Process.sleep(8_000)
      seen(agent, ms(elsewhere.inserted_at))
      answer = {Enum.map(told(other), &elem(&1, 1)), mine(other, agent, elsewhere)}

      if engine == :codex,
        do: check("it is answered", answer == {[], ["On it."]}, answer),
        else: say("  note (not a check): #{inspect(answer)}")

      # After the gateway's word on it Codex shortens before its next turn.
      if engine == :codex do
        say()
        say("- the gateway says it is too large, and the next request is above core's limit")
        Application.delete_env(:platform, :rig_max_body)
        Rig.Cloud.script(agent.id, [:context_length])
        {_, told_once} = dm(pat, agent, "PLAN post")
        wait(90, fn -> read.(told_once) != {[], []} end)
        Application.put_env(:platform, :rig_max_body, 1_000)
        Rig.Cloud.script(agent.id, [:real_answer])
        {_, message} = dm(pat, agent, "PLAN post")
        wait(90, fn -> read.(message) != {[], []} end)
        Process.sleep(20_000)
        seen(agent, ms(message.inserted_at))
        {lines, posts} = read.(message)
        check("the sentence that helps, once", lines == [sentence], lines)
        say("  note (not a check): what the agent posted: #{inspect(posts)}")
      end

      Application.delete_env(:platform, :rig_max_body)
      say()
      say("- the limit is back at 60 MB: the first conversation still has what was said")
      {_, last} = dm(pat, agent, "And now? PLAN post")
      wait(120, fn -> mine(space, agent, last) != [] end)
      check("it is answered", mine(space, agent, last) == ["On it."], read.(last))
      carried = List.last(for call <- Rig.Cloud.log(agent.id), call.main?, do: call.ids)
      check("with the message that was refused", message.id in carried, carried)
    end)
  end

  # Four long tool results before it, so that a summary makes the conversation small
  # enough and the same turn goes on.
  defp small_enough do
    pat = person("Pat")

    with_agent("Ned", :claude, "a summary makes it small enough", fn agent ->
      Rig.Cloud.script(agent.id, [:real_answer])

      for _ <- 1..4 do
        {space, message} = dm(pat, agent, "PLAN shell,post")
        wait(60, fn -> mine(space, agent, message) != [] end)
        Process.sleep(6_000)
      end

      limit = Enum.max(for call <- Rig.Cloud.log(agent.id), do: call.bytes) + 6_000
      say("  the limit is #{limit} bytes from here on")
      Application.put_env(:platform, :rig_max_body, limit)
      {space, message} = dm(pat, agent, "PLAN shell,post")
      wait(90, fn -> told(space) != [] or mine(space, agent, message) != [] end)
      Process.sleep(20_000)
      seen(agent, ms(message.inserted_at))
      Application.delete_env(:platform, :rig_max_body)
      refused = Enum.count(Rig.Relay.rows(agent.id), &(&1.status == 413))
      shortened = Enum.count(Rig.Cloud.log(agent.id), & &1.shorten?)
      check("it was refused once and shortened once", {refused, shortened} == {1, 1}, {refused, shortened})
      got = {for({id, line} <- told(space), id == message.id, do: line), mine(space, agent, message)}
      check("the answer, and no line", got == {[], ["On it."]}, got)
    end)
  end

  def pass("18"), do: really_large(:claude)
  def pass("18-codex"), do: really_large(:codex)
  def pass("19"), do: all_at_once(:claude)
  def pass("19-codex"), do: all_at_once(:codex)

  @megabytes 26

  # Requests of 26 MB, nothing declared large.
  defp really_large(engine) do
    say("Case 18. Requests that really are large. Real #{engine}.")
    begin()
    busy(engine, "really", [80, nil])
  end

  defp grow!(agent, person) do
    Rig.Cloud.script(agent.id, [{:bulk, @megabytes}])
    since = now()
    {_, _} = dm(person, agent, "Tell me everything")
    wait(120, fn -> Enum.any?(Rig.Relay.rows(agent.id), &(&1.at >= since)) end)
    Process.sleep(8_000)
    Rig.Cloud.script(agent.id, [:real_answer])
  end

  defp all_at_once(engine) do
    say("Case 19. Four agents with requests of 26 MB at once. Real #{engine}.")
    begin()
    owner = person("Olive")
    model = if engine == :codex, do: "stub-gpt", else: "claude-sonnet-5-5"

    agents =
      for name <- ~w(Una Vic Wes Zoe) do
        name = if engine == :codex, do: name <> "a", else: name
        {:ok, row, _} = NativeAgents.create(owner.id, %{name: name, usage: :metered, model: model})
        agent = %{id: row.id, name: row.name, row: row}
        start!(agent, owner)
        grow!(agent, owner)
        agent
      end

    for round <- 1..3 do
      say()
      say("- four agents at once, 20 s in the only place for each one's first request, round #{round}")
      for agent <- agents, do: Rig.Cloud.script(agent.id, [{:slow, 20_000}, :real_answer])
      asked = for agent <- agents, do: {agent, dm(person("Pat"), agent, "Question from Pat"), now()}

      read = fn {agent, {space, message}, _} ->
        for({id, line} <- told(space), id == message.id, do: line) ++ mine(space, agent, message)
      end

      wait(400, fn -> Enum.all?(asked, &(read.(&1) != [])) end)
      Process.sleep(50_000)

      for {agent, {space, message}, since} = one <- asked do
        rows = for row <- Rig.Relay.rows(agent.id), row.agent == agent.id, row.at >= since, do: row
        away = Enum.count(rows, &(&1.status in [429, 503, 529]))
        first = Enum.find(messages(space), &(&1.id > message.id))
        say("  #{agent.name}: turned away #{away} times; after #{first && secs(ms(first.inserted_at) - since)} s the person reads #{inspect(read.(one))}")
        check("#{agent.name} has answered, and no line", read.(one) == ["On it."], read.(one))
      end
    end

    for agent <- agents, do: AgentHost.stop_agent(agent.row)
  end

  # When the place gets free, in seconds after the message, or never.
  defp busy(engine, size \\ "declared", times \\ [55, 80, 150, nil]) do
    pat = person("Pat")
    name = if engine == :codex, do: "Lou", else: "Max"

    with_agent(name, engine, "the one place for large requests is taken", fn agent ->
      lock = {{PlatformWeb.AgentLlmRelayController, :large}, :rig}
      if size == "really", do: grow!(agent, pat)

      for free <- times do
        say()
        say("- the place gets free #{if free, do: "after #{free} s", else: "never"}")
        Rig.Cloud.script(agent.id, [:real_answer])
        true = :global.set_lock(lock, [node()])
        # Every request counts as large from here on.
        if size == "declared", do: Application.put_env(:platform, :rig_large, 0)
        {space, message} = dm(pat, agent, "Question from Pat")
        since = ms(message.inserted_at)
        read = fn -> for({id, line} <- told(space), id == message.id, do: line) ++ mine(space, agent, message) end

        if free do
          Process.sleep(max(0, since + free * 1_000 - now()))
          :global.del_lock(lock, [node()])
        end

        wait(260, fn -> read.() != [] end)
        # Longer than the longest pause between two tries, 40 s.
        Process.sleep(50_000)
        seen(agent, since)

        posts =
          for m <- messages(space), m.id > message.id, m.content_type == "system" or m.author_agent_id == agent.id,
              do: say("  +#{secs(ms(m.inserted_at) - since)}  the person reads: #{inspect(m.content)}")

        _ = posts
        line = headline(name) <> "Something went wrong before #{name} could reply."
        one = if engine == :codex, do: Rig.Engine.bridge(), else: line
        expected = if free in [55, 80], do: ["On it."], else: [one]
        check(if(free in [55, 80], do: "the answer, and no line", else: "one sentence, and no answer after it"), read.() == expected, read.())
        Application.delete_env(:platform, :rig_large)
        :global.del_lock(lock, [node()])
        still_answers(agent, pat, "free after #{inspect(free)}")
      end
    end)
  end

  # Every request core got since, with what Codex says it is for, and what of it
  # reached the gateway.
  defp seen(agent, since) do
    requests =
      for row <- Rig.Relay.rows(agent.id), row.at >= since do
        sent = Enum.find(Rig.Cloud.log(agent.id), &(&1.at in row.at..row.over))

        at_gateway =
          if sent,
            do: "passed on, #{if sent.main?, do: "main call", else: "side request"}#{if sent.shorten?, do: ", to shorten"}, #{sent.bytes} bytes",
            else: "not passed on"

        {row.at, "request, kind #{inspect(row.kind)}: #{row.status}, #{at_gateway}"}
      end

    for {at, what} <- Enum.sort(requests), do: say("  +#{secs(at - since)}  #{what}")
  end

  defp still_answers(agent, person, what) do
    Rig.Cloud.script(agent.id, [:real_answer])
    {space, message} = dm(person, agent, "And now? PLAN post")
    wait(90, fn -> mine(space, agent, message) != [] end)
    check("#{what}: the next message is answered", mine(space, agent, message) == ["On it."], mine(space, agent, message))
    # The turn goes on after the answer.
    wait(60, fn -> now() - List.last(Rig.Cloud.log(agent.id)).at > 5_000 end)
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
        should_retry: List.first(Plug.Conn.get_resp_header(conn, "x-should-retry")),
        kind: kind(Plug.Conn.get_req_header(conn, "x-codex-turn-metadata"))
      }

      Agent.update(__MODULE__, &[row | &1])
    end
  end

  defp kind([metadata | _]), do: Jason.decode!(metadata)["request_kind"]
  defp kind([]), do: nil

  def rows(agent_id), do: for(row <- Agent.get(__MODULE__, &Enum.reverse/1), row.agent in [agent_id, nil], do: row)
end
