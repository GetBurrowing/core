defmodule PlatformWeb.AgentLlmRelayGuardTest do
  @moduledoc """
  Which of a metered agent's model calls count toward the guard's requests a
  minute (task 01a29bff): the ones that cost something. Every test runs on the
  Messages route (Claude Code) and the Responses route (Codex), with the
  guard's clock standing still, so all calls of a test fall into one minute.

  Mutants these name:

    * `AgentGuard.failed/1` gives nothing back -> "an outage" goes red;
    * count a call when it ends -> "calls still running" goes red;
    * give back only for a 5xx -> "an outage" and "every answer but a 2xx" go
      red;
    * give back successful calls too -> "61 successful calls" goes red;
    * no verdict in the usage tap -> "a stream that breaks" goes red.

  And what a WAITING agent's calls get, after too many failed ones:

    * refuse with `agent_paused`, answer Codex with a 429, or drop
      `x-should-retry` -> "a waiting agent: each person" goes red;
    * tell every waiting message -> "a message still queued" goes red;
    * always post the service line -> "calls refused for want of credits" goes
      red.
  """
  use PlatformWeb.ConnCase, async: false

  import Platform.AgentGuardFixtures
  import Platform.AgentUsageFixtures
  import Platform.WaitingMessageFixtures

  alias Platform.Chat.ReplyFailure.Dedupe
  alias Platform.Hosting.{AgentGuard, UsageNotices}
  alias Platform.Hosting.AgentUsage.{GatewayStub, RelayKey}
  alias Platform.Repo

  @relay PlatformWeb.AgentLlmRelayController
  @root "/api/agents/llm"

  @message_start ~s(event: message_start\ndata: {"type":"message_start","message":{"id":"m","usage":{"input_tokens":10,"output_tokens":1}}}\n\n)
  @ping ~s(event: ping\ndata: {"type":"ping"}\n\n)
  @message_stop ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)
  @created ~s(event: response.created\ndata: {"type":"response.created","response":{"id":"r","usage":null}}\n\n)
  @completed ~s(event: response.completed\ndata: {"type":"response.completed","response":{"id":"r","usage":{"input_tokens":10,"output_tokens":1}}}\n\n)
  @incomplete ~s(event: response.incomplete\ndata: {"type":"response.incomplete","response":{"id":"r","usage":null}}\n\n)

  defmodule UnreadableBody do
    @moduledoc "The test adapter, with a request body that cannot be read."
    alias Plug.Adapters.Test.Conn, as: Inner

    def read_req_body(_state, _opts), do: {:error, :timeout}
    defdelegate send_resp(state, status, headers, body), to: Inner
    defdelegate get_peer_data(state), to: Inner
    defdelegate get_sock_data(state), to: Inner
    defdelegate get_ssl_data(state), to: Inner
    defdelegate get_http_protocol(state), to: Inner
  end

  setup do
    on_exit(fn ->
      UsageNotices.reset_throttle()
      Dedupe.reset()
    end)

    UsageNotices.reset_throttle()
    Dedupe.reset()
    link_codex!()
    # The real limit, 60 a minute.
    guard!()
    %{owner: user!("owner")}
  end

  # ── Routes ────────────────────────────────────────────────────────────

  # A fresh agent for each route.
  defp routes(owner), do: [route(:messages, owner), route(:responses, owner)]

  defp route(name, owner) do
    create = if name == :messages, do: &metered_agent!/2, else: &metered_codex_agent!/2
    {agent, _runtime} = create.(owner, "Ada #{System.unique_integer([:positive])}")
    {:ok, key, agent} = RelayKey.mint(agent)
    on_exit(fn -> AgentGuard.clear(agent.id) end)
    %{name: name, agent: agent, key: key}
  end

  defp path(:messages), do: @root <> "/v1/messages"
  defp path(:count_tokens), do: @root <> "/v1/messages/count_tokens"
  defp path(:responses), do: @root <> "/openai/v1/responses"

  defp body(:responses, text),
    do: Jason.encode!(%{input: [%{type: "message", role: "user", content: text}]})

  defp body(_name, text), do: Jason.encode!(%{messages: [%{role: "user", content: text}]})

  defp call(route, text \\ "hi"), do: post_raw(route, body(route.name, text))

  defp post_raw(route, body), do: route |> authorized() |> post(path(route.name), body)

  defp call_unreadable(route) do
    route
    |> authorized()
    |> Plug.Adapters.Test.Conn.conn(:post, path(route.name), "")
    |> Map.update!(:adapter, fn {_adapter, state} -> {UnreadableBody, state} end)
    |> @endpoint.call(@endpoint.init([]))
  end

  defp authorized(route) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> route.key)
    |> put_req_header("content-type", "application/json")
  end

  # ── The gateway ───────────────────────────────────────────────────────

  defp gateway_answers(answer) do
    test_pid = self()

    Req.Test.stub(@relay, fn conn ->
      send(test_pid, :gateway_call)
      answer.(conn)
    end)
  end

  defp gateway_works do
    gateway_answers(fn conn ->
      body =
        if conn.request_path =~ "openai",
          do: @created <> @completed,
          else: @message_start <> @message_stop

      sse(conn, body)
    end)
  end

  defp sse(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
    |> Plug.Conn.send_resp(200, body)
  end

  defp error(status, code) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(%{error: %{code: code}}))
    end
  end

  # Holds each call open until the test sends it an answer.
  defp gateway_holds do
    test_pid = self()

    Req.Test.stub(@relay, fn conn ->
      send(test_pid, {:held, self()})

      receive do
        {:answer, answer} -> answer.(conn)
      end
    end)
  end

  defp gateway_calls(count \\ 0) do
    receive do
      :gateway_call -> gateway_calls(count + 1)
    after
      0 -> count
    end
  end

  defp usage(route), do: Repo.reload!(route.agent).metadata["usage"]

  # Three people, each in a space of their own, message the same agent, and
  # each message makes 30 calls, as a failing Codex turn does. All at once.
  defp three_people_times_30(route) do
    waiting = for _ <- 1..3, do: waiting_message!(route.agent)

    waiting
    |> Enum.map(fn {_space, message} ->
      Task.async(fn -> for _ <- 1..30, do: call(route, channel_tag(message)) end)
    end)
    |> Task.await_many(60_000)

    waiting
  end

  # ── Tests ─────────────────────────────────────────────────────────────

  test "an outage: three people's 90 failing calls in one minute pause nobody", %{owner: owner} do
    outages = [
      unreachable: &Req.Test.transport_error(&1, :econnrefused),
      timeout: &Req.Test.transport_error(&1, :timeout),
      internal: error(500, "internal"),
      provider_502: error(502, "provider_error"),
      provider_402: error(402, "provider_error"),
      provider_429: error(429, "provider_error")
    ]

    for {name, answer} <- outages, route <- routes(owner) do
      label = inspect({name, route.name})
      gateway_answers(answer)
      waiting = three_people_times_30(route)

      assert gateway_calls() == 90, label
      refute Map.has_key?(usage(route), "paused_at"), label
      assert guard_count(route.agent) == 0, label

      lines = Enum.flat_map(waiting, fn {space, _} -> notices(space) end)
      refute Enum.any?(lines, &(&1.metadata["cause"] == "agent_paused")), label
      # burrow-cli's bridge posts one line for a failed Codex turn; one from
      # core would be the second.
      if route.name == :responses, do: assert(lines == [], label)

      gateway_works()
      assert call(route).status == 200, label
      assert gateway_calls() == 1, label
      assert guard_count(route.agent) == 1, label
    end
  end

  test "an outage the gateway names: one line under each person's message, nobody paused", %{
    owner: owner
  } do
    for route <- routes(owner) do
      gateway_answers(error(503, "gateway_provider_unavailable"))
      waiting = three_people_times_30(route)

      assert gateway_calls() == 90
      refute Map.has_key?(usage(route), "paused_at")

      for {space, message} <- waiting do
        assert told(space) == [message.id]
        assert [%{metadata: %{"cause" => "gateway_provider_unavailable"}}] = notices(space)
      end

      gateway_works()
      assert call(route).status == 200
      assert gateway_calls() == 1
    end
  end

  test "61 successful calls in one minute pause the agent, however many failed in between", %{
    owner: owner
  } do
    for route <- routes(owner) do
      gateway_works()
      for _ <- 1..40, do: assert(call(route).status == 200)
      gateway_answers(error(500, "internal"))
      for _ <- 1..100, do: assert(call(route).status == 500)
      gateway_works()
      for _ <- 1..20, do: assert(call(route).status == 200)

      assert gateway_calls() == 160
      assert guard_count(route.agent) == 60
      refute Map.has_key?(usage(route), "paused_at")

      call(route)
      assert gateway_calls() == 0
      assert %{"paused_at" => _, "paused_reason" => "requests"} = usage(route)
    end
  end

  test "calls still running count, and are given back when they fail", %{owner: owner} do
    guard!(max_requests_per_min: 3)

    for route <- routes(owner) do
      gateway_holds()
      running = for _ <- 1..3, do: Task.async(fn -> call(route) end)
      held = for _ <- 1..3, do: elem(assert_receive({:held, _}, 5_000), 1)

      # In a process of its own: should it reach the gateway, it would hang.
      fourth = Task.async(fn -> call(route) end)
      assert {:ok, conn} = Task.yield(fourth, 5_000) || Task.shutdown(fourth, :brutal_kill)
      assert conn.status == if(route.name == :messages, do: 403, else: 200)
      refute_received {:held, _}
      assert usage(route)["paused_reason"] == "requests"
      assert guard_count(route.agent) == 3

      for pid <- held, do: send(pid, {:answer, error(500, "internal")})
      Task.await_many(running)
      assert guard_count(route.agent) == 0
    end
  end

  test "a request process that is killed leaves its call counted, once", %{owner: owner} do
    for route <- routes(owner) do
      gateway_holds()
      [killed, other] = for _ <- 1..2, do: Task.async(fn -> call(route) end)
      for _ <- 1..2, do: assert_receive({:held, _}, 5_000)
      assert guard_count(route.agent) == 2

      Task.shutdown(killed, :brutal_kill)
      assert guard_count(route.agent) == 2

      send(other.pid, {:answer, error(500, "internal")})
      Task.await(other)
      assert guard_count(route.agent) == 1
    end
  end

  test "every answer but a 2xx is free, whatever its status and code", %{owner: owner} do
    codes = [
      {400, "invalid_request"},
      {401, "unauthorized"},
      {403, "forbidden"},
      {404, "not_found"},
      {413, "request_too_large"},
      {422, "unprocessable"},
      {429, "rate_limited"},
      {529, "overloaded"}
    ]

    refusals =
      for {code, {status, _type, _cause}} <- @relay.refusals(), do: {status, to_string(code)}

    for route <- routes(owner), {status, code} <- codes ++ refusals do
      gateway_answers(error(status, code))
      call(route)
      assert gateway_calls() == 1
      assert guard_count(route.agent) == 0, inspect({route.name, status, code})
    end
  end

  # Task 01a2adac. Mutants: no lock; a lock that outlives its call; the body read first.
  test "one large request at a time: the next is told to try again, and reads nothing", %{
    owner: owner
  } do
    # Not `self()`: that is the caller here, who may take its own lock again.
    lock = {{@relay, :large}, :another_call}
    gateway_works()

    for route <- routes(owner) do
      # Said to be large: the length decides, before a byte is read.
      large = fn ->
        route
        |> authorized()
        |> put_req_header("content-length", "#{26 * 1024 * 1024}")
        |> post(path(route.name), "[]")
      end

      assert :global.set_lock(lock, [node()], 0)
      conn = large.()
      assert conn.status == if(route.name == :responses, do: 503, else: 529)

      assert get_resp_header(conn, "retry-after") ==
               if(route.name == :responses, do: ["8"], else: ["10"])

      assert get_resp_header(conn, "x-should-retry") == []
      assert {gateway_calls(), guard_count(route.agent)} == {0, nil}
      # Any other call goes on.
      assert call(route).status == 200
      assert gateway_calls() == 1

      :global.del_lock(lock, [node()])
      # Read now, and refused for what it is; twice, so the lock was given back.
      for _ <- 1..2, do: assert(large.().status == 400)
    end
  end

  # The statuses of a large request of `thread` at these seconds.
  defp large_at(route, seconds, thread \\ "t") do
    for second <- seconds do
      move_clock!(second)
      {second, large(route, thread).status}
    end
  end

  defp large(route, thread \\ "t") do
    route
    |> authorized()
    |> put_req_header("content-length", "#{26 * 1024 * 1024}")
    |> put_req_header("thread-id", thread)
    |> post(path(route.name), "[]")
  end

  defp taken!, do: assert(:global.set_lock({{@relay, :large}, :another_call}, [node()], 0))
  defp free!, do: :global.del_lock({{@relay, :large}, :another_call}, [node()])
  defp always(status, seconds), do: for(second <- seconds, do: {second, status})

  # Mutants: Codex never told to stop; the next message told at its first try.
  test "Codex is told to stop after 110 seconds without a place, and the next message begins anew",
       %{owner: owner} do
    taken!()
    codex = route(:responses, owner)
    tries = [0, 25, 50, 75, 100, 109]
    assert large_at(codex, tries) == always(503, tries)
    assert large_at(codex, [110]) == [{110, 429}]
    next = [111, 136, 161, 186, 211, 220]
    assert large_at(codex, next) == always(503, next)
    assert large_at(codex, [221]) == [{221, 429}]
  end

  # Mutant: the answer for a thread that is too large. Codex would shorten its history.
  test "being told to stop says nothing about the conversation", %{owner: owner} do
    taken!()
    codex = route(:responses, owner)
    for second <- [0, 28, 56, 84], do: large_at(codex, [second])
    move_clock!(112)
    conn = large(codex)

    assert %{"error" => %{"code" => "overloaded"}} = json_response(conn, 429)
    refute conn.resp_body =~ "context"
    # Nothing that asks it to come back.
    assert get_resp_header(conn, "retry-after") == []
  end

  # At the pauses it really makes. Mutants: Claude never told to stop; told before its time;
  # the memory shorter than its pauses; the next message told at its first try.
  test "Claude Code is told to stop as well, by the header, and the next message begins anew",
       %{owner: owner} do
    taken!()
    claude = route(:messages, owner)

    for start <- [0, 150], second <- [0, 12, 23, 35, 46, 58, 76, 109, 145] do
      move_clock!(start + second)
      conn = large(claude)

      assert %{"error" => %{"type" => "overloaded_error"}} = json_response(conn, 529)
      headers = for name <- ["x-should-retry", "retry-after"], do: get_resp_header(conn, name)
      expected = if second == 145, do: [["false"], []], else: [[], ["10"]]
      assert {second, headers} == {second, expected}
    end
  end

  # Mutant: a place that does not end the count.
  test "a conversation that got its place begins anew", %{owner: owner} do
    taken!()
    codex = route(:responses, owner)
    large_at(codex, [0, 25, 50, 75])
    free!()
    # Read, and refused for what it is.
    assert large_at(codex, [90]) == [{90, 400}]
    taken!()
    tries = [95, 120, 145, 170, 195, 204]
    assert large_at(codex, tries) == always(503, tries)
  end

  # Mutant: remembered for ever. A message an hour later would end at its first try.
  test "a minute without a try and it begins anew, a slow upload does not", %{owner: owner} do
    taken!()
    codex = route(:responses, owner)
    # 60 s are remembered, 61 are not.
    tries = [0, 60, 121, 181, 230]
    assert large_at(codex, tries) == always(503, tries)
    assert large_at(codex, [231]) == [{231, 429}]
    assert large_at(codex, [3_800]) == [{3_800, 503}]
  end

  # Mutant: one clock for all of an agent's conversations.
  test "each conversation of an agent has its own two minutes", %{owner: owner} do
    taken!()
    codex = route(:responses, owner)
    for second <- [0, 28, 56, 84], do: large_at(codex, [second], "one")
    assert large_at(codex, [105], "two") == [{105, 503}]
    # First the new one: an answer that ends the wait would hide a shared clock.
    assert large_at(codex, [111], "two") == [{111, 503}]
    assert large_at(codex, [112], "one") == [{112, 429}]
  end

  # One message makes Codex try 30 times. Mutant: the guard asked before the place.
  test "a try without a place is nothing the agent did: the guard never hears of it", %{
    owner: owner
  } do
    # Five of either would stop the agent.
    guard!(max_requests_per_min: 5, max_failed: 5)
    lock = {{@relay, :large}, :another_call}
    gateway_works()

    for route <- routes(owner) do
      assert :global.set_lock(lock, [node()], 0)

      for _ <- 1..30 do
        conn =
          route
          |> authorized()
          |> put_req_header("content-length", "#{26 * 1024 * 1024}")
          |> post(path(route.name), "[]")

        assert conn.status == if(route.name == :responses, do: 503, else: 529)
      end

      :global.del_lock(lock, [node()])
      assert guard_count(route.agent) == nil
      refute AgentGuard.paused?(Repo.reload!(route.agent))
      assert call(route).status == 200
      assert guard_count(route.agent) == 1
    end
  end

  test "core's own answers after the guard are free: nothing was sent", %{owner: owner} do
    gateway_works()

    for route <- routes(owner) do
      free = fn conn, status ->
        assert conn.status == status
        assert gateway_calls() == 0
        assert guard_count(route.agent) == 0
      end

      free.(post_raw(route, "[]"), 400)

      # Codex is told in a stream, see the relay's "A conversation that is too large".
      too_large = if route.name == :responses, do: 200, else: 413
      free.(post_raw(route, String.duplicate("x", 61 * 1024 * 1024)), too_large)

      free.(call_unreadable(route), 400)

      if route.name == :responses,
        do: free.(post_raw(route, ~s({"previous_response_id":"resp_0"})), 400)

      linked = GatewayStub.state()
      GatewayStub.set(%{linked | base_url: nil})
      free.(call(route), if(route.name == :messages, do: 403, else: 200))
      GatewayStub.set(linked)

      # Control: the same agent's good call counts.
      assert call(route).status == 200
      assert gateway_calls() == 1
      assert guard_count(route.agent) == 1
    end
  end

  # Over a real socket: `Req.Test` cannot break an answer off.
  test "a stream that breaks counts once it reported usage or its end, else it is free", %{
    owner: owner
  } do
    sse = "text/event-stream; charset=utf-8"

    for {name, type, body, ending, count} <- [
          {:messages, sse, @message_start, :cut, 1},
          {:messages, sse, @ping, :cut, 0},
          {:messages, sse, "", :cut, 0},
          {:messages, sse, @ping, :complete, 0},
          {:messages, sse, "", :complete, 0},
          {:messages, sse, @message_start <> @message_stop, :complete, 1},
          {:messages, sse, @ping <> @message_stop, :complete, 1},
          {:responses, sse, @created, :cut, 0},
          {:responses, sse, @created, :complete, 0},
          {:responses, sse, @created <> @completed, :cut, 1},
          {:responses, sse, @created <> @completed, :complete, 1},
          {:responses, sse, @created <> @incomplete, :complete, 1},
          {:messages, "application/json", ~s({"content":[]}), :complete, 1},
          {:messages, "application/json", ~s({"content":), :cut, 0},
          {:count_tokens, "application/json", ~s({"input_tokens":3}), :complete, 1},
          {:responses, "application/json", ~s({"output":[]}), :complete, 1}
        ] do
      label = inspect({name, type, body, ending})
      socket_gateway!(type, body, ending)
      route = route(if(name == :responses, do: :responses, else: :messages), owner)
      conn = call(%{route | name: name})
      if ending == :complete, do: assert({conn.status, conn.resp_body} == {200, body}, label)
      assert guard_count(route.agent) == count, label
    end
  end

  # ── An agent that waits, after too many failed calls ──────────────────

  # `count` calls for the agent's own work, which tell nobody.
  defp fail_calls(route, count, answer) do
    gateway_answers(answer)
    for _ <- 1..count, do: call(route, "own work")
    assert gateway_calls() == count
  end

  defp down(name),
    do:
      "#{name} couldn't reply to this message.\n" <>
        "#{name} can't reply right now: the model service is down."

  # Codex: an empty, finished turn. Claude Code: a 503 it does not retry.
  defp assert_waiting_answer(%{name: :responses}, conn) do
    assert conn.status == 200
    assert get_resp_header(conn, "x-should-retry") == []
    assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
    assert [created, completed] = String.split(conn.resp_body, "\n\n", trim: true)
    assert "event: response.created\n" <> _ = created
    assert "event: response.completed\ndata: " <> json = completed

    assert %{
             "output" => [],
             "status" => "completed",
             "metadata" => %{"burrow_refusal" => "gateway_provider_unavailable"}
           } = Jason.decode!(json)["response"]
  end

  defp assert_waiting_answer(_route, conn) do
    assert get_resp_header(conn, "x-should-retry") == ["false"]
    assert get_resp_header(conn, "retry-after") == []

    assert json_response(conn, 503) == %{
             "type" => "error",
             "error" => %{"type" => "api_error", "message" => "The model service is down."}
           }
  end

  test "a loop of failing calls stops at the limit and goes on by itself", %{owner: owner} do
    for route <- routes(owner) do
      guard!(max_failed: 5)
      before = Repo.reload!(route.agent)
      fail_calls(route, 5, error(500, "internal"))

      for _ <- 1..20, do: assert_waiting_answer(route, call(route))
      assert gateway_calls() == 0
      assert Repo.reload!(route.agent) == before

      move_clock!(180)
      gateway_works()
      # Successful calls are not failed ones: more than the limit of them.
      for _ <- 1..8, do: assert(call(route).status == 200)
      assert gateway_calls() == 8
    end
  end

  test "a waiting agent: each person reads one line, and no gateway call is made", %{
    owner: owner
  } do
    for route <- routes(owner) do
      guard!(max_failed: 5)
      fail_calls(route, 5, error(502, "provider_error"))

      waiting = for _ <- 1..3, do: waiting_message!(route.agent)

      for _ <- 1..2, {_space, message} <- waiting do
        assert_waiting_answer(route, call(route, channel_tag(message)))
      end

      assert gateway_calls() == 0

      for {space, message} <- waiting do
        assert told(space) == [message.id]
        assert [%{content: content}] = notices(space)
        assert content == down(route.agent.name)
        refute content =~ ~r/paused|spending/
      end
    end
  end

  test "a message still queued behind a refused call gets no line, and is answered later", %{
    owner: owner
  } do
    for route <- routes(owner) do
      guard!(max_failed: 5)
      fail_calls(route, 5, error(500, "internal"))
      {space, message} = waiting_message!(route.agent)
      {queued_space, queued} = waiting_message!(route.agent)

      assert_waiting_answer(route, call(route, channel_tag(message)))
      assert told(space) == [message.id]
      assert told(queued_space) == []

      # A body that cannot be read names nobody.
      assert_waiting_answer(route, call_unreadable(route))
      assert told(queued_space) == []

      move_clock!(180)
      gateway_works()
      assert call(route, channel_tag(queued)).status == 200
      assert gateway_calls() == 1
      assert told(queued_space) == []
    end
  end

  test "calls refused for want of credits: the wait says so, not that the service is down", %{
    owner: owner
  } do
    for route <- routes(owner) do
      guard!(max_failed: 5)
      fail_calls(route, 5, error(402, "out_of_credits"))
      {space, message} = waiting_message!(route.agent)

      conn = call(route, channel_tag(message))
      assert conn.status == if(route.name == :messages, do: 402, else: 200)
      assert gateway_calls() == 0
      name = route.agent.name

      assert [%{content: content}] = notices(space)

      assert content ==
               "#{name} couldn't reply to this message.\n" <>
                 "#{name} can't reply: this install has no agent credits left. Ask an admin."
    end
  end

  test "an agent both paused and waiting reads as paused", %{owner: owner} do
    for route <- routes(owner) do
      guard!(max_failed: 1)
      fail_calls(route, 1, error(500, "internal"))
      {:ok, _} = AgentGuard.trip(route.agent, "requests")
      {space, message} = waiting_message!(route.agent)
      call(route, channel_tag(message))
      assert [%{metadata: %{"cause" => "agent_paused"}}] = notices(space)
    end
  end
end
