# Cases 8 and 9 (task 01a29c1b), 11 (task 01a29e0c), 13 (task 01a29e24), 14 and 15
# (task 01a29e21) and 16 (task 01a2ad97-697c) of scripts/credits-refusal-lines-e2e.sh: the same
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

  # What comes after the tools in `used`. With nothing to do but answer, only the
  # reply counts: a cut file write before it is no step.
  defp step(["post"], used), do: unless(Enum.any?(used, &(&1 =~ @reply)), do: "post")
  defp step(plan, used), do: Enum.at(plan, length(used))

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

  @doc "The same inside a tool call."
  def half_call do
    [start, block, _whole | _] = message(use_tool("Write", %{}))
    delta = %{index: 0, delta: %{type: "input_json_delta", partial_json: ~s({"content":"HALF)}}
    events([start, block, {"content_block_delta", delta}])
  end

  @doc """
  A whole answer that was cut at the output limit the request asked for: it ends
  as every answer does, with `message_stop`. The numbers in it are the request's.
  """
  def cut_off(conn, "responses", _body, _kind, _input) do
    n = System.unique_integer([:positive])

    response = %{
      id: "resp_#{n}",
      status: "incomplete",
      incomplete_details: %{reason: "max_output_tokens"},
      output: [],
      usage: %{input_tokens: 10, output_tokens: 1024, total_tokens: 1034}
    }

    sse(conn, [{"response.incomplete", %{response: response}}])
  end

  @doc """
  An answer of `items` on the Codex route. `:thinking`; `{:half_text, text}`;
  `{:run, command}`, a whole call of its shell tool, and `{:half_run, command}`, one
  that was cut. `ending`: `:whole`, or the reason why it is incomplete.
  """
  def codex(conn, body, items, ending) do
    n = System.unique_integer([:positive])
    # Named, or the call would fail for another reason than the one under test.
    true = Enum.any?(body["tools"] || [], &(&1["name"] == "exec_command"))

    done =
      for {item, i} <- Enum.with_index(items) do
        id = "#{n}_#{i}"
        {"response.output_item.done", %{output_index: i, item: codex_item(item, id)}}
      end

    usage = %{input_tokens: 10, output_tokens: 1024, total_tokens: 1034}
    response = %{id: "resp_#{n}", usage: usage}

    last =
      if ending == :whole,
        do: {"response.completed", %{response: response}},
        else:
          {"response.incomplete",
           %{response: Map.merge(response, %{status: "incomplete", incomplete_details: %{reason: ending}})}}

    sse(conn, [{"response.created", %{response: %{id: "resp_#{n}"}}}] ++ done ++ [last])
  end

  defp codex_item(:thinking, id),
    do: %{type: "reasoning", id: "rs_#{id}", summary: [], encrypted_content: "c3R1Yg=="}

  defp codex_item({:half_text, text}, id) do
    content = [%{type: "output_text", text: text, annotations: []}]
    %{type: "message", id: "msg_#{id}", role: "assistant", status: "incomplete", content: content}
  end

  defp codex_item({run, command}, id) do
    arguments = Jason.encode!(%{cmd: command})
    whole? = run == :run

    %{
      type: "function_call",
      id: "fc_#{id}",
      call_id: "call_#{id}",
      name: "exec_command",
      status: if(whole?, do: "completed", else: "incomplete"),
      arguments: if(whole?, do: arguments, else: String.slice(arguments, 0..-4//1))
    }
  end

  # A whole tool call, and the text after it is cut.
  def cut_off(conn, "messages", body, :whole_call, _input) do
    [{_, start}, {_, block}, {_, delta}, stop | _] = message(shell())

    sse(conn, [
      {"message_start", start},
      {"content_block_start", block},
      {"content_block_delta", delta},
      stop,
      {"content_block_start", %{index: 1, content_block: %{type: "text", text: ""}}},
      {"content_block_delta", %{index: 1, delta: %{type: "text_delta", text: "Half a sentence that is"}}},
      {"content_block_stop", %{index: 1}},
      {"message_delta",
       %{delta: %{stop_reason: "max_tokens", stop_sequence: nil}, usage: %{output_tokens: body["max_tokens"]}}},
      {"message_stop", %{}}
    ])
  end

  def cut_off(conn, "messages", body, kind, input) do
    {empty, delta} =
      case kind do
        :thinking ->
          {%{type: "thinking", thinking: "", signature: ""}, %{type: "thinking_delta", thinking: "Step after step"}}

        :text ->
          {%{type: "text", text: ""}, %{type: "text_delta", text: "Half a sentence that is"}}

        :write ->
          {%{type: "tool_use", id: "toolu_#{System.unique_integer([:positive])}", name: "Write", input: %{}},
           %{type: "input_json_delta", partial_json: ~s({"file_path":"/tmp/half.txt","content":"half a fi)}}
      end

    signed =
      if kind == :thinking,
        do: [{"content_block_delta", %{index: 0, delta: %{type: "signature_delta", signature: "c2ln"}}}],
        else: []

    usage = %{input_tokens: input, output_tokens: 1}
    start = %{whole(%{type: "text"}) | content: [], stop_reason: nil, usage: usage}

    sse(
      conn,
      [
        {"message_start", %{message: start}},
        {"content_block_start", %{index: 0, content_block: empty}},
        {"content_block_delta", %{index: 0, delta: delta}}
      ] ++
        signed ++
        [
          {"content_block_stop", %{index: 0}},
          {"message_delta",
           %{delta: %{stop_reason: "max_tokens", stop_sequence: nil}, usage: %{output_tokens: body["max_tokens"]}}},
          {"message_stop", %{}}
        ]
    )
  end

  @doc "A call of the reply tool, whatever the request holds. For the stand-in engine."
  def reply(conn, _body), do: sse(conn, message(use_tool("burrow_reply", %{content: "On it."})))

  @doc "A real engine's reply through its tool. Once it has posted: cut thinking."
  def reply_then_cut(conn, body) do
    if body["tools"] not in [nil, []] and next(body) == %{type: "text", text: "Done."},
      do: cut_off(conn, "messages", body, :thinking, 10),
      else: answer(conn, "messages", body)
  end

  @doc "A compaction's summary. It quotes the newest channel message, tag and all, as a model does."
  def summary(conn, body) do
    texts =
      for %{"content" => content} <- body["messages"],
          text <- if(is_list(content), do: Enum.map(content, &(&1["text"] || "")), else: [content]),
          do: text

    quoted = ~r{<channel .*?</channel>}s |> Regex.scan(Enum.join(texts, "\n")) |> List.last() |> List.wrap()
    say(conn, body, "<summary>#{summary_starts()} #{quoted}</summary>")
  end

  @doc "One that quotes nothing, so the message's tag is lost."
  def summary_without_tag(conn, body), do: say(conn, body, "<summary>#{summary_starts()} a question from Pat.</summary>")

  @doc "It is in the conversation after a compaction."
  def summary_starts, do: "Not answered yet:"

  @doc "A plain answer."
  def say(conn, body, text), do: give(conn, body, %{type: "text", text: text})

  @doc "A good call of the shell tool."
  def tool(conn, body), do: give(conn, body, shell())

  @doc "A call that starts a sub-agent, whose requests hold `helper_prompt/0`."
  def helper(conn, body) do
    input = %{
      description: "write the file",
      prompt: helper_prompt(),
      subagent_type: "general-purpose",
      run_in_background: false
    }

    give(conn, body, use_tool("Agent", input))
  end

  def helper_prompt, do: "HELPER-TASK write the whole file"

  defp shell, do: use_tool("Bash", %{command: "true", description: "Do nothing"})

  defp give(%{path_info: path} = conn, body, block) do
    cond do
      List.last(path) == "responses" -> answer(conn, "responses", body)
      body["stream"] -> sse(conn, message(block))
      true -> json(conn, whole(block))
    end
  end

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

  def answer(conn, "messages", body), do: claude_turn(conn, body)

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

    step = step(plan(Enum.take(before, 1)), calls(after_message))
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

  defp claude_turn(conn, body) do
    block = next(body)
    if body["stream"], do: sse(conn, message(block)), else: json(conn, whole(block))
  end

  # What the model would do next: the next step of the newest channel message's plan.
  defp next(body) do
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
    step = if before != [], do: step(plan(hd(before)), Enum.reject(used, &(&1 == "ToolSearch")))

    cond do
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
  @moduledoc "Cases 8, 9, 11 and 13 to 16. See the header of the script."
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

  # When the line may come, in ms after the last answer. Core's own limit is 10 s.
  @after_cut 10_000..15_000

  def pass("11") do
    say("Case 11. Real Claude Code, answers that were cut off, core's real limits: #{limits()}.")
    begin()
    [pat, robin] = for name <- ["Pat", "Robin"], do: person(name)
    thinking = {:cut_off, :thinking}

    for {name, title, second_turn} <- [
          {"Ada", "Robin writes in the middle of Pat's turn, and Robin's own turn is cut too", {:after, 3_000, thinking}},
          {"Bea", "Robin writes in the middle of Pat's turn, and Robin's own turn is answered", :real_answer}
        ] do
      with_agent(name, :claude, title, fn agent ->
        # Robin's message is in the request: that is Robin's turn.
        {:ok, robins} = Agent.start_link(fn -> nil end)

        Rig.Cloud.script(agent.id, fn ids ->
          if Agent.get(robins, & &1) in ids, do: second_turn, else: {:after, 3_000, thinking}
        end)

        {space_p, first, watch_p, since} = ask(pat, agent)
        Process.sleep(4_000)
        {:ok, space_r} = Platform.Chat.find_or_create_dm(robin.id, "agent", agent.id)
        watch_r = Rig.Watch.start(space_r)
        {_, second} = dm(robin, agent, "Question from Robin")
        Agent.update(robins, fn _ -> second.id end)
        wait(90, fn -> lines(space_p) != [] and (lines(space_r) != [] or mine(space_r, agent, second) != []) end)
        Process.sleep(60_000)
        calls = timeline(agent, since, %{first.id => "Pat", second.id => "Robin"}, [space_p, space_r])
        {pats, later} = Enum.split_with(calls, &(second.id not in &1.ids))
        check("Robin wrote during Pat's turn", ms(second.inserted_at) in hd(pats).at..List.last(pats).at, ms(second.inserted_at) - since)
        check("Pat's turn: 4 requests, then Claude Code gave it up", length(pats) == 4, length(pats))
        check("Robin's turn is one of its own, with Pat's tag in it too", later != [] and Enum.all?(later, &(first.id in &1.ids)), Enum.map(later, & &1.ids))
        check("one line under Pat's message, never a second", told(space_p) == [{first.id, ran_out(agent.name)}], told(space_p))
        line = told_at(space_p)
        check("it came when Robin's turn began", line != nil and later != [] and (line - hd(later).at) in 0..2_000, line && later != [] && line - hd(later).at)
        check("the agent posted nothing to Pat", mine(space_p, agent, first) == [], texts(space_p))

        if second_turn == :real_answer do
          check("Robin has the model's answer, and no line, a minute later too", {told(space_r), mine(space_r, agent, second)} == {[], ["On it."]}, texts(space_r))
        else
          check("Robin's turn: 4 requests", length(later) == 4, length(later))
          check("one line under Robin's", told(space_r) == [{second.id, ran_out(agent.name)}], told(space_r))
          check_line(agent, space_r, later)
          not_busy(space_r, watch_r)
        end

        not_busy(space_p, watch_p)
        note_pauses(agent, pats, later)
      end)
    end

    for {name, title, kind} <- [{"Cleo", "four cut thinking answers", :thinking}, {"Dina", "four cut text answers", :text}] do
      with_agent(name, :claude, title, fn agent ->
        Rig.Cloud.script(agent.id, [{:cut_off, kind}])
        {space, message, watch, since} = ask(pat, agent)
        wait(60, fn -> lines(space) != [] end)
        Process.sleep(60_000)
        calls = timeline(agent, since, %{message.id => "Pat"}, [space])
        pane(agent)
        check("4 requests and none after them", length(calls) == 4, length(calls))
        check("one line", told(space) == [{message.id, ran_out(agent.name)}], told(space))
        check_line(agent, space, calls)
        not_busy(space, watch)
        note_pauses(agent, calls)
      end)
    end

    with_agent("Eve", :claude, "three cut and then a good one", fn agent ->
      # The good one is slower than core's limit.
      Rig.Cloud.script(agent.id, [thinking, thinking, thinking, {:after, 12_000, :real_answer}, :real_answer])
      {space, message, _watch, since} = ask(pat, agent)
      wait(120, fn -> mine(space, agent, message) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("the fourth request went through", length(calls) >= 4, length(calls))
      check("Pat has the model's answer", mine(space, agent, message) == ["On it."], texts(space))
      check("and no line, a minute later too", told(space) == [], told(space))
      note_pauses(agent, Enum.take(calls, 4))
    end)

    with_agent("Kim", :claude, "a reply through the real reply tool, then four cut answers", fn agent ->
      Rig.Cloud.script(agent.id, [:reply_then_cut])
      {space, message, _watch, since} = ask(pat, agent)
      wait(60, fn -> mine(space, agent, message) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("4 cut answers after the reply", length(calls) >= 5, length(calls))
      check("Pat has the reply and no line: a post counts as the answer", {told(space), mine(space, agent, message)} == {[], ["On it."]}, texts(space))
      note_pauses(agent, Enum.take(calls, -4))
    end)

    with_agent("Moe", :claude, "\"I'll read it\", a tool, then four cut answers", fn agent ->
      {space, message} = dm(pat, agent, "PLAN first,work,post")
      since = ms(message.inserted_at)
      Rig.Cloud.script(agent.id, [&if((Rig.Model.steps(&1, message.id) || 0) >= 2, do: thinking, else: :real_answer)])
      wait(90, fn -> told(space) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      got = {told(space), mine(space, agent, message)}
      check("one line, the cut-off one, and only the first post", got == {[{message.id, ran_out(agent.name)}], ["I'll read it."]}, got)
      check_line(agent, space, calls)
      note_pauses(agent, Enum.take(calls, -4))
    end)

    with_agent("Nia", :claude, "the same, and Robin writes while it is being cut", fn agent ->
      {:ok, robins} = Agent.start_link(fn -> nil end)
      {space_p, first} = dm(pat, agent, "PLAN first,work,post")
      since = ms(first.inserted_at)

      Rig.Cloud.script(agent.id, [
        fn body ->
          second = Agent.get(robins, & &1)

          cond do
            second && Rig.Model.steps(body, second) -> :real_answer
            (Rig.Model.steps(body, first.id) || 0) >= 2 -> {:after, 3_000, thinking}
            true -> :real_answer
          end
        end
      ])

      wait(90, fn -> mine(space_p, agent, first) != [] end)
      Process.sleep(3_000)
      {space_r, second} = dm(robin, agent, "Question from Robin")
      Agent.update(robins, fn _ -> second.id end)
      wait(90, fn -> told(space_p) != [] and mine(space_r, agent, second) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{first.id => "Pat", second.id => "Robin"}, [space_p, space_r])
      later = Enum.filter(calls, &(second.id in &1.ids))
      got = {told(space_p), mine(space_p, agent, first)}
      check("Pat: one line, the cut-off one, and only the first post", got == {[{first.id, ran_out(agent.name)}], ["I'll read it."]}, got)
      line = told_at(space_p)
      check("it came when Robin's turn began", line != nil and later != [] and (line - hd(later).at) in 0..2_000, line && later != [] && line - hd(later).at)
      check("Robin has the model's answer and no line", {told(space_r), mine(space_r, agent, second)} == {[], ["On it."]}, texts(space_r))
    end)

    with_agent("Gus", :claude, "five cut file writes, then a good answer", fn agent ->
      # After a sixth core ends the turn (case 13).
      Rig.Cloud.script(agent.id, List.duplicate({:cut_off, :write}, 5) ++ [:real_answer])
      {space, message, _watch, since} = ask(pat, agent)
      wait(120, fn -> mine(space, agent, message) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("it went on after each of the five", length(calls) >= 6, length(calls))
      check("Pat has the model's answer and no line", {told(space), mine(space, agent, message)} == {[], ["On it."]}, texts(space))
    end)

    # The limit of case 13: such a turn would have recovered, and ends all the same.
    with_agent("Ida", :claude, "eight cut file writes, then a good answer: core ends it after the sixth; then another message", fn agent ->
      {:ok, state} = Agent.start_link(fn -> %{made: 0, second?: false} end)

      script(agent, fn _ids, _call ->
        state = Agent.get_and_update(state, &{&1, %{&1 | made: &1.made + 1}})
        if state.second? or state.made >= 8, do: :real_answer, else: {:cut_off, :write}
      end)

      {space, message, watch, since} = ask(pat, agent)
      wait(120, fn -> lines(space) != [] or mine(space, agent, message) != [] end)
      Process.sleep(60_000)
      calls = agent |> timeline(since, %{message.id => "Pat"}, [space]) |> turn_calls()
      check("it ends after the sixth: #{length(calls)} calls", six?(agent, calls), length(calls))
      check("core ended it once", length(ended_by_core(agent, since)) == 1, ended_by_core(agent, since))
      check("Pat has exactly one line, and no answer", {told(space), mine(space, agent, message)} == {[{message.id, ran_out(agent.name)}], []}, texts(space))
      not_busy(space, watch)

      say()
      say("  the next message:")
      since = now()
      Agent.update(state, &%{&1 | second?: true})
      {:ok, _, second} = Platform.Chat.post_to_agent_dm(pat.id, agent.id, "Another question from Pat")
      wait(60, fn -> mine(space, agent, second) != [] end)
      Process.sleep(10_000)
      timeline(agent, since, %{message.id => "Pat, first", second.id => "Pat, second"}, [space])
      check("it is answered, and has no line", {Enum.count(told(space)), mine(space, agent, second)} == {1, ["On it."]}, texts(space))
    end)

    # The script waits for this line, and changes a setting for agents started from now on.
    say()
    say("the last check needs an early compaction")
    Process.sleep(5_000)

    with_agent("Lou", :claude, "a compaction between cut answers, itself cut once, then a good answer", fn agent ->
      {:ok, seen} = Agent.start_link(fn -> {0, 0} end)

      # The first cut answer reports a full context, which makes Claude Code
      # compact (the script has lowered its threshold).
      Rig.Cloud.script(agent.id, fn _ids, call ->
        Agent.get_and_update(seen, fn {turns, compactions} ->
          cond do
            not call.main? -> {:real_answer, {turns, compactions}}
            call.compaction? and compactions == 0 -> {{:cut_off, :text}, {turns, 1}}
            call.compaction? -> {:summary, {turns, compactions + 1}}
            turns == 0 -> {{:cut_off, :text, 190_000}, {1, compactions}}
            turns < 3 -> {{:cut_off, :text}, {turns + 1, compactions}}
            true -> {:real_answer, {turns + 1, compactions}}
          end
        end)
      end)

      {space, message, _watch, since} = ask(pat, agent)
      wait(120, fn -> mine(space, agent, message) != [] or lines(space) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      {turns, compactions} = Agent.get(seen, & &1)
      say("  requests of the turn: #{turns}; of the compaction: #{compactions}")
      check("it did compact, and that was cut too", compactions >= 2, compactions)
      check("4 answers without a tool call were cut", turns >= 4, turns)
      check("every request carried Pat's tag, the compaction's and those after it too", Enum.all?(calls, &(message.id in &1.ids)), Enum.map(calls, & &1.ids))
      check("Pat has the model's answer and no line", {told(space), mine(space, agent, message)} == {[], ["On it."]}, texts(space))
    end)

    longest = Enum.max(Process.get(:pauses, []), fn -> nil end)
    say()
    say("the longest pause after a cut answer without a tool call: #{longest} ms")
    check("it is nowhere near core's 10 s", longest != nil and longest < 2_500, longest)
  end

  # Core ends a turn after 6 cut answers in a row. The relay hands an answer on
  # before it reads it, so a request of the engine can overtake the count once.
  @row 6..7

  def pass("13") do
    say("Case 13. Real Claude Code, turns that core ends itself, core's real limits: #{limits()}.")
    begin()
    [pat, robin] = for name <- ["Pat", "Robin"], do: person(name)
    cut = {:after, 2_000, {:cut_off, :write}}

    with_agent("Ada", :claude, "file writes that are all cut; then a message that is answered; then one that is cut again", fn agent ->
      {:ok, second_id} = Agent.start_link(fn -> nil end)

      script(agent, fn ids, _call ->
        # The newest message decides.
        if Agent.get(second_id, & &1) == List.last(ids), do: :real_answer, else: cut
      end)

      {space, first, watch, since} = ask(pat, agent)
      wait(90, fn -> lines(space) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{first.id => "Pat"}, [space])
      pane(agent)
      check_row("Pat's turn", turn_calls(calls))
      check("core ended it once, and no call of that turn came after it, a minute later too", length(ended_by_core(agent, since)) == 1 and after_the_end(agent, since, calls) == [], {ended_by_core(agent, since), after_the_end(agent, since, calls)})
      check("at most one other request followed, the short suggestion", length(calls) - length(turn_calls(calls)) <= 1, Enum.map(calls, & &1.about.kind))
      check("exactly one line", told(space) == [{first.id, ran_out(agent.name)}], told(space))
      check("the agent posted nothing", mine(space, agent, first) == [], texts(space))
      not_busy(space, watch)

      say()
      say("  the next message:")
      since = now()
      {:ok, _, second} = Platform.Chat.post_to_agent_dm(pat.id, agent.id, "Another question from Pat")
      Agent.update(second_id, fn _ -> second.id end)
      wait(60, fn -> mine(space, agent, second) != [] end)
      Process.sleep(20_000)
      calls = timeline(agent, since, %{first.id => "Pat, first", second.id => "Pat, second"}, [space])
      check_next(calls, second)
      check("it is answered, and has no line", {Enum.count(told(space)), mine(space, agent, second)} == {1, ["On it."]}, texts(space))

      say()
      say("  and one more, whose writes are all cut again:")
      since = now()
      {_, third} = dm(pat, agent, "A third question from Pat")
      wait(90, fn -> length(lines(space)) == 2 end)
      Process.sleep(30_000)
      calls = timeline(agent, since, %{third.id => "Pat, third"}, [space])
      check_row("its turn", turn_calls(calls))
      check("one line of its own", told(space) == [{first.id, ran_out(agent.name)}, {third.id, ran_out(agent.name)}], told(space))
    end)

    with_agent("Bea", :claude, "file writes that are all cut, and Robin writes in the middle", fn agent ->
      script(agent, fn _ids, _call -> cut end)
      {space_p, first, watch_p, since} = ask(pat, agent)
      {:ok, space_r} = Platform.Chat.find_or_create_dm(robin.id, "agent", agent.id)
      watch_r = Rig.Watch.start(space_r)
      # Robin's message must come during the turn.
      wait(60, fn -> Enum.count(Rig.Cloud.log(agent.id), &(first.id in &1.ids)) >= 3 end)
      {_, second} = dm(robin, agent, "Question from Robin")
      wait(120, fn -> lines(space_p) != [] and lines(space_r) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{first.id => "Pat", second.id => "Robin"}, [space_p, space_r])
      {alone, both} = calls |> turn_calls() |> Enum.split_with(&(second.id not in &1.ids))
      say("  calls before Robin's message was in the turn: #{length(alone)}; with it: #{length(both)}")
      check("Robin's message joined Pat's turn", length(alone) in 3..6 and both != [] and Enum.all?(both, &(first.id in &1.ids)), {length(alone), length(both)})
      check_row("it starts the count again", both)
      check("core ended the turn once", length(ended_by_core(agent, since)) == 1, ended_by_core(agent, since))
      check("no call of that turn came after it", after_the_end(agent, since, calls) == [], after_the_end(agent, since, calls))
      check("exactly one line under Pat's message", told(space_p) == [{first.id, ran_out(agent.name)}], told(space_p))
      check("exactly one line under Robin's", told(space_r) == [{second.id, ran_out(agent.name)}], told(space_r))
      not_busy(space_p, watch_p)
      not_busy(space_r, watch_r)
    end)

    # {name, title, which cut writes report a full context, how the summaries of
    # that turn end}. Claude Code takes half a text for a summary; half a tool call
    # makes the compaction fail, and the turn goes on with the context still full. A full context makes Claude Code compact before its next
    # request (the script has lowered its threshold).
    say()
    say("what follows needs an early compaction")
    Process.sleep(5_000)

    for {name, title, full, summaries} <- [
          {"Cleo", "a compaction right after the sixth cut write, whose good summary loses Pat's tag", 6..6, [:summary_without_tag]},
          {"Dina", "a compaction after the fifth, whose summary is cut once, then good", 5..5, [{:cut_off, :text}, :summary]},
          {"Eve", "the compactions of the turn fail, so the next message's turn begins with one", 1..99, [{:cut_off, :write}]}
        ] do
      with_agent(name, :claude, title, fn agent ->
        {:ok, seen} = Agent.start_link(fn -> %{writes: 0, summaries: summaries, second?: false} end)
        full_cut = {:after, 2_000, {:cut_off, :write, 190_000}}

        script(agent, fn _ids, call ->
          Agent.get_and_update(seen, fn seen ->
            case {call.about.kind, seen} do
              {:compaction, %{second?: true}} -> {:summary, seen}
              {:compaction, %{summaries: [last]}} -> {last, seen}
              {:compaction, %{summaries: [first | rest]}} -> {first, %{seen | summaries: rest}}
              {_, %{second?: true}} -> {:real_answer, seen}
              {_, %{writes: n}} -> {if((n + 1) in full, do: full_cut, else: cut), %{seen | writes: n + 1}}
            end
          end)
        end)

        {space, first, watch, since} = ask(pat, agent)
        wait(120, fn -> lines(space) != [] end)
        Process.sleep(45_000)
        calls = timeline(agent, since, %{first.id => "Pat"}, [space])
        pane(agent)
        compactions = Enum.filter(calls, &(&1.about.kind == :compaction))
        writes = turn_calls(calls)
        cut_summaries = if name == "Eve", do: length(compactions), else: Enum.count(summaries, &is_tuple/1)
        check("it compacted in the middle of the turn, at the gateway like every compaction", compactions != [], Enum.map(calls, & &1.about.kind))
        check("the turn ended: #{length(writes)} cut writes, #{length(compactions)} compaction calls", length(writes) in max(6 - cut_summaries, 1)..8, length(writes))
        check("core ended it once", length(ended_by_core(agent, since)) == 1, ended_by_core(agent, since))
        check("no call of that turn came after it", after_the_end(agent, since, calls) == [], after_the_end(agent, since, calls))
        tagged = Enum.count(writes, &(first.id in &1.ids))
        say("  #{length(writes) - tagged} of the writes' calls had lost Pat's tag")
        check("exactly one line, also when the tag was lost", told(space) == [{first.id, ran_out(agent.name)}], told(space))
        not_busy(space, watch)

        say()
        say("  the next message:")
        since = now()
        Agent.update(seen, &%{&1 | second?: true})
        {:ok, _, second} = Platform.Chat.post_to_agent_dm(pat.id, agent.id, "Another question from Pat")
        wait(90, fn -> mine(space, agent, second) != [] end)
        Process.sleep(20_000)
        calls = timeline(agent, since, %{first.id => "Pat, first", second.id => "Pat, second"}, [space])
        pane(agent)

        if name == "Eve" do
          begins = List.first(calls)
          check("its turn begins with a compaction, which goes through", begins != nil and begins.about.kind == :compaction and ended_by_core(agent, since) == [], begins && begins.about)
          say("  that call carried #{if second.id in begins.ids, do: "the new message", else: "only the old one"}")
        else
          check_next(calls, second)
        end

        carries = Enum.filter(turn_calls(calls), &(second.id in &1.ids))
        check("the conversation survived: it holds the summary", carries != [] and Enum.all?(carries, & &1.about.summary?), Enum.map(carries, & &1.about.ending))
        check("and core's sentence was never taken for one", not Enum.any?(calls, & &1.about.stopped_text_from_user?), Enum.map(calls, & &1.about.ending))
        check("it is answered, and has no line", {Enum.count(told(space)), mine(space, agent, second)} == {1, ["On it."]}, texts(space))
      end)
    end

    with_agent("Rae", :claude, "Robin joins Pat's turn, then a compaction whose summary keeps only Robin's tag", fn agent ->
      {:ok, seen} = Agent.start_link(fn -> %{both: 0, second: nil} end)
      full_cut = {:after, 2_000, {:cut_off, :write, 190_000}}

      script(agent, fn ids, call ->
        Agent.get_and_update(seen, fn seen ->
          cond do
            call.about.kind == :compaction -> {:summary, seen}
            seen.second in ids -> {if(seen.both == 2, do: full_cut, else: cut), %{seen | both: seen.both + 1}}
            true -> {cut, seen}
          end
        end)
      end)

      {space_p, first, watch_p, since} = ask(pat, agent)
      {:ok, space_r} = Platform.Chat.find_or_create_dm(robin.id, "agent", agent.id)
      watch_r = Rig.Watch.start(space_r)
      wait(60, fn -> Enum.count(Rig.Cloud.log(agent.id), &(first.id in &1.ids)) >= 2 end)
      {_, second} = dm(robin, agent, "Question from Robin")
      Agent.update(seen, &%{&1 | second: second.id})
      wait(120, fn -> lines(space_r) != [] end)
      # Past the 45 s after which a waiting person reads that the agent is busy.
      Process.sleep(60_000)
      calls = timeline(agent, since, %{first.id => "Pat", second.id => "Robin"}, [space_p, space_r])
      check("after the compaction only Robin's tag is left", Enum.any?(turn_calls(calls), &(&1.ids == [second.id])), Enum.map(calls, & &1.ids))
      check("core ended it once", length(ended_by_core(agent, since)) == 1, ended_by_core(agent, since))
      check("exactly one line under Pat's message", told(space_p) == [{first.id, ran_out(agent.name)}], told(space_p))
      check("exactly one line under Robin's", told(space_r) == [{second.id, ran_out(agent.name)}], told(space_r))
      not_busy(space_p, watch_p)
      not_busy(space_r, watch_r)
    end)

    with_agent("Fay", :claude, "a sub-agent whose file writes are all cut", fn agent ->
      {:ok, started} = Agent.start_link(fn -> false end)

      script(agent, fn _ids, call ->
        cond do
          call.about.kind == :helper -> cut
          not Agent.get_and_update(started, &{&1, true}) -> :helper
          # The sub-agent may run in the background. Pat gets the answer once it is over.
          call.holds_stopped? -> :real_answer
          true -> {:say, "I wait for it."}
        end
      end)

      {space, message, _watch, since} = ask(pat, agent)
      wait(120, fn -> mine(space, agent, message) != [] or lines(space) != [] end)
      Process.sleep(60_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check_row("the sub-agent", Enum.filter(calls, &(&1.about.kind == :helper)))
      ended = ended_by_core(agent, since)
      check("core ended the sub-agent once, and nothing else", match?([%{thread: thread}] when is_binary(thread), ended), ended)
      after_it = for %{over: over} <- ended, call <- calls, call.at >= over, call.holds_stopped?, do: call.at - over
      check("the main agent got the sub-agent's last words, core's, and went on", after_it != [], after_it)
      check("it answered; nobody has a line", {told(space), mine(space, agent, message)} == {[], ["On it."]}, texts(space))
    end)

    thinking = {:after, 1_000, {:cut_off, :thinking}}

    # Where this limit meets the silence rule of case 11, from both sides.
    for {name, title, first, then, ends} <- [
          {"Gus", "three cut thinking answers, then cut file writes: the limit ends it", {3, thinking}, cut, :core},
          {"Hal", "five cut file writes, then cut thinking answers: Claude Code gives up", {5, cut}, thinking, :silence}
        ] do
      with_agent(name, :claude, title, fn agent ->
        {count, mode} = first
        {:ok, made} = Agent.start_link(fn -> 0 end)
        script(agent, fn _ids, _call -> if Agent.get_and_update(made, &{&1, &1 + 1}) < count, do: mode, else: then end)
        {space, message, watch, since} = ask(pat, agent)
        wait(120, fn -> lines(space) != [] end)
        Process.sleep(60_000)
        calls = timeline(agent, since, %{message.id => "Pat"}, [space])
        ended = length(ended_by_core(agent, since))

        if ends == :core do
          check_row("the turn", turn_calls(calls))
          check("core ended it once", ended == 1, ended)
        else
          check("9 calls, and core did not end it", {length(turn_calls(calls)), ended} == {9, 0}, {length(turn_calls(calls)), ended})
          check_line(agent, space, turn_calls(calls))
        end

        check("exactly one line, a minute later too", told(space) == [{message.id, ran_out(agent.name)}], told(space))
        not_busy(space, watch)
      end)
    end

    with_agent("Ivy", :claude, "a cut file write and a good tool call in turn: 20 for one message", fn agent ->
      {:ok, made} = Agent.start_link(fn -> 0 end)

      script(agent, fn _ids, _call ->
        if rem(Agent.get_and_update(made, &{&1, &1 + 1}), 2) == 0, do: {:after, 2_000, {:cut_off, :write}}, else: {:after, 500, :tool}
      end)

      {space, message, watch, since} = ask(pat, agent)
      wait(180, fn -> lines(space) != [] end)
      Process.sleep(30_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("39 calls, 20 of them cut (one or two more if a request overtook the count)", length(turn_calls(calls)) in 39..41, length(turn_calls(calls)))
      check("core ended it once", length(ended_by_core(agent, since)) == 1, ended_by_core(agent, since))
      check("exactly one line", told(space) == [{message.id, ran_out(agent.name)}], told(space))
      not_busy(space, watch)
    end)

    # As in case 11: this limit changes nothing there.
    with_agent("Jon", :claude, "four cut thinking answers", fn agent ->
      script(agent, fn _ids, _call -> {:cut_off, :thinking} end)
      {space, message, watch, since} = ask(pat, agent)
      wait(60, fn -> lines(space) != [] end)
      Process.sleep(30_000)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("4 calls, and core did not end it", {length(calls), ended_by_core(agent, since)} == {4, []}, {length(calls), ended_by_core(agent, since)})
      check("one line", told(space) == [{message.id, ran_out(agent.name)}], told(space))
      check_line(agent, space, calls)
      not_busy(space, watch)
    end)

    with_agent("Kim", :claude, "three cut thinking answers and then a good one", fn agent ->
      {:ok, made} = Agent.start_link(fn -> 0 end)
      script(agent, fn _ids, _call -> if Agent.get_and_update(made, &{&1, &1 + 1}) < 3, do: {:cut_off, :thinking}, else: :real_answer end)
      {space, message, _watch, since} = ask(pat, agent)
      wait(60, fn -> mine(space, agent, message) != [] end)
      Process.sleep(30_000)
      timeline(agent, since, %{message.id => "Pat"}, [space])
      check("Pat has the model's answer and no line", {told(space), mine(space, agent, message)} == {[], ["On it."]}, texts(space))
    end)
  end

  def pass("16") do
    say("Case 16. Real Codex, answers that are cut at the output limit.")
    begin()
    pat = person("Pat")
    cut = "max_output_tokens"

    for {name, what, items, kept} <- [
          {"Ada", "in its thinking", [:thinking], []},
          {"Bea", "in a text", [:thinking, {:half_text, "Half a sentence that is"}], ["Half a sentence that is"]},
          {"Cleo", "in a tool call", [:thinking, {:half_run, "echo ran >> half"}], []}
        ] do
      with_agent(name, :codex, "cut #{what}; then another message", fn agent ->
        {space, message, watch, since} = cut_turn(pat, agent, {:codex, items, cut})
        calls = timeline(agent, since, %{message.id => "Pat"}, [space])
        check("one paid call, not six", length(calls) == 1, length(calls))
        check_codex_line(space, agent, message)
        not_busy(space, watch)

        cut_calls = calls
        {second, calls} = codex_next(pat, agent, space)
        check_starts(cut_calls ++ calls)
        check("the next message is answered, in one call and its reply's", mine(space, agent, second) == ["On it."] and length(calls) == 2, {mine(space, agent, second), length(calls)})
        check("no second line", length(lines(space)) == 1, texts(space))
        said = calls |> hd() |> said()
        say("  what the agent had said, in that request: #{inspect(said)}")
        check("the written text is still there, then core's note", Enum.slice(said, -(length(kept) + 1)..-1//1) |> Enum.map(&String.slice(&1, 0, 23)) == Enum.map(kept ++ ["My last answer was cut off"], &String.slice(&1, 0, 23)), said)
        lost = lost_reasoning(hd(calls).input)
        check("no reasoning in it has lost its item", lost == 0, lost)
        check("nor is there half a tool call", not Enum.any?(hd(calls).input, &(&1["type"] == "function_call" and &1["name"] == "exec_command")), hd(calls).input |> Enum.map(& &1["type"]))
        if name == "Cleo", do: check("and it never ran", effect(pat, agent, space, "half") == "0", effect(pat, agent, space, "half"))
      end)
    end

    with_agent("Dina", :codex, "two tool calls in one answer: the first whole, the second cut", fn agent ->
      # Codex's own second try would get the same answer again, six in all.
      {:ok, made} = Agent.start_link(fn -> 0 end)
      both = {:codex, [:thinking, {:run, "echo ran >> whole"}, :thinking, {:half_run, "echo ran >> half"}], cut}

      script = fn _ids, call ->
        n = Agent.get_and_update(made, &{&1, &1 + 1})
        if n < 6 and not went_on?(call), do: both, else: :real_answer
      end

      {space, message, _watch, since} = cut_turn(pat, agent, script)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check_starts(calls)
      check("Codex went on after the whole call, and answered: 3 calls", length(calls) == 3, length(calls))
      check("Pat has the answer and no line", {told(space), mine(space, agent, message)} == {[], ["On it."]}, texts(space))
      outputs = calls |> List.last() |> Map.get(:input) |> Enum.count(&(&1["type"] == "function_call_output"))
      check("the last call holds two results: of the whole call and of the reply", outputs == 2, outputs)
      lost = calls |> List.last() |> Map.get(:input) |> lost_reasoning()
      check("no reasoning in it has lost its item", lost == 0, lost)
      whole = effect(pat, agent, space, "whole")
      check("BY ITS EFFECT the whole tool call ran exactly once", whole == "1", whole)
      half = effect(pat, agent, space, "half")
      check("and the half one never", half == "0", half)
    end)

    with_agent("Eve", :codex, "a whole tool call in every cut answer: core ends that turn", fn agent ->
      both = {:codex, [{:run, "echo ran >> whole"}], cut}
      {space, message, watch, since} = cut_turn(pat, agent, both)
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("6 paid calls, each after new work", length(calls) == 6, length(calls))
      check("core ended it once", length(ended_by_core(agent, since)) == 1, ended_by_core(agent, since))
      check_codex_line(space, agent, message)
      not_busy(space, watch)
      whole = effect(pat, agent, space, "whole")
      check("6 answers, 6 lines written", whole == "6", whole)
    end)

    with_agent("Fay", :codex, "a content filter: as before, core changes nothing", fn agent ->
      {space, message, _watch, since} = cut_turn(pat, agent, {:codex, [:thinking], "content_filter"})
      calls = timeline(agent, since, %{message.id => "Pat"}, [space])
      check("Codex decides how often it asks", length(calls) > 1, length(calls))
      check("no line from core, and the bridge's", {told(space), mine(space, agent, message)} == {[], [Rig.Engine.bridge()]}, texts(space))
    end)
  end

  # One message whose calls get `script`, and what follows for a while after its end.
  defp cut_turn(person, agent, script) do
    Rig.Cloud.script(agent.id, if(is_function(script), do: script, else: [script]))
    {space, message, watch, since} = ask(person, agent)
    wait(120, fn -> lines(space) != [] or mine(space, agent, message) != [] end)
    # Past the 45 s after which a waiting person reads that the agent is busy.
    Process.sleep(60_000)
    {space, message, watch, since}
  end

  defp check_codex_line(space, agent, message) do
    check("exactly one line", told(space) == [{message.id, ran_out(agent.name)}], told(space))
    check("the agent posted nothing, nor did its bridge", mine(space, agent, message) == [], texts(space))
  end

  defp codex_next(person, agent, space) do
    Rig.Cloud.script(agent.id, [:real_answer])
    since = now()
    {_, message} = dm(person, agent, "Another question from #{person.name}")
    wait(60, fn -> mine(space, agent, message) != [] end)
    Process.sleep(8_000)
    {message, timeline(agent, since, %{message.id => "#{person.name}, second"}, [space])}
  end

  # How many lines a tool wrote into `file`: the agent is told to count them, and its
  # next request brings the answer.
  defp effect(person, agent, space, file) do
    count = {:codex, [{:run, "echo COUNT-#{file}=$(cat #{file} 2>/dev/null | wc -l | tr -d ' ')"}], :whole}
    Rig.Cloud.script(agent.id, [count, :real_answer])
    {_, message} = dm(person, agent, "How often?")
    wait(60, fn -> mine(space, agent, message) != [] end)
    Process.sleep(8_000)
    last = agent.id |> Rig.Cloud.log() |> List.last()

    case Regex.scan(~r/COUNT-#{file}=(\d+)/, Jason.encode!(for(%{"output" => output} <- last.input, do: output))) do
      [] -> "not counted"
      found -> found |> List.last() |> List.last()
    end
  end

  defp said(call) do
    for %{"role" => "assistant", "content" => [%{"text" => text} | _]} <- call.input, do: text
  end

  # Else the provider's cache is lost, and all of the conversation is paid again.
  defp check_starts(calls) do
    alike? = for [before, now] <- Enum.chunk_every(calls, 2, 1, :discard), do: List.starts_with?(now.input, before.input)
    check("each request begins with all of the one before it (#{length(calls)} requests)", alike? != [] and Enum.all?(alike?), alike?)
  end

  defp went_on?(call), do: Enum.any?(said(call), &(&1 =~ codex_went_on()))

  # Reasoning with nothing of the same answer after it.
  defp lost_reasoning(input) do
    input
    |> Enum.chunk_every(2, 1)
    |> Enum.count(fn
      [%{"type" => "reasoning"}, %{"role" => "assistant", "content" => [%{"text" => text} | _]}] -> text =~ codex_stopped() or text =~ codex_went_on()
      [%{"type" => "reasoning"}, %{"type" => type}] when type in ["function_call", "custom_tool_call", "reasoning"] -> false
      [%{"type" => "reasoning"} | _] -> true
      _ -> false
    end)
  end

  # The agent's main calls get what `fun` says of the ids and the call. What Claude
  # Code asks besides, a title or a suggestion after a turn, gets a plain answer.
  defp script(agent, fun) do
    Rig.Cloud.script(agent.id, fn ids, call ->
      if call.main? and call.about.kind != :suggestion, do: fun.(ids, call), else: {:say, "Thanks"}
    end)
  end

  # Exactly 6 calls. A seventh only when it began before core was done with the sixth.
  defp six?(_agent, calls) when length(calls) == 6, do: true
  defp six?(agent, [_, _, _, _, _, sixth, seventh]), do: seventh.at <= over(agent, sixth)
  defp six?(_agent, _calls), do: false

  defp turn_calls(calls), do: Enum.filter(calls, &(&1.about.kind == :turn))

  defp check_row(what, calls),
    do: check("#{what}: 6 gateway calls (7 if one overtook the count): #{length(calls)}", length(calls) in @row, length(calls))

  # Calls of the same turn, after core ended it.
  defp after_the_end(agent, since, calls) do
    case ended_by_core(agent, since) do
      [] -> []
      ended -> for call <- calls, call.at > List.last(ended).over, call.about.kind != :suggestion, do: {call.at - since, call.about.kind}
    end
  end

  # The first request of the message after a turn that core ended.
  defp check_next(calls, message) do
    first = calls |> turn_calls() |> Enum.find(&(message.id in &1.ids))
    say("  the end of the conversation in its first request:")
    for {role, text} <- (first && first.about.ending) || [], do: say("    #{role}: #{inspect(text)}")
    check("the agent's last words in it are core's sentence", first != nil and first.about.last_said == Rig.stopped(), first && first.about.last_said)
    check("it ends with the new message, not with a tool's result: nothing was sent again", first != nil and not first.about.in_loop? and first == List.first(turn_calls(calls)), first && first.about.ending)
  end

  # The line's time, from the end of the last answer.
  defp check_line(agent, space, calls) do
    late = with line when is_integer(line) <- told_at(space), do: line - over(agent, List.last(calls))
    if late, do: say("  the line came #{secs(late)} after the last answer")
    check("10 to 15 s after the last answer", late != nil and late in @after_cut, late)
  end

  defp not_busy(space, watch) do
    line = told_at(space)
    busy = busy_after(watch, line || 0)
    check("nobody was told that it is busy after the line", busy == [], busy)
  end

  # From the end of each cut answer to the next request, also when that is a
  # held message's.
  defp note_pauses(agent, calls, later \\ []) do
    pauses =
      for [call, next] <- Enum.chunk_every(calls ++ Enum.take(later, 1), 2, 1, :discard),
          do: next.at - over(agent, call)

    say("  pauses after a cut answer (ms): #{inspect(pauses)}")
    Process.put(:pauses, Process.get(:pauses, []) ++ pauses)
  end

  # When core's relay was done with the request.
  defp over(agent, call) do
    case row(agent, call) do
      nil -> call.at
      row -> row.over
    end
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

    say("  not covered: core's own 413 and 400 on the Claude route. Their line comes with the change after #538.")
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
    only = "E2E_ONLY" |> System.get_env("") |> String.split(",", trim: true)
    if only == [] or name in only, do: run_agent(name, engine, title, fun)
  end

  defp run_agent(name, engine, title, fun) do
    say()
    say("-- #{name} (#{engine}): #{title}")
    owner = person("Olive")
    model = if engine == :codex, do: "stub-gpt", else: "claude-sonnet-5-5"
    # Slugs are unique across the cases of one run; the name is what people read.
    unique = "#{name} #{System.os_time(:millisecond)}"
    {:ok, row, _} = NativeAgents.create(owner.id, %{name: unique, usage: :metered, model: model})
    row = row |> Platform.Agents.Agent.changeset(%{name: name}) |> Platform.Repo.update!()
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
    calls = for call <- Rig.Cloud.log(agent.id), call.at >= since, do: call

    requests =
      for call <- calls do
        row = row(agent, call)
        who = for {id, name} <- names, id in call.ids, do: name
        kind = if call.main?, do: "main call", else: "side request, no tools"
        kind = if call.main? and call.compaction?, do: "compaction", else: kind
        kind = if call.main?, do: %{suggestion: "suggestion of a next question", helper: "a sub-agent's call"}[call.about.kind] || kind, else: kind
        got = if row, do: "#{row.status}#{if row.should_retry == "false", do: ", told to stop"}", else: "?"
        {call.at, "#{kind}, carries #{inspect(Enum.sort(who))}: #{got}"}
      end

    posts =
      for space <- spaces, m <- messages(space), ms(m.inserted_at) >= since, m.author_agent_id == agent.id or m.content_type == "system" do
        {ms(m.inserted_at), "#{if m.content_type == "system", do: "LINE", else: "#{agent.name} posts"}: #{inspect(m.content)}"}
      end

    ended =
      for row <- ended_by_core(agent, since),
          do: {row.at, "#{if row.thread, do: "a sub-agent's", else: "main"} call: core ended the turn itself with a #{row.status}, no gateway call"}

    for {at, what} <- Enum.sort(requests ++ ended ++ posts), do: say("  +#{secs(at - since)}  #{what}")
    Enum.filter(calls, & &1.main?)
  end

  # The relay's own record of `call`, which the gateway logged.
  defp row(agent, call) do
    agent.id
    |> Rig.Relay.rows()
    |> Enum.filter(&(&1.at <= call.at and call.at <= &1.over))
    |> Enum.max_by(& &1.at, fn -> nil end)
  end

  # Requests that core answered itself: the relay had them, the gateway did not.
  defp ended_by_core(agent, since) do
    calls = Rig.Cloud.log(agent.id)

    for row <- Rig.Relay.rows(agent.id),
        row.at >= since and String.ends_with?(row.path, ["/v1/messages", "/v1/responses"]) and is_integer(row.status),
        # Codex first asks for a WebSocket.
        row.status != 404,
        not Enum.any?(calls, &(row.at <= &1.at and &1.at <= row.over)),
        do: row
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
        path: conn.request_path,
        thread: List.first(Plug.Conn.get_req_header(conn, "x-claude-code-agent-id")),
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
