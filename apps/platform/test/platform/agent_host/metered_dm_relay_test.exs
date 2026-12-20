defmodule Platform.AgentHost.MeteredDmRelayTest do
  @moduledoc """
  End to end in core (task 01a290c5 stage 2): a metered Claude Code agent is
  started through the fake host by the real start path; the `brk_` key is
  taken from the env the host received, exactly where Claude Code reads it
  (`ANTHROPIC_API_KEY`), and sent to the relay as Claude Code sends it, in
  `x-api-key` ONLY. The relay answers 200 through the `Req.Test` gateway
  stub, the stub sees one call carrying the install's `bgw_` Bearer (never the
  brk_), and the relay's usage tap settles spend for that agent.

  The key is compared by sha256 prefix and never printed.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentUsageFixtures
  import Platform.AsyncAssertions

  alias Platform.AgentHost
  alias Platform.AgentHost.FakeHost
  alias Platform.Hosting.{AgentGuard, UsageNotices}

  @relay PlatformWeb.AgentLlmRelayController

  @sse """
  event: message_start
  data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"fake-claude","content":[],"usage":{"input_tokens":1000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":1}}}

  event: message_delta
  data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2000}}

  event: message_stop
  data: {"type":"message_stop"}

  """

  setup do
    UsageNotices.reset_throttle()
    on_exit(fn -> UsageNotices.reset_throttle() end)

    link = link!()
    n = System.unique_integer([:positive])
    pid = start_supervised!({FakeHost, name: :"fake_host_dm_relay_#{n}", report_after_ms: 10})
    assert_eventually(fn -> AgentHost.Reconciler.host_pid() == pid end)
    :erlang.trace(pid, true, [:receive, {:tracer, self()}])
    on_exit(fn -> if Process.alive?(pid), do: :erlang.trace(pid, false, [:receive]) end)

    {agent, _runtime} = metered_agent!(user!("owner"), "Relay#{n}")
    on_exit(fn -> AgentGuard.clear(agent.id) end)

    test_pid = self()

    Req.Test.stub(@relay, fn conn ->
      send(test_pid, {:gateway_call, conn.request_path, auth_fp(conn)})

      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
      |> Plug.Conn.send_resp(200, @sse)
    end)

    %{agent: agent, pid: pid, link: link}
  end

  test "the host's ANTHROPIC_API_KEY, sent as x-api-key only, relays through the gateway and taps usage",
       %{agent: agent, pid: pid, link: link} do
    assert AgentHost.start_agent(agent) == :ok

    env =
      receive do
        {:trace, ^pid, :receive, {:agent_host_push, "agent.start", %{"agent_id" => id} = payload}}
        when id == agent.id ->
          payload["env"] || %{}
      after
        3_000 -> flunk("no agent.start reached the fake host")
      end

    refute "ANTHROPIC_AUTH_TOKEN" in Map.keys(env)
    key = env["ANTHROPIC_API_KEY"]
    assert is_binary(key), "the host got no ANTHROPIC_API_KEY"
    assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(agent)) end)

    assert AgentGuard.window_spend(agent.id) == 0

    log =
      capture_log(fn ->
        conn =
          build_conn()
          |> put_req_header("x-api-key", key)
          |> put_req_header("content-type", "application/json")
          |> put_req_header("anthropic-version", "2023-06-01")
          |> post(
            "/api/agents/llm/v1/messages",
            Jason.encode!(%{
              "model" => "claude-opus-4-1",
              "max_tokens" => 1024,
              "stream" => true,
              "messages" => [%{"role" => "user", "content" => "a DM to the agent"}]
            })
          )

        assert get_req_header(conn, "authorization") == []
        assert conn.status == 200
        assert conn.resp_body == @sse
      end)

    gateway_calls = drain()
    assert length(gateway_calls) == 1, "expected exactly one gateway call"
    [{:gateway_call, path, auth}] = gateway_calls
    assert path == "/api/gateway/v1/anthropic/v1/messages"
    assert auth == fp(link.token), "the gateway did not get the install's bgw_ Bearer"
    refute auth == fp(key), "the gateway got the agent's brk_"

    # The usage tap settled the final usage for THIS agent:
    # 1000 in x 3.75 + 2000 out x 18.75 = 41_250 micros = 42 millicredits.
    assert AgentGuard.window_spend(agent.id) == 42

    leaked? = String.contains?(log, key)
    refute leaked?, "the brk_ key reached the log"
  end

  defp drain do
    receive do
      {:gateway_call, _, _} = call -> [call | drain()]
    after
      0 -> []
    end
  end
end
