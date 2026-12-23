defmodule PlatformWeb.AgentLlmRelayPoolTest do
  @moduledoc """
  What a metered agent's model call gets when no connection to the gateway is
  free (task 01a29e90). `Req.Test` has no pool, so the gateway is a real socket
  that holds its calls, and the pool is the real one, mostly a small one that
  waits 200 ms.

  Mutants these name:

    * a full pool counts -> "a call without a free connection" and "eight people"
      go red;
    * let the exception through -> "a call without a free connection" goes red;
    * back to `connect_options`, the pool others share -> "transcription and the
      link poll" goes red;
    * log every call -> "twenty calls" goes red;
    * let the exit of the checkout through -> both tests of a pool that stops go
      red.

  And when the gateway takes the call but does not answer it (task 01a29e21). The
  gateway is `Platform.ScriptedGateway`, the limit a fraction of a second:

    * the 600 s back, or any byte is a beginning -> "a gateway that never answers" goes
      red;
    * the limit also after the beginning -> "an answer under way" goes red;
    * the limit for every call -> "an answer that is not streamed" goes red;
    * no kill of the task -> "after giving up" goes red;
    * wait for a connection in one go -> "a call that waited for a connection when
      another was given up" goes red;
    * leave the task's messages -> "nothing of the task stays" goes red;
    * no link to the task -> "a killed request process" goes red;
    * ignore `answer_start_ms`, or no upper limit for Codex -> "how long core waits"
      goes red;
    * a full pool is a silent call -> "a full pool does not make" goes red;
    * an answer does not end the run of silent calls -> "an answer in between" goes
      red.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentGuardFixtures
  import Platform.AgentUsageFixtures
  import Platform.WaitingMessageFixtures

  alias Platform.Chat.ReplyFailure.Dedupe
  alias Platform.Hosting.{AgentGuard, GatewayRoute, UsageNotices}
  alias Platform.Hosting.AgentUsage
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Repo
  alias Platform.ScriptedGateway
  alias PlatformWeb.AgentLlmRelayPool

  @anthropic_unreachable %{
    "type" => "error",
    "error" => %{"type" => "api_error", "message" => "The model service is unreachable."}
  }
  @openai_unreachable %{
    "error" => %{
      "type" => "server_error",
      "code" => "gateway_unreachable",
      "message" => "The model service is unreachable."
    }
  }
  @unreachable [
    messages: @anthropic_unreachable,
    count_tokens: @anthropic_unreachable,
    responses: @openai_unreachable
  ]

  defmodule BreakingClient do
    @moduledoc "A Req adapter that ends as the calling test process says."
    # The request runs in a task of that process.
    def run(_request) do
      [caller | _] = Process.get(:"$callers")
      {:dictionary, dictionary} = Process.info(caller, :dictionary)
      {_, ending} = List.keyfind(dictionary, __MODULE__, 0)
      ending.()
    end
  end

  defmodule EchoingClient do
    @moduledoc "A Req adapter that tells the test how long the request waits."
    def run(req) do
      [test_pid | _] = Process.get(:"$callers")
      send(test_pid, {:receive_timeout, req.options.receive_timeout})
      {req, Req.Response.new(status: 500)}
    end
  end

  setup do
    on_exit(fn ->
      UsageNotices.reset_throttle()
      Dedupe.reset()
    end)

    UsageNotices.reset_throttle()
    Dedupe.reset()
    link_codex!()
    guard!()
    # The clock stands still, so an earlier test has logged in this minute.
    :ets.match_delete(AgentGuard, {{:logged, :_, :_}, :_})
    %{owner: user!("owner")}
  end

  # ── Calls ─────────────────────────────────────────────────────────────

  defp route(name, owner) do
    create = if name == :responses, do: &metered_codex_agent!/2, else: &metered_agent!/2
    {agent, _runtime} = create.(owner, "Ada #{System.unique_integer([:positive])}")
    {:ok, key, agent} = RelayKey.mint(agent)
    on_exit(fn -> AgentGuard.clear(agent.id) end)
    %{name: name, agent: agent, key: key}
  end

  defp path(:messages), do: "/api/agents/llm/v1/messages"
  defp path(:count_tokens), do: "/api/agents/llm/v1/messages/count_tokens"
  defp path(:responses), do: "/api/agents/llm/openai/v1/responses"

  defp call(route, text \\ "hi") do
    message = [%{role: "user", content: text}]
    body = if route.name == :responses, do: %{input: message}, else: %{messages: message}

    build_conn()
    |> put_req_header("authorization", "Bearer " <> route.key)
    |> put_req_header("content-type", "application/json")
    |> post(path(route.name), Jason.encode!(body))
  end

  # `count` calls of one agent that sit at the gateway: `{call, held}` each.
  defp hold!(route, count) do
    for _ <- 1..count do
      call = Task.async(fn -> call(route) end)
      {call, held!(route)}
    end
  end

  defp held!(%{agent: %{id: id}}) do
    assert_receive {:held, held, %{agent: ^id}}, 5_000
    held
  end

  defp release!({call, held}) do
    answer_held(held, "application/json", ~s({"ok":true}))
    assert Task.await(call).status == 200
  end

  # Tells the test when a call of an agent asks for a connection, and which pool.
  defp report_queue! do
    test_pid = self()
    id = {__MODULE__, make_ref()}

    report = fn _event, _, %{request: request, pool: pool}, _ ->
      case List.keyfind(request.headers, "x-burrow-agent-ref", 0) do
        {_, agent_id} -> send(test_pid, {:queued, agent_id, pool})
        nil -> :ok
      end
    end

    :ok = :telemetry.attach(id, [:finch, :queue, :start], report, nil)
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp queued!(%{agent: %{id: id}}) do
    assert_receive {:queued, ^id, pool}, 5_000
    pool
  end

  defp not_paused!(route),
    do: refute(Map.has_key?(Repo.reload!(route.agent).metadata["usage"], "paused_at"))

  defp put_env!(key, value) do
    previous = Application.fetch_env(:platform, key)
    Application.put_env(:platform, key, value)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:platform, key, value)
        :error -> Application.delete_env(:platform, key)
      end
    end)
  end

  # ── Tests ─────────────────────────────────────────────────────────────

  test "the agents' calls have 50 connections, wait 5 s for one and 10 s to connect" do
    assert AgentLlmRelayPool.options() == [
             finch: [
               size: 50,
               pool_timeout: 5_000,
               conn_opts: [transport_opts: [timeout: 10_000]]
             ]
           ]

    assert AgentLlmRelayPool.options(size: 2, pool_timeout: 200)[:finch] |> Enum.sort() ==
             [conn_opts: [transport_opts: [timeout: 10_000]], pool_timeout: 200, size: 2]
  end

  @tag :capture_log
  test "a call without a free connection is a failed call, answered like an unreachable gateway",
       %{owner: owner} do
    for {name, error} <- @unreachable do
      holding_gateway!(AgentLlmRelayPool.options(size: 2, pool_timeout: 200))
      [first, second] = hold!(route(:messages, owner), 2)
      route = route(name, owner)

      conn = call(route)
      assert {conn.status, Jason.decode!(conn.resp_body)} == {502, error}
      assert {guard_count(route.agent), failed_count(route.agent)} == {0, 1}
      not_paused!(route)
      refute_received {:held, _, _}

      # One connection is enough for the next call.
      release!(first)
      [answered] = hold!(route, 1)
      release!(answered)
      assert {guard_count(route.agent), failed_count(route.agent)} == {1, 1}
      release!(second)
    end
  end

  test "a call that waits for a connection counts, and goes through when one is freed", %{
    owner: owner
  } do
    report_queue!()

    for {name, _error} <- @unreachable do
      holding_gateway!(AgentLlmRelayPool.options(size: 1, pool_timeout: 10_000))
      [first] = hold!(route(:messages, owner), 1)
      route = route(name, owner)

      waiting = Task.async(fn -> call(route) end)
      queued!(route)
      assert guard_count(route.agent) == 1
      refute_received {:held, _, _}

      release!(first)
      release!({waiting, held!(route)})
      assert {guard_count(route.agent), failed_count(route.agent)} == {1, 0}
    end
  end

  test "twenty calls that find the pool full log one line a minute", %{owner: owner} do
    holding_gateway!(AgentLlmRelayPool.options(size: 2, pool_timeout: 200))
    held = hold!(route(:messages, owner), 2)
    route = route(:responses, owner)

    lines = fn count ->
      log =
        capture_log(fn ->
          calls = for _ <- 1..count, do: Task.async(fn -> call(route).status end)
          assert Task.await_many(calls) == List.duplicate(502, count)
        end)

      log |> String.split("\n") |> Enum.filter(&(&1 =~ "agent_llm_relay"))
    end

    assert [line] = lines.(20)

    assert line =~
             "[agent_llm_relay] pool full: all 2 connections to the gateway stayed busy for 200 ms"

    refute line =~ route.agent.id
    refute line =~ "127.0.0.1"
    assert lines.(3) == []

    move_clock!(60)
    assert [_] = lines.(3)
    Enum.each(held, &release!/1)
  end

  @tag :capture_log
  test "transcription and the link poll are answered while the agents hold all 50", %{
    owner: owner
  } do
    token = "relay-agent-token-#{System.unique_integer([:positive])}"
    previous = System.get_env("MEETING_AGENT_TOKEN")
    System.put_env("MEETING_AGENT_TOKEN", token)
    GatewayRoute.reset_cache()

    on_exit(fn ->
      GatewayRoute.reset_cache()

      if previous,
        do: System.put_env("MEETING_AGENT_TOKEN", previous),
        else: System.delete_env("MEETING_AGENT_TOKEN")
    end)

    # No test options: the pool of an install.
    address = holding_gateway!([])
    put_env!(:meetings_stt_relay_req_options, [])
    put_env!(:meetings_stt_customer, %{base_url: address <> "/v1", api_key: "own-key"})

    held = hold!(route(:messages, owner), 25) ++ hold!(route(:responses, owner), 25)

    transcription =
      Task.async(fn ->
        build_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> put_req_header("content-type", "multipart/form-data; boundary=b")
        |> post("/api/meetings/stt/v1/audio/transcriptions", "--b--\r\n")
      end)

    assert_receive {:held, pid, %{path: "/v1/audio/transcriptions"}}, 8_000
    answer_held(pid, "application/json", ~s({"text":"hello"}))
    conn = Task.await(transcription)
    assert {conn.status, conn.resp_body} == {200, ~s({"text":"hello"})}

    # `Platform.Hosting.CloudLink`'s own options.
    link =
      Task.async(fn ->
        Req.post(address <> "/api/installs/v1/link/ack",
          json: %{},
          retry: false,
          receive_timeout: 10_000,
          connect_options: [timeout: 10_000]
        )
      end)

    assert_receive {:held, pid, %{path: "/api/installs/v1/link/ack"}}, 8_000
    answer_held(pid, "application/json", "{}")
    assert {:ok, %{status: 200}} = Task.await(link)

    # Control: all 50 really were held, so an agent's next call finds none.
    route = route(:messages, owner)
    assert call(route).status == 502
    assert {guard_count(route.agent), failed_count(route.agent)} == {0, 1}
    Enum.each(held, &release!/1)
  end

  # The measured case, but for the wait: 100 ms, not 5 s, in the same pool of 50.
  @tag :capture_log
  test "eight people's 240 calls on a full pool do not pause the agent", %{owner: owner} do
    for name <- [:messages, :responses] do
      holding_gateway!(AgentLlmRelayPool.options(pool_timeout: 100))
      held = hold!(route(:messages, owner), 25) ++ hold!(route(:responses, owner), 25)
      route = route(name, owner)
      waiting = for _ <- 1..8, do: waiting_message!(route.agent)

      statuses =
        waiting
        |> Enum.map(fn {_space, message} ->
          Task.async(fn -> for _ <- 1..30, do: call(route, channel_tag(message)).status end)
        end)
        |> Task.await_many(60_000)

      assert Enum.uniq(List.flatten(statuses)) == [502]
      assert {guard_count(route.agent), failed_count(route.agent)} == {0, 240}
      not_paused!(route)
      refute_received {:held, _, _}
      # Nothing from core, as for an unreachable gateway.
      for {space, _} <- waiting, do: assert(notices(space) == [])

      release!(hd(held))
      [answered] = hold!(route, 1)
      release!(answered)
      Enum.each(tl(held), &release!/1)
    end
  end

  @tag :capture_log
  test "a pool that stops under a waiting call: the call is free and answered", %{owner: owner} do
    report_queue!()
    holding_gateway!(AgentLlmRelayPool.options(size: 1, pool_timeout: 10_000))
    [first] = hold!(route(:messages, owner), 1)
    route = route(:responses, owner)

    waiting = Task.async(fn -> call(route) end)
    route |> queued!() |> Process.exit(:kill)
    conn = Task.await(waiting)
    assert {conn.status, Jason.decode!(conn.resp_body)} == {502, @openai_unreachable}
    assert {guard_count(route.agent), failed_count(route.agent)} == {0, 1}
    refute_received {:held, _, _}
    release!(first)
  end

  @tag :capture_log
  test "an exit of the checkout is free; any other way the HTTP client breaks counts", %{
    owner: owner
  } do
    put_env!(:agent_llm_relay_req_options, adapter: BreakingClient)
    ends = &Process.put(BreakingClient, &1)

    for {name, error} <- @unreachable do
      route = route(name, owner)

      for reason <- [:noproc, :shutdown, {:nodedown, :nowhere}] do
        ends.(fn -> exit({reason, {NimblePool, :checkout, [self()]}}) end)
        conn = call(route)
        assert {conn.status, Jason.decode!(conn.resp_body)} == {502, error}
      end

      assert {guard_count(route.agent), failed_count(route.agent)} == {0, 3}

      ends.(fn -> raise "something new" end)
      assert_raise RuntimeError, "something new", fn -> call(route) end
      assert guard_count(route.agent) == 1

      ends.(fn -> exit({:shutdown, {GenServer, :call, []}}) end)
      assert {:shutdown, {GenServer, :call, []}} = catch_exit(call(route))
      assert guard_count(route.agent) == 2

      ends.(fn -> throw(:something_new) end)
      assert catch_throw(call(route)) == :something_new
      assert {guard_count(route.agent), failed_count(route.agent)} == {3, 3}
    end
  end

  # ── An answer that does not begin (task 01a29e21) ─────────────────────

  @sse "text/event-stream"
  @first %{
    messages:
      ~s(event: message_start\ndata: {"type":"message_start","message":{"usage":{"input_tokens":1}}}\n\n),
    responses: ~s(data: {"type":"response.output_text.delta","delta":"Hi"}\n\n)
  }
  @last %{
    messages: ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n),
    responses: ~s(data: {"type":"response.completed","response":{"usage":{"input_tokens":1}}}\n\n)
  }

  defp limit!(ms), do: put_env!(AgentLlmRelayPool, not_begun_ms: ms)

  defp streamed(route, extra \\ %{}), do: post_body(route, Map.merge(%{stream: true}, extra))

  defp post_body(route, extra) do
    message = [%{role: "user", content: "hi"}]
    key = if route.name == :responses, do: :input, else: :messages

    build_conn()
    |> put_req_header("authorization", "Bearer " <> route.key)
    |> put_req_header("content-type", "application/json")
    |> post(path(route.name), Jason.encode!(Map.put(extra, key, message)))
  end

  defp timed(fun) do
    {us, result} = :timer.tc(fun)
    {div(us, 1000), result}
  end

  defp keep_alives do
    created = ~s(event: response.created\ndata: {"type":"response.created"}\n\n)

    [
      {"nothing", [:hang], false},
      {"headers only", [{:head, 200, @sse}, :hang], false},
      {"comments", [{:head, 200, @sse}, {:every, 20, ": wait\n\n"}], true},
      {"pings", [{:head, 200, @sse}, {:every, 20, ~s(data: {"type":"ping"}\n\n)}], true},
      {"response.created only", [{:head, 200, @sse}, {:chunk, created}, :hang], true}
    ]
  end

  test "a gateway that never answers is given up at the limit", %{owner: owner} do
    limit!(600)

    for name <- [:messages, :responses], {what, script, kept_alive?} <- keep_alives() do
      label = inspect({name, what})
      # One try, so that the guard does not refuse a second.
      guard!(silent_ms: 60_000)
      ScriptedGateway.start!()
      ScriptedGateway.script!(script)
      route = route(name, owner)

      log =
        capture_log(fn ->
          {ms, conn} = timed(fn -> streamed(route) end)
          assert ms in 600..3_000, label

          if kept_alive? do
            # The keep-alives are all it got; `AgentLlmRelayWaitingTest` has the end.
            assert {conn.status, conn.state} == {200, :chunked}, label
          else
            assert {conn.status, Jason.decode!(conn.resp_body)} == {502, @unreachable[name]},
                   label
          end
        end)

      assert [_, ms] = Regex.run(~r/no answer began waited_ms=(\d+)/, log), label
      assert String.to_integer(ms) in 600..3_000, label
      assert log =~ "kept_alive=#{kept_alive?} agent=#{route.agent.id}", label

      # The gateway sees it, and frees what it holds.
      assert_receive {:asked, pid, _path}
      assert_receive {:closed, ^pid}, 2_000
      assert {guard_count(route.agent), failed_count(route.agent)} == {0, 1}, label
    end
  end

  test "a first event just under the limit is not cut", %{owner: owner} do
    limit!(2_000)

    for name <- [:messages, :responses], early <- [[], [{:chunk, ": wait\n\n"}]] do
      ScriptedGateway.start!()
      rest = [{:sleep, 1_200}, {:chunk, @first[name]}, {:chunk, @last[name]}, :end]
      ScriptedGateway.script!([{:head, 200, @sse}] ++ early ++ rest)
      route = route(name, owner)
      conn = streamed(route)
      assert conn.status == 200
      assert String.ends_with?(conn.resp_body, @first[name] <> @last[name])
      assert {guard_count(route.agent), failed_count(route.agent)} == {1, 0}
    end
  end

  test "an answer under way is not cut", %{owner: owner} do
    limit!(800)

    for name <- [:messages, :responses] do
      ScriptedGateway.start!()

      ScriptedGateway.script!([
        {:head, 200, @sse},
        {:chunk, @first[name]},
        {:sleep, 2_400},
        {:chunk, @last[name]},
        :end
      ])

      route = route(name, owner)
      {ms, conn} = timed(fn -> streamed(route) end)
      assert ms >= 2_400
      assert {conn.status, conn.resp_body} == {200, @first[name] <> @last[name]}
      assert {guard_count(route.agent), failed_count(route.agent)} == {1, 0}
    end
  end

  test "an answer that is not streamed has no limit: its first byte is its end", %{owner: owner} do
    limit!(200)
    json = ~s({"usage":{"input_tokens":1}})

    for name <- [:messages, :count_tokens, :responses], stream <- [%{}, %{stream: false}] do
      ScriptedGateway.start!()
      ScriptedGateway.script!([{:sleep, 700}, {:whole, 200, "application/json", json}])
      route = route(name, owner)
      conn = post_body(route, stream)
      assert {conn.status, conn.resp_body} == {200, json}
      assert guard_count(route.agent) == 1
    end
  end

  @tag :capture_log
  test "a token count waits 45 s for its answer, an answer 600 s between two pieces", %{
    owner: owner
  } do
    put_env!(:agent_llm_relay_req_options, adapter: EchoingClient)

    for {name, ms} <- [messages: 600_000, responses: 600_000, count_tokens: 45_000] do
      route = route(name, owner)
      for call <- [&call/1, &streamed/1], do: assert(call.(route).status == 500)
      for _ <- 1..2, do: assert_received({:receive_timeout, ^ms})
    end
  end

  @tag :capture_log
  test "after giving up, the connection is free for the next call", %{owner: owner} do
    limit!(600)
    guard!(silent_ms: 60_000)

    for name <- [:messages, :responses] do
      ScriptedGateway.start!(AgentLlmRelayPool.options(size: 1, pool_timeout: 150))
      ScriptedGateway.script!([:hang])
      route = route(name, owner)
      for _ <- 1..2, do: assert(streamed(route).status == 502)
      # Both got through to the gateway: neither found the pool full.
      for _ <- 1..2, do: assert_receive({:asked, _pid, _path})

      ScriptedGateway.script!([{:head, 200, @sse}, {:chunk, @last[name]}, :end])
      assert streamed(route).status == 200
    end
  end

  # `nimble_pool` 1.1.0 frees the place of a caller that died, but does not look at who
  # waits for one: only the end of another call, or a new call, does that.
  @tag :capture_log
  test "a call that waited for a connection when another was given up gets it", %{
    owner: owner
  } do
    guard!(silent_ms: 60_000)
    report_queue!()
    json = {:whole, 200, "application/json", "{}"}

    for name <- [:messages, :responses],
        {first, status} <- [
          # Control: the first call ends as it should.
          {[{:head, 200, @sse}, {:sleep, 200}, {:chunk, @last[name]}, :end], 200},
          {[{:head, 200, @sse}, {:every, 20, ": wait\n\n"}], 200},
          {[:hang], 502}
        ] do
      ScriptedGateway.start!(AgentLlmRelayPool.options(size: 1))
      ScriptedGateway.script!(first)
      [one, two] = for _ <- 1..2, do: route(name, owner)
      limit!(600)
      given_up = Task.async(fn -> streamed(one).status end)
      queued!(one)
      assert_receive {:asked, _pid, _path}, 5_000

      ScriptedGateway.script!([json])
      limit!(20_000)
      waiting = Task.async(fn -> timed(fn -> streamed(two).status end) end)
      queued!(two)
      assert Task.await(given_up) == status
      assert {ms, 200} = Task.await(waiting, 10_000)
      # Of its 5 seconds, it waited for the first call and then one turn at most.
      assert ms < 3_000, inspect({name, first, ms})
      assert_receive {:asked, _pid, _path}
    end
  end

  test "a turn that ends just when a connection comes free: nothing is sent twice, no place lost" do
    # Answers as long as a turn, and three callers for each connection.
    put_env!(AgentLlmRelayPool, turn_ms: 10)
    url = ScriptedGateway.start!()
    ScriptedGateway.script!([{:sleep, 10}, {:whole, 200, "application/json", "{}"}])
    req = Req.new([retry: false] ++ AgentLlmRelayPool.options(size: 2))
    ask = fn -> AgentLlmRelayPool.post(req, url: url, body: "{}", into: &{:cont, add(&1, &2)}) end

    test_pid = self()
    id = {__MODULE__, make_ref()}
    note = fn _, _, _, _ -> send(test_pid, :turn_over) end
    :ok = :telemetry.attach(id, [:finch, :queue, :exception], note, nil)
    on_exit(fn -> :telemetry.detach(id) end)

    1..6
    |> Enum.map(fn _ -> Task.async(fn -> for _ <- 1..100, do: ask.() end) end)
    |> Task.await_many(60_000)
    |> List.flatten()
    |> Enum.each(&assert({:ok, %{status: 200}} = &1))

    assert received(:turn_over) > 100
    assert received(:asked) == 600

    # Both places are there, and no third.
    ScriptedGateway.script!([:hang])
    held = for _ <- 1..2, do: Task.async(ask)
    for _ <- held, do: assert_receive({:asked, _pid, _path}, 5_000)
    third = Task.async(ask)
    refute_receive {:asked, _pid, _path}, 300
    for task <- [third | held], do: Task.shutdown(task, :brutal_kill)
  end

  defp add({:data, data}, acc), do: add_piece(acc, data)

  defp received(what, count \\ 0) do
    receive do
      ^what -> received(what, count + 1)
      message when elem(message, 0) == what -> received(what, count + 1)
    after
      0 -> count
    end
  end

  test "a full pool ends after 5 seconds in all, with one line and one failed call", %{
    owner: owner
  } do
    for name <- [:messages, :responses] do
      :ets.match_delete(AgentGuard, {{:logged, :_, :_}, :_})
      holding_gateway!(AgentLlmRelayPool.options(size: 1))
      [held] = hold!(route(:messages, owner), 1)
      route = route(name, owner)

      log =
        capture_log(fn ->
          assert {ms, %{status: 502}} = timed(fn -> streamed(route) end)
          assert ms in 5_000..6_500
        end)

      assert [_, _] = String.split(log, "pool full: all 1 connections")
      assert log =~ "stayed busy for 5000 ms"
      assert {guard_count(route.agent), failed_count(route.agent)} == {0, 1}
      release!(held)
    end
  end

  test "a request process killed while it waits for a connection asks no more", %{owner: owner} do
    put_env!(AgentLlmRelayPool, turn_ms: 50)
    report_queue!()

    for name <- [:messages, :responses] do
      holding_gateway!(AgentLlmRelayPool.options(size: 1))
      [held] = hold!(route(:messages, owner), 1)
      route = route(name, owner)
      test_pid = self()

      request =
        spawn(fn ->
          Process.put(:"$callers", [test_pid])
          streamed(route)
        end)

      # In its second turn.
      for _ <- 1..2, do: queued!(route)
      Process.exit(request, :kill)
      release!(held)
      Process.sleep(20)
      received(:queued)
      refute_receive {:queued, _agent, _pool}, 200
      refute_received {:held, _pid, _call}

      # Control: the place is free for others.
      release!(hd(hold!(route(name, owner), 1)))
    end
  end

  test "nothing of the task stays with a caller that traps exits, as the web server's does" do
    url = ScriptedGateway.start!()
    Process.flag(:trap_exit, true)
    into = fn {:data, data}, acc -> {:cont, add_piece(acc, data)} end

    ask = fn ms ->
      req = Req.new([retry: false] ++ AgentLlmRelayPool.options(size: 1))
      AgentLlmRelayPool.post(req, [url: url, body: "{}", into: into], not_begun_ms: ms)
    end

    mail = fn -> self() |> Process.info(:messages) |> elem(1) end

    # What `into:` made of the response comes back, over the same connection twice.
    ScriptedGateway.script!([{:head, 200, @sse}, {:chunk, "data: 1\n\n"}, {:chunk, "x"}, :end])

    pids =
      for _ <- 1..2 do
        assert {:ok, %Req.Response{status: 200} = resp} = ask.(5_000)
        assert Req.Response.get_header(resp, "content-type") == [@sse]
        assert resp.private.pieces == ["x", "data: 1\n\n"]
        assert_receive {:asked, pid, _path}
        assert mail.() == []
        pid
      end

    assert [pid, pid] = pids

    for script <- [[:hang], [{:head, 200, @sse}, {:every, 1, ": wait\n\n"}]] do
      ScriptedGateway.script!(script)
      assert ask.(600) == {:error, :not_begun}
      assert_receive {:asked, pid, _path}
      assert_receive {:closed, ^pid}, 2_000
      assert mail.() == []
    end
  end

  defp add_piece({req, resp}, data) do
    pieces = [data | Map.get(resp.private, :pieces, [])]
    {req, Req.Response.put_private(resp, :pieces, pieces)}
  end

  test "a killed request process takes its call along", %{owner: owner} do
    limit!(60_000)
    ScriptedGateway.start!()

    for name <- [:messages, :responses] do
      route = route(name, owner)
      test_pid = self()

      request =
        spawn(fn ->
          Process.put(:"$callers", [test_pid])
          streamed(route)
        end)

      assert_receive {:asked, pid, _path}, 5_000
      refute_received {:closed, ^pid}
      Process.exit(request, :kill)
      assert_receive {:closed, ^pid}, 2_000
    end
  end

  @tag :capture_log
  test "however the HTTP client breaks, a streamed call ends like one that is not", %{
    owner: owner
  } do
    put_env!(:agent_llm_relay_req_options, adapter: BreakingClient)
    ends = &Process.put(BreakingClient, &1)

    for name <- [:messages, :responses] do
      route = route(name, owner)
      ends.(fn -> exit({:noproc, {NimblePool, :checkout, [self()]}}) end)
      assert streamed(route).status == 502
      assert {guard_count(route.agent), failed_count(route.agent)} == {0, 1}

      ends.(fn -> raise "something new" end)
      assert_raise RuntimeError, "something new", fn -> streamed(route) end
      ends.(fn -> throw(:something_new) end)
      assert catch_throw(streamed(route)) == :something_new
      assert {guard_count(route.agent), failed_count(route.agent)} == {2, 1}
    end
  end

  describe "how long core waits" do
    test "20 s longer than the gateway says, 80 to 620 s, Codex 280 at most" do
      for {said, messages, responses} <- [
            {120_000, 140_000, 140_000},
            {240_000, 260_000, 260_000},
            {260_000, 280_000, 280_000},
            {300_000, 320_000, 280_000},
            {60_000, 80_000, 80_000},
            {1, 80_000, 80_000},
            {600_000, 620_000, 280_000},
            {86_400_000, 620_000, 280_000},
            # Missing or broken: the gateway's usual 240 s.
            {nil, 260_000, 260_000},
            {0, 260_000, 260_000},
            {-5, 260_000, 260_000},
            {"240000", 260_000, 260_000},
            {240_000.5, 260_000, 260_000}
          ] do
        model = %{"answer_start_ms" => said}

        assert {AgentLlmRelayPool.not_begun_ms(:messages, model),
                AgentLlmRelayPool.not_begun_ms(:responses, model)} == {messages, responses},
               inspect(said)
      end

      for model <- [nil, %{}],
          do: assert(AgentLlmRelayPool.not_begun_ms(:messages, model) == 260_000)
    end

    test "a model call asks for the limit of the agent's model, and makes no request for it", %{
      owner: owner
    } do
      routes = for name <- [:messages, :responses], do: route(name, owner)
      ScriptedGateway.start!()

      for {said, messages, responses} <- [
            {150_000, 170_000, 170_000},
            {300_000, 320_000, 280_000}
          ] do
        list_models!(said)

        for {route, ms} <- Enum.zip(routes, [messages, responses]),
            do: assert(limit_asked_for(route) == ms)
      end

      # An old list is better than none, and is not fetched again here.
      {key, {fp, _at, models}} = cached_models()
      long_ago = System.monotonic_time(:millisecond) - 3_600_000
      :persistent_term.put(key, {fp, long_ago, models})
      assert limit_asked_for(hd(routes)) == 320_000

      # Another install's token, or no list at all.
      :persistent_term.put(key, {"another", long_ago, models})
      assert limit_asked_for(hd(routes)) == 260_000
      AgentUsage.reset_cache()
      assert limit_asked_for(hd(routes)) == 260_000
      refute_received {:gateway_get, _path, _fp}
    end

    defp list_models!(answer_start_ms) do
      test_pid = self()

      Req.Test.stub(AgentUsage, fn conn ->
        send(test_pid, {:gateway_get, conn.request_path, nil})
        body = codex_models_body()
        models = for m <- body["models"], do: Map.put(m, "answer_start_ms", answer_start_ms)
        Req.Test.json(conn, %{body | "models" => models})
      end)

      AgentUsage.reset_cache()
      assert {:ok, _} = AgentUsage.models()
      assert_received {:gateway_get, _path, _fp}
      flush_gets()
    end

    defp flush_gets do
      receive do
        {:gateway_get, _path, _fp} -> flush_gets()
      after
        0 -> :ok
      end
    end

    defp cached_models do
      key = {AgentUsage, :models}
      {key, :persistent_term.get(key)}
    end

    # The number the relay gets from the pool's module for one call, which is then ended.
    defp limit_asked_for(route) do
      Code.ensure_loaded!(AgentLlmRelayPool)
      function = {AgentLlmRelayPool, :not_begun_ms, 2}
      test_pid = self()

      {request, ref} =
        spawn_monitor(fn ->
          receive do: (:go -> :ok)
          Process.put(:"$callers", [test_pid])
          streamed(route)
        end)

      :erlang.trace(request, true, [:call])
      :erlang.trace_pattern(function, [{:_, [], [{:return_trace}]}], [])
      send(request, :go)
      assert_receive {:trace, ^request, :return_from, ^function, ms}, 5_000
      assert_receive {:asked, _pid, _path}, 5_000
      :erlang.trace_pattern(function, false, [])
      Process.exit(request, :kill)
      assert_receive {:DOWN, ^ref, _, _, _}
      ms
    end
  end

  # ── What ends in a wait (`AgentGuard`, "Calls that get no answer") ─────

  defp waits?(route), do: match?({:error, {:waiting, _}}, AgentGuard.admit(route.agent))

  @tag :capture_log
  test "every way a call ends without an answer makes the agent wait; an error does not", %{
    owner: owner
  } do
    error = fn status, code ->
      {:whole, status, "application/json", ~s({"error":{"code":"#{code}"}})}
    end

    ping = {:chunk, ": wait\n\n"}

    for name <- [:messages, :responses],
        {what, script, waits?} <- [
          {"core's own limit", [:hang], true},
          {"the gateway gave up", [{:sleep, 600}, error.(502, "provider_error")], true},
          {"with its own code", [{:sleep, 600}, error.(503, "gateway_provider_unavailable")],
           true},
          {"keep-alives that broke", [{:head, 200, @sse}, ping, {:sleep, 600}, :close], true},
          {"keep-alives that ended", [{:head, 200, @sse}, ping, {:sleep, 600}, :end], true},
          {"no answer at all", [{:sleep, 600}, :close], true},
          {"quick, the same error", [error.(502, "provider_error")], false},
          {"quick, no answer", [:close], false},
          {"a refused request", [{:sleep, 600}, error.(400, "x")], false},
          {"no credits", [{:sleep, 600}, error.(402, "out_of_credits")], false},
          {"an answer that broke",
           [{:head, 200, @sse}, {:chunk, @first[name]}, {:sleep, 600}, :close], false}
        ] do
      limit!(1_500)
      # A silent call counts twice: 1,200 at least, and a quick one far less.
      guard!(silent_ms: 300, silent_line_ms: 1_000)
      ScriptedGateway.start!()
      ScriptedGateway.script!(script)
      route = route(name, owner)
      streamed(route)
      assert waits?(route) == waits?, inspect({name, what})
    end
  end

  @tag :capture_log
  test "a full pool does not make the agent wait, nor does a token count", %{owner: owner} do
    limit!(5_000)
    # The pool's wait of 300 ms is long enough to be a silent call.
    guard!(silent_ms: 150, silent_line_ms: 200)

    for name <- [:messages, :responses] do
      holding_gateway!(AgentLlmRelayPool.options(size: 1, pool_timeout: 300))
      [held] = hold!(route(:messages, owner), 1)
      route = route(name, owner)
      assert {ms, %{status: 502}} = timed(fn -> streamed(route) end)
      assert ms >= 300
      refute waits?(route)
      release!(held)
    end

    ScriptedGateway.start!()
    ScriptedGateway.script!([{:sleep, 300}, :close])
    count = route(:count_tokens, owner)
    assert call(count).status == 502
    refute waits?(count)
    # Control: the same end of a call that is to be answered.
    route = route(:messages, owner)
    assert call(route).status == 502
    assert waits?(route)
  end

  @tag :capture_log
  test "an answer in between: the agent does not wait after a second silent call", %{owner: owner} do
    limit!(600)

    for {name, between, waits?} <- [
          {:messages, [], true},
          {:messages, [:messages], false},
          # A token count says nothing about the model.
          {:messages, [:count_tokens], true},
          {:responses, [], true},
          {:responses, [:responses], false}
        ] do
      # The real clock: one silent call is 600 + 600, two in a row 1,200 + 600.
      put_env!(AgentGuard, silent_ms: 100, silent_line_ms: 1_750)
      ScriptedGateway.start!()
      route = route(name, owner)
      ScriptedGateway.script!([:hang])
      assert streamed(route).status == 502
      refute waits?(route)

      ScriptedGateway.script!([{:head, 200, @sse}, {:chunk, @last[name]}, :end])
      for name <- between, do: assert(streamed(%{route | name: name}).status == 200)

      ScriptedGateway.script!([:hang])
      assert streamed(route).status == 502
      assert waits?(route) == waits?, inspect({name, between})
    end
  end
end
