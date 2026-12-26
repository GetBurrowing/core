defmodule PlatformWeb.AgentLlmRelayCodexCutTest do
  @moduledoc """
  A Codex answer that was cut at the output limit, on core's LLM relay (task
  01a2ad97-697c): what Codex gets, who reads the line, and what the next request
  may do. The stream's own rules are in `Platform.Hosting.CodexAnswerTest`.

  Mutants these name:

    * change a compaction's answer too -> "only a turn's answer" goes red;
    * don't tell anyone -> "one call, one line" goes red;
    * tell for a sub-agent -> "own work and a sub-agent" goes red;
    * don't count an answer with a whole call -> "a whole call in each" goes red;
    * one count per agent -> "each space has its own count" goes red;
    * send the lost reasoning on -> "the next message" goes red;
    * tap what Codex gets instead of what came -> "charged" goes red;
    * remember which reasoning was lost, instead of reading the request -> "byte for
      byte" goes red;
    * say "couldn't finish replying" -> "begun and then cut off" goes red;
    * go by the newest request's word, or tell everybody the thread knows, or forget
      the next turn's row -> "cut off while a second person writes" goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import Platform.AgentGuardFixtures
  import Platform.AgentUsageFixtures
  import Platform.WaitingMessageFixtures

  alias Platform.Chat
  alias Platform.Chat.ReplyFailure.{Dedupe, FailedCalls}
  alias Platform.Hosting.{AgentGuard, UsageNotices}
  alias Platform.Hosting.AgentUsage.RelayKey

  @relay PlatformWeb.AgentLlmRelayController
  @path "/api/agents/llm/openai/v1/responses"
  @line "Gpt ran out of room before finishing an answer. Try asking for one part at a time."
  @stopped "so I stopped here."

  @call %{
    type: "function_call",
    call_id: "c1",
    name: "exec_command",
    arguments: ~s({"cmd":"true"}),
    status: "completed"
  }
  @half %{@call | arguments: ~s({"cmd":"tr), status: "incomplete"}
  @reasoning %{type: "reasoning", encrypted_content: "x"}

  setup do
    guard = Application.get_env(:platform, AgentGuard)

    on_exit(fn ->
      if guard,
        do: Application.put_env(:platform, AgentGuard, guard),
        else: Application.delete_env(:platform, AgentGuard)

      FailedCalls.reset()
      UsageNotices.reset_throttle()
      Dedupe.reset()
    end)

    guard!(max_requests_per_min: 10_000, max_millicredits: 1_000_000_000)
    UsageNotices.reset_throttle()
    Dedupe.reset()
    link_codex!()
    {agent, _runtime} = metered_codex_agent!(user!("owner"), "Gpt")
    {:ok, key, agent} = RelayKey.mint(agent)
    on_exit(fn -> AgentGuard.clear(agent.id) end)
    %{agent: agent, key: key}
  end

  defp event(type, data),
    do: "event: #{type}\ndata: #{Jason.encode!(Map.put(data, :type, type))}\n\n"

  defp stream(items, ending) do
    usage = %{input_tokens: 10_000, output_tokens: 2_000, total_tokens: 12_000}

    last =
      case ending do
        :whole ->
          event("response.completed", %{response: %{id: "r", usage: usage}})

        reason ->
          event("response.incomplete", %{
            response: %{id: "r", usage: usage, incomplete_details: %{reason: reason}}
          })
      end

    event("response.created", %{response: %{id: "r"}}) <>
      Enum.map_join(items, &event("response.output_item.done", %{item: &1})) <> last
  end

  defp cut(items), do: stream(items, "max_output_tokens")

  defp gateway_answers(body) do
    test_pid = self()

    Req.Test.stub(@relay, fn conn ->
      {:ok, sent, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:gateway_call, Jason.decode!(sent)})
      send(test_pid, {:gateway_bytes, sent})

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
      |> Plug.Conn.send_resp(200, body)
    end)
  end

  defp gateway_calls(calls \\ []) do
    receive do
      {:gateway_call, body} -> gateway_calls([body | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end

  # What Codex 0.162.0 sends. `opts`: `:kind`, `:thread`, `:parent`, and `:after`, the
  # items after the messages.
  defp ask(key, messages, opts \\ []) do
    turns =
      for m <- messages,
          do: %{
            type: "message",
            role: "user",
            content: [%{type: "input_text", text: channel_tag(m)}]
          }

    metadata = Jason.encode!(%{request_kind: opts[:kind] || "turn", thread_id: "t"})

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> key)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("thread-id", opts[:thread] || "t1")

    conn =
      if opts[:kind] == :none,
        do: conn,
        else: put_req_header(conn, "x-codex-turn-metadata", metadata)

    conn =
      if opts[:parent], do: put_req_header(conn, "x-codex-parent-thread-id", "t0"), else: conn

    input = turns ++ (opts[:after] || [])
    post(conn, @path, Jason.encode!(%{model: "x", stream: true, input: input}))
  end

  defp output, do: [@call, %{type: "function_call_output", call_id: "c1", output: "ok"}]

  test "one call, one line: cut in the thinking, in text, in a tool call", %{
    agent: agent,
    key: key
  } do
    for items <- [
          [],
          [@reasoning],
          [
            @reasoning,
            %{type: "message", role: "assistant", content: [%{type: "output_text", text: "Half"}]}
          ],
          [@reasoning, @half]
        ] do
      gateway_answers(cut(items))
      {space, message} = waiting_message!(agent, :mention)
      conn = ask(key, [message])

      assert conn.status == 200
      assert conn.resp_body =~ @stopped
      assert conn.resp_body =~ "event: response.completed\n"
      refute conn.resp_body =~ "response.incomplete"
      refute conn.resp_body =~ ~s("function_call")
      assert length(gateway_calls()) == 1

      assert [notice] = notices(space)
      assert notice.content == @line
      assert %{"cause" => "answer_cut_off", "message_id" => id} = notice.metadata
      assert id == message.id
      texts = for %{content: content} <- Chat.list_messages(space.id, limit: 100), do: content
      refute Enum.any?(texts, &(&1 =~ @stopped))
    end
  end

  test "it is charged for what it used, once", %{agent: agent, key: key} do
    [whole, cut] =
      for body <- [stream([], :whole), cut([@reasoning])] do
        AgentGuard.clear(agent.id)
        gateway_answers(body)
        ask(key, [])
        AgentGuard.window_spend(agent.id)
      end

    assert whole > 0
    assert cut == whole
  end

  test "every other reason goes through unchanged, and nobody is told", %{agent: agent, key: key} do
    for reason <- ["content_filter", "something_new"] do
      body = stream([@half], reason)
      gateway_answers(body)
      {space, message} = waiting_message!(agent, :mention)
      assert ask(key, [message]).resp_body == body
      assert told(space) == []
    end
  end

  test "only a turn's answer is changed: not a compaction's, nor a call that doesn't say", %{
    agent: agent,
    key: key
  } do
    body = cut([@reasoning])
    gateway_answers(body)
    {space, message} = waiting_message!(agent, :mention)

    for kind <- ["compaction", "prewarm", "memory", :none],
        do: assert(ask(key, [message], kind: kind).resp_body == body)

    assert told(space) == []
    # Control.
    refute ask(key, [message]).resp_body == body
    assert told(space) == [message.id]
  end

  test "two people in one turn, one of them lost in a compaction: a line under each", %{
    agent: agent,
    key: key
  } do
    {first_space, first} = waiting_message!(agent, :mention)
    {second_space, second} = waiting_message!(agent, :mention)
    gateway_answers(stream([@call], :whole))
    ask(key, [first, second])
    gateway_answers(cut([]))
    ask(key, [second], after: output())
    assert {told(first_space), told(second_space)} == {[first.id], [second.id]}
  end

  # The model was given the message, and the agent has posted a first word.
  defp first_word!(agent, key) do
    {space, message} = waiting_message!(agent, :mention)
    gateway_answers(stream([], :whole))
    ask(key, [message])
    post!(space, seat!(space, agent), "I'll read it")

    reply = %{
      @call
      | name: "mcp__burrow_channel__burrow_reply",
        arguments: Jason.encode!(%{space_id: space.id})
    }

    {space, message, [reply, List.last(output())]}
  end

  test "begun and then cut off: only the line that it ran out of room", %{agent: agent, key: key} do
    {space, message, replied} = first_word!(agent, key)
    gateway_answers(cut([@reasoning]))
    ask(key, [message], after: replied ++ output())
    assert [%{content: @line} = notice] = notices(space)
    refute Map.has_key?(notice.metadata, "unfinished")

    # The post was the last thing it did: a reply.
    {space, message, replied} = first_word!(agent, key)
    gateway_answers(cut([@reasoning]))
    ask(key, [message], after: replied)
    assert told(space) == []
  end

  # The second request begins and ends while the first answer still comes: Codex has
  # given that turn up, and the relay reads its answer to the end.
  test "cut off while a second person writes: the first reads the line, the second nothing", %{
    agent: agent,
    key: key
  } do
    half = %{type: "message", role: "assistant", content: [%{type: "output_text", text: "Half"}]}

    for begun? <- [true, false], between <- [[], [half]] do
      {space, first, before} =
        if begun?,
          do: first_word!(agent, key),
          else: Tuple.insert_at(waiting_message!(agent, :mention), 2, [])

      history = before ++ output()
      {second_space, second} = waiting_message!(agent, :mention)
      second_asks = &ask(key, [first], after: history ++ between ++ [tagged(second)] ++ &1)
      whole = stream([@call], :whole)

      Req.Test.stub(@relay, fn conn ->
        {:ok, sent, conn} = Plug.Conn.read_body(conn)
        second? = sent =~ second.id
        unless second?, do: assert(second_asks.([]).resp_body == whole)

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
        |> Plug.Conn.send_resp(200, if(second?, do: whole, else: cut([@reasoning])))
      end)

      assert ask(key, [first], after: history).resp_body =~ @stopped
      assert [%{content: @line}] = notices(space), inspect({begun?, between})
      assert told(second_space) == [], inspect({begun?, between})

      # The second one's turn is still known: when a compaction then drops the tag and
      # the answer is cut, that person reads the line.
      gateway_answers(cut([@reasoning]))
      ask(key, [], after: output())
      assert told(second_space) == [second.id]
      assert told(space) == [first.id]
    end
  end

  test "own work and a sub-agent: ended, and nobody reads a line", %{agent: agent, key: key} do
    gateway_answers(cut([]))
    {space, message} = waiting_message!(agent, :mention)
    assert ask(key, []).resp_body =~ @stopped
    assert ask(key, [message], thread: "t2", parent: true).resp_body =~ @stopped
    assert told(space) == []
  end

  test "a whole call in each cut answer: Codex goes on, and the seventh is ended by core", %{
    agent: agent,
    key: key
  } do
    gateway_answers(cut([@call, @half]))
    {space, message} = waiting_message!(agent, :mention)

    for n <- 1..6 do
      conn = ask(key, [message], after: if(n == 1, do: [], else: output()))
      assert conn.resp_body =~ "The rest of this answer was cut off"
      refute conn.resp_body =~ @stopped
      assert told(space) == []
    end

    assert length(gateway_calls()) == 6
    conn = ask(key, [message], after: output())
    assert conn.status == 200
    assert conn.resp_body =~ @stopped
    assert conn.resp_body =~ ~s("total_tokens":0)
    assert gateway_calls() == []
    assert told(space) == [message.id]
    assert [%{content: @line}] = notices(space)

    # A new message starts again.
    {space, message} = waiting_message!(agent, :mention)
    refute ask(key, [message]).resp_body =~ @stopped
    assert told(space) == []
  end

  test "good tool calls between them start the row again", %{agent: agent, key: key} do
    {space, message} = waiting_message!(agent, :mention)

    for _ <- 1..3 do
      gateway_answers(cut([@call]))
      for _ <- 1..5, do: refute(ask(key, [message], after: output()).resp_body =~ @stopped)
      gateway_answers(stream([@call], :whole))
      ask(key, [message], after: output())
    end

    assert told(space) == []
  end

  test "each space has its own count", %{agent: agent, key: key} do
    gateway_answers(cut([@call]))
    {_space, message} = waiting_message!(agent, :mention)

    for thread <- ["t1", "t2"], _ <- 1..5 do
      conn = ask(key, [message], thread: thread, after: output())
      refute conn.resp_body =~ @stopped
    end
  end

  test "the next message goes through, without the reasoning that lost its item", %{
    agent: agent,
    key: key
  } do
    gateway_answers(cut([@reasoning, @half]))
    {_space, first} = waiting_message!(agent, :mention)
    conn = ask(key, [first])

    kept = kept(conn)
    assert ["reasoning", "message"] = Enum.map(kept, & &1["type"])
    gateway_answers(stream([], :whole))
    _ = gateway_calls()
    {space, second} = waiting_message!(agent, :mention)
    assert ask(key, [first], after: kept ++ [tagged(second)]).status == 200
    assert [%{"input" => input}] = gateway_calls()
    assert Enum.map(input, & &1["role"]) == ["user", "assistant", "user"]
    assert told(space) == []
  end

  test "the start of the conversation stays the same, byte for byte, over a restart of core", %{
    agent: agent,
    key: key
  } do
    fine = %{type: "message", role: "assistant", content: [%{type: "output_text", text: "Fine."}]}

    # Cut at once, and after a whole call whose result comes last.
    for {items, result} <- [
          {[@reasoning, @half], []},
          {[@reasoning], []},
          {[@reasoning, @call, @reasoning, @half], [List.last(output())]}
        ] do
      gateway_answers(cut(items))
      {_space, first} = waiting_message!(agent, :mention)
      kept = kept(ask(key, [first]))
      gateway_answers(stream([], :whole))
      [second, third] = for _ <- 1..2, do: agent |> waiting_message!(:mention) |> elem(1)
      history = kept ++ result ++ [tagged(second)]
      ask(key, [first], after: history)
      restart!()
      history = history ++ [fine, tagged(third)]
      ask(key, [first], after: history)
      restart!()
      ask(key, [first], after: history ++ [fine])

      sent = for body <- gateway_bytes(), do: conversation(body)
      assert length(sent) == 4

      for [before, now] <- Enum.chunk_every(sent, 2, 1, :discard) do
        assert byte_size(now) > byte_size(before)
        assert binary_part(now, 0, byte_size(before)) == before
      end

      # Never in, so it can't be gone the next time.
      whole = Enum.count(items, &(&1 == @call))
      for body <- sent, do: assert(length(String.split(body, ~s("reasoning"))) - 1 <= whole)
    end
  end

  test "a freshly started VM sends the same bytes, also of a tool with many parameters" do
    properties = Map.new(1..60, &{"parameter_#{&1}", %{type: "string", description: "No. #{&1}"}})
    tool = %{type: "function", name: "big", parameters: %{type: "object", properties: properties}}
    note = %{type: "message", role: "assistant", content: [%{type: "output_text", text: note()}]}
    raw = Jason.encode!(%{model: "x", stream: true, tools: [tool], input: [@reasoning, note]})
    here = Platform.Hosting.CodexAnswer.request(Jason.decode!(raw), "gpt")

    for _ <- 1..2 do
      paths = Enum.flat_map(:code.get_path(), &[~c"-pa", &1])
      {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io, args: paths})
      body = :peer.call(peer, Jason, :decode!, [raw])
      assert :peer.call(peer, Platform.Hosting.CodexAnswer, :request, [body, "gpt"]) == here
      :peer.stop(peer)
    end
  end

  test "an intended repeat runs again: the same call in two whole answers", %{
    agent: agent,
    key: key
  } do
    {space, message} = waiting_message!(agent, :mention)
    body = stream([@reasoning, @call], :whole)
    gateway_answers(body)

    for last <- [[], output(), output() ++ output()],
        do: assert(ask(key, [message], after: last).resp_body == body)

    assert told(space) == []
  end

  defp note do
    "My last answer was cut off at the output limit, so I stopped here. " <>
      "I will not send the same long call again. " <>
      "Long content goes in several smaller parts, one call each."
  end

  # What a restart of core loses, of all this route knows.
  defp restart! do
    for name <- [Platform.Hosting.CutAnswerLimit, FailedCalls] do
      :ok = Supervisor.terminate_child(Platform.Supervisor, name)
      {:ok, _pid} = Supervisor.restart_child(Platform.Supervisor, name)
    end
  end

  defp gateway_bytes(bytes \\ []) do
    receive do
      {:gateway_bytes, sent} -> gateway_bytes([sent | bytes])
    after
      0 -> Enum.reverse(bytes)
    end
  end

  # The bytes of `input`, without the bracket that closes it.
  defp conversation(body) do
    [_, rest] = String.split(body, ~s("input":), parts: 2)
    [input, _] = String.split(rest, ~s(,"model":), parts: 2)
    String.trim_trailing(input, "]")
  end

  # What Codex keeps of an answer: the items it was given.
  defp kept(conn) do
    for "event: response.output_item.done\ndata: " <> json <-
          String.split(conn.resp_body, "\n\n"),
        do: Jason.decode!(json)["item"]
  end

  defp tagged(message),
    do: %{
      type: "message",
      role: "user",
      content: [%{type: "input_text", text: channel_tag(message)}]
    }
end
