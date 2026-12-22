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
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentGuardFixtures
  import Platform.AgentUsageFixtures
  import Platform.WaitingMessageFixtures

  alias Platform.Chat.ReplyFailure.Dedupe
  alias Platform.Hosting.{AgentGuard, GatewayRoute, UsageNotices}
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Repo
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
    def run(_request), do: Process.get(__MODULE__).()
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
end
