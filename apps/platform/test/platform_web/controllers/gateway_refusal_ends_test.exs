defmodule PlatformWeb.GatewayRefusalEndsTest do
  @moduledoc """
  One gateway refusal is on record for the whole install, and both relays write it:
  an agent's model calls and the transcriber's pieces (task 01a29583). A success
  ends it only if it would have stopped that same call. Here both relays run against
  the real record, with a meeting open.

  Mutants these name:

    * an agent's answer ends every refusal -> "the transcription limit" goes red;
    * a piece ends every refusal, or the agent relay drops `limit`, or a new meeting
      starts stopped by the agents' limit -> "the agents' limit" goes red;
    * no success but its own ends a refusal, or a token count ends one -> "credits"
      goes red;
    * news frees a room the transcription limit stopped, or a piece frees only rooms
      of the recorded refusal -> "another refusal took its place" goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentUsageFixtures

  alias Platform.{Chat, Meetings}
  alias Platform.Hosting.AgentUsage.{Gateway, RelayKey}
  alias Platform.Hosting.GatewayRoute
  alias Platform.Meetings.{Readiness, ServiceState}
  alias PlatformWeb.{AgentLlmRelayController, MeetingSttRelayController}

  @stt_token "refusal-ends-test-#{System.unique_integer([:positive])}"
  @answer ~s(event: message_start\ndata: {"type":"message_start","message":{"id":"m","usage":{"input_tokens":10,"output_tokens":1}}}\n\n) <>
            ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)

  setup context do
    # The agent is made on the stub's install; the calls then use the real record.
    link!()
    {agent, _runtime} = metered_agent!(user!("owner"))
    {:ok, key, agent} = RelayKey.mint(agent)
    on_exit(fn -> Platform.Hosting.AgentGuard.clear(agent.id) end)

    put!(Platform.Hosting.AgentUsage, gateway: Gateway.Live)
    put!(:burrow_cloud_link, url: "https://gw.ends.test", token: "bcl_ends-test-0123")
    put!(:meetings_rendered, %{transcription: "on", stt_primary: "relay"})
    prior = System.get_env("MEETING_AGENT_TOKEN")
    System.put_env("MEETING_AGENT_TOKEN", @stt_token)
    Req.Test.set_req_test_to_shared(context)

    GatewayRoute.reset_cache()

    {:ok, {:stored, _}} =
      GatewayRoute.apply_link(%{
        "agent_credits" => true,
        "gateway" => %{"base_url" => "https://gw.ends.test/v1", "token" => "bgw_ends-test-0123"}
      })

    Readiness.Cache.clear()
    room = room!()

    on_exit(fn ->
      if prior,
        do: System.put_env("MEETING_AGENT_TOKEN", prior),
        else: System.delete_env("MEETING_AGENT_TOKEN")

      GatewayRoute.reset_cache()
      Readiness.Cache.clear()
    end)

    GatewayRoute.subscribe()
    %{key: key, room: room}
  end

  defp put!(key, value) do
    before = Application.fetch_env(:platform, key)
    Application.put_env(:platform, key, value)

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:platform, key, value)
        :error -> Application.delete_env(:platform, key)
      end
    end)
  end

  defp room! do
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "Ends #{n}", slug: "ends-#{n}", kind: "channel"})
    {:ok, room} = Meetings.ensure_room(space.id)
    on_exit(fn -> ServiceState.reset(room.id) end)
    _ = ServiceState.open(room)
    room
  end

  # `:ok`, or what the gateway refuses the call with.
  defp agent!(key, outcome, path \\ "/v1/messages") do
    Req.Test.stub(AgentLlmRelayController, fn conn ->
      if outcome == :ok and path == "/v1/messages",
        do:
          conn
          |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
          |> Plug.Conn.send_resp(200, @answer),
        else: answer(conn, outcome, %{input_tokens: 3})
    end)

    call(key, "/api/agents/llm" <> path, "application/json", outcome, fn ->
      Jason.encode!(%{messages: [%{role: "user", content: "hi"}]})
    end)
  end

  defp piece!(outcome) do
    Req.Test.stub(MeetingSttRelayController, &answer(&1, outcome, %{text: "hello"}))

    call(
      @stt_token,
      "/api/meetings/stt/v1/audio/transcriptions",
      "multipart/form-data; boundary=b",
      outcome,
      fn ->
        "--b\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n\r\nx\r\n--b--\r\n"
      end
    )
  end

  defp answer(conn, :ok, body), do: Req.Test.json(conn, body)

  defp answer(conn, {code, more}, _body),
    do: conn |> Plug.Conn.put_status(402) |> Req.Test.json(%{error: Map.put(more, :code, code)})

  defp call(bearer, path, type, outcome, body) do
    capture_log(fn ->
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> bearer)
        |> put_req_header("content-type", type)
        |> post(path, body.())

      assert conn.status in 200..299 == (outcome == :ok),
             "#{path} #{inspect(outcome)}: #{conn.status} #{conn.resp_body}"
    end)

    # It has heard any news of this call.
    _ = :sys.get_state(ServiceState)
    :ok
  end

  defp limit(which), do: {"monthly_cap_reached", %{mode: "postpaid", limit: which}}

  # {the notice's reason or nil, "back" was said, closed gaps in the transcript}
  defp shown(room) do
    %{transcription: t} = ServiceState.get(room.id)

    closed =
      case Meetings.get_transcript_for_room(room.livekit_room_name) do
        %{segments: segments} -> Enum.count(segments, &(&1["kind"] == "gap"))
        _ -> 0
      end

    {if(t.tier == :down, do: t.reason), t.recovered_at != nil, closed}
  end

  defp news do
    receive do
      :hosting_entitlement -> 1 + news()
    after
      0 -> 0
    end
  end

  test "the transcription limit: agents' answers leave the notice, its one gap and the news alone",
       %{key: key, room: room} do
    piece!(limit("dictation"))
    assert shown(room) == {:monthly_cap_reached, false, 0}
    assert news() == 1
    %{gap: gap} = ServiceState.get(room.id)

    for _ <- 1..3 do
      agent!(key, :ok)
      assert shown(room) == {:monthly_cap_reached, false, 0}
      piece!(limit("dictation"))
    end

    assert news() == 0
    assert ServiceState.get(room.id).gap == gap
    assert %{limit: "dictation"} = GatewayRoute.last_refusal()

    # The limit was raised: the next piece ends it, and that was one gap.
    piece!(:ok)
    assert shown(room) == {nil, true, 1}
    assert GatewayRoute.last_refusal() == nil
    assert news() == 1
  end

  test "the agents' limit: transcribed pieces leave it standing, and no meeting is stopped",
       %{key: key, room: room} do
    agent!(key, limit("agent"))
    assert %{limit: "agent"} = GatewayRoute.last_refusal()
    assert news() == 1

    for _ <- 1..3 do
      piece!(:ok)
      agent!(key, limit("agent"))
    end

    piece!(:ok)
    assert %{limit: "agent"} = GatewayRoute.last_refusal()
    assert news() == 0

    for r <- [room, room!()], do: assert(shown(r) == {nil, false, 0})

    agent!(key, :ok)
    assert GatewayRoute.last_refusal() == nil
    assert news() == 1
  end

  test "credits, an unpaid invoice, auto-reload's limit: either success ends them",
       %{key: key, room: room} do
    refusals = [
      {"out_of_credits", %{}},
      {"insufficient_credits_for_estimate", %{}},
      {"ai_usage_suspended", %{}},
      limit("auto_reload"),
      {"monthly_cap_reached", %{mode: "prepaid"}}
    ]

    for {{code, _} = refusal, n} <- Enum.with_index(refusals, 1) do
      piece!(refusal)
      stopped = {String.to_existing_atom(code), false, n - 1}
      assert shown(room) == stopped

      # Counting tokens is free: it succeeds without credits.
      agent!(key, :ok, "/v1/messages/count_tokens")
      assert shown(room) == stopped
      assert GatewayRoute.last_refusal().code == String.to_existing_atom(code)

      # Quietly: no piece has come through yet.
      agent!(key, :ok)
      assert shown(room) == {nil, false, n}
      assert GatewayRoute.last_refusal() == nil
      assert {code, news()} == {code, 2}
    end

    agent!(key, {"out_of_credits", %{}})
    piece!(:ok)
    assert GatewayRoute.last_refusal() == nil
  end

  test "the transcription limit holds a room when another refusal took its place and ended",
       %{key: key, room: room} do
    piece!(limit("dictation"))
    agent!(key, {"insufficient_credits_for_estimate", %{}})
    agent!(key, :ok)
    assert GatewayRoute.last_refusal() == nil
    assert shown(room) == {:monthly_cap_reached, false, 0}

    piece!(:ok)
    assert shown(room) == {nil, true, 1}
  end

  # Burrow Cloud's answers end what they are about, never a limit.
  test "\"not suspended\" and a credited purchase end no limit", %{room: room} do
    for which <- ["dictation", "agent", "auto_reload"] do
      GatewayRoute.record_refusal(:monthly_cap_reached, %{"limit" => which})

      for state <- ["confirming", "credited"] do
        {:ok, _} =
          GatewayRoute.apply_link(%{
            "agent_credits" => true,
            "ai_usage_suspended" => false,
            "credit_purchase" => %{"id" => "p-" <> which, "state" => state, "age_seconds" => 0}
          })

        assert %{code: :monthly_cap_reached, limit: ^which} = GatewayRoute.last_refusal()
      end
    end

    _ = room
  end
end
