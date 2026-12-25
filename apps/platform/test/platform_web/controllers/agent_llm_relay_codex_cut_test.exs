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
    * tap what Codex gets instead of what came -> "charged" goes red.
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

    # What Codex keeps: the items it was given.
    kept =
      for "event: response.output_item.done\ndata: " <> json <-
            String.split(conn.resp_body, "\n\n"),
          do: Jason.decode!(json)["item"]

    assert ["reasoning", "message"] = Enum.map(kept, & &1["type"])
    gateway_answers(stream([], :whole))
    _ = gateway_calls()
    {space, second} = waiting_message!(agent, :mention)
    assert ask(key, [first], after: kept ++ [tagged(second)]).status == 200
    assert [%{"input" => input}] = gateway_calls()
    assert Enum.map(input, & &1["role"]) == ["user", "assistant", "user"]
    assert told(space) == []
  end

  defp tagged(message),
    do: %{
      type: "message",
      role: "user",
      content: [%{type: "input_text", text: channel_tag(message)}]
    }
end
