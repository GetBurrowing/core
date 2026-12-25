defmodule PlatformWeb.AgentLlmRelayResponsesTest do
  @moduledoc """
  Core's LLM relay, OpenAI Responses route for metered Codex agents (task
  01a22e45 stage 3): `POST /api/agents/llm/openai/v1/responses`.

  Token rule: the `bgw_` token is never exposed through any Burrow surface;
  if an agent with root takes it, spend is bounded by the per-install
  monthly limit. Remaining hole, not closed here: hosted agents have
  `%burrow-agents NOPASSWD:ALL` (research 01a22e44, which does not gate
  this); a root agent can read the install's bgw_ or imitate the relay; the
  per-install monthly limit bounds spend.

  The gateway is a `Req.Test` stub with a call counter (every call sends
  `{:gateway_call, ...}` to the test process). Secrets are compared by
  sha256 prefix only.

  Refusals (task 01a22e45 stage 5): Codex gets a clean, EMPTY completed
  turn (HTTP 200 SSE `response.created` + `response.completed`, no output,
  zero usage), never an HTTP error: Codex retried an error 5 times and then
  burrow-cli's bridge posted the failed turn's error text, relay URL and
  request id in the agent's own voice.

  Mutants these name:

    * answer a refusal with the OpenAI-shaped HTTP error again -> "a
      refused metered Responses call is a clean empty turn and posts ONE
      chat line" goes red;

    * check the guard or the limit after the gateway call -> "a paused or
      limited codex agent makes zero gateway calls" goes red;
    * skip the model pin -> "the responses relay pins the agent's model"
      goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentUsageFixtures
  import Platform.WaitingMessageFixtures

  alias Platform.Chat.ReplyFailure.Dedupe
  alias Platform.Hosting.{AgentGuard, UsageNotices}
  alias Platform.Hosting.AgentUsage.{GatewayStub, RelayKey}
  alias Platform.Repo

  @relay PlatformWeb.AgentLlmRelayController
  @path "/api/agents/llm/openai/v1/responses"
  @gateway_path "/api/gateway/v1/openai/v1/responses"

  # A Responses stream: usage only on the terminal event. input 10_000 of
  # which 4_000 cached, output 2_000.
  @sse """
  event: response.created
  data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress"}}

  event: response.output_text.delta
  data: {"type":"response.output_text.delta","delta":"pong"}

  event: response.completed
  data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","usage":{"input_tokens":10000,"input_tokens_details":{"cached_tokens":4000},"output_tokens":2000,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":12000}}}

  """

  setup do
    previous = Application.get_env(:platform, AgentGuard)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, AgentGuard, previous),
        else: Application.delete_env(:platform, AgentGuard)

      UsageNotices.reset_throttle()
    end)

    UsageNotices.reset_throttle()
    link = link_codex!()
    owner = user!("owner")
    {agent, runtime} = metered_codex_agent!(owner, "Gpt")
    assert runtime.harness == "codex"
    {:ok, key, agent} = RelayKey.mint(agent)
    on_exit(fn -> AgentGuard.clear(agent.id) end)
    gateway_answers(fn conn -> sse(conn, @sse) end)
    %{agent: agent, key: key, link: link, owner: owner}
  end

  defp gateway_answers(answer) do
    test_pid = self()

    Req.Test.stub(@relay, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      send(
        test_pid,
        {:gateway_call, conn.request_path, auth_fp(conn),
         Plug.Conn.get_req_header(conn, "x-burrow-agent-ref"), body}
      )

      answer.(conn)
    end)
  end

  defp sse(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
    |> Plug.Conn.send_resp(200, body)
  end

  defp refusal(code, status, extra \\ %{}) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(%{error: Map.put(extra, :code, code)}))
    end
  end

  # What codex 0.162.0 sends (measured: agent-host
  # test/fixtures/codex-relay-0.162.0.txt), minus the input text.
  defp codex_body(overrides \\ %{}) do
    Map.merge(
      %{
        "model" => "gpt-something-else",
        "stream" => true,
        "store" => true,
        "input" => [%{"type" => "message", "role" => "user", "content" => "hi"}],
        "tools" => [],
        "tool_choice" => "auto",
        "parallel_tool_calls" => false,
        "include" => [],
        "prompt_cache_key" => "k"
      },
      overrides
    )
  end

  defp post_responses(conn, key, body \\ nil) do
    conn
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", "application/json")
    |> post(@path, Jason.encode!(body || codex_body()))
  end

  defp calls do
    receive do
      {:gateway_call, _, _, _, _} = call -> [call | calls()]
    after
      0 -> []
    end
  end

  # A request that carries `message`, as the bridge hands it to Codex.
  defp carrying(message) do
    codex_body(%{
      "input" => [%{"type" => "message", "role" => "user", "content" => channel_tag(message)}]
    })
  end

  describe "a metered codex agent's call" do
    test "streams through to the gateway's Responses route with the bgw_ and its agent ref, tapping usage",
         %{conn: conn, agent: agent, key: key, link: link} do
      log =
        capture_log(fn ->
          conn = post_responses(conn, key)
          assert conn.status == 200
          assert conn.resp_body == @sse
          assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
        end)

      assert [{:gateway_call, @gateway_path, auth, [ref], _body}] = calls()
      assert auth == fp(link.token)
      assert ref == agent.id

      # response.completed usage at fake-gpt's marked-up prices:
      # 6_000 x 1.25 + 4_000 cached x 0.125 + 2_000 x 5.00 = 18_000 micros
      # = 18 millicredits (pricing the cached part at the input price would
      # give 20).
      assert AgentGuard.window_spend(agent.id) == 18

      refute log =~ link.token
      refute log =~ "bgw_"
      refute log =~ key
    end

    test "the responses relay pins the agent's model", %{conn: conn, key: key} do
      _ = post_responses(conn, key)
      assert [{:gateway_call, @gateway_path, _, _, body}] = calls()
      body = Jason.decode!(body)
      assert body["model"] == "fake-gpt"
      # store is forced false; the rest goes as Codex wrote it.
      assert body["store"] == false
      assert body["stream"] == true
      assert body["prompt_cache_key"] == "k"
      refute Map.has_key?(body, "previous_response_id")
    end

    # Mutant: drop `response.incomplete` from the usage tap -> this goes red.
    test "response.incomplete streams add up until the spend limit pauses the agent",
         %{agent: agent, key: key} do
      Application.put_env(:platform, AgentGuard, max_millicredits: 40)
      gateway_answers(fn conn -> sse(conn, String.replace(@sse, "completed", "incomplete")) end)

      # 18 millicredits each, as in the first test: 18, 36, then 54.
      for spent <- [18, 36] do
        assert build_conn() |> post_responses(key) |> Map.get(:status) == 200
        assert AgentGuard.window_spend(agent.id) == spent
        refute AgentGuard.paused?(Repo.reload!(agent))
      end

      assert build_conn() |> post_responses(key) |> Map.get(:status) == 200
      assert %{"paused_reason" => "spend"} = Repo.reload!(agent).metadata["usage"]
      assert length(calls()) == 3

      assert_clean_empty_turn(build_conn() |> post_responses(key))
      assert calls() == []
    end

    test "previous_response_id is refused 400 with zero gateway calls", %{conn: conn, key: key} do
      conn = post_responses(conn, key, codex_body(%{"previous_response_id" => "resp_0"}))

      assert %{"error" => %{"type" => "invalid_request_error", "code" => code}} =
               json_response(conn, 400)

      assert code == "previous_response_id_unsupported"
      assert calls() == []

      # A null previous_response_id is no reference: it goes through.
      assert build_conn()
             |> post_responses(key, codex_body(%{"previous_response_id" => nil}))
             |> Map.get(:status) == 200

      assert [_] = calls()
    end

    # Task 01a2adac. Above the gateway's 25 MB the gateway answers, and its answer makes
    # Codex shorten the thread; above this relay's own limit the relay says the same.
    # Tried with the real Codex 0.162.0: a 413 silences it for good.
    test "a thread that is too large: Codex is told that its context is full", %{
      agent: agent,
      key: key
    } do
      thread = fn megabytes ->
        content = String.duplicate("a", megabytes * 1024 * 1024)
        codex_body(%{"input" => [%{"type" => "message", "role" => "user", "content" => content}]})
      end

      # A real client says how long its body is, a test's doesn't.
      with_length = fn megabytes ->
        put_req_header(build_conn(), "content-length", "#{megabytes * 1024 * 1024 + 500}")
      end

      told = ~s(event: response.failed\ndata: {"type":"response.failed"}\n\n)

      # `Req.Test` parses what it is sent, and refuses to above 8 MB.
      options = Application.get_env(:platform, :agent_llm_relay_req_options)
      on_exit(fn -> Application.put_env(:platform, :agent_llm_relay_req_options, options) end)

      Application.put_env(:platform, :agent_llm_relay_req_options,
        adapter: fn request ->
          send(self(), {:sent, byte_size(request.body)})

          response =
            Req.Response.new(status: 200, headers: [{"content-type", "text/event-stream"}])

          {:cont, result} = request.into.({:data, told}, {request, response})
          result
        end
      )

      conn = post_responses(with_length.(33), key, thread.(33))
      assert {conn.status, conn.resp_body} == {200, told}
      assert_received {:sent, bytes} when bytes > 33 * 1024 * 1024

      conn = post_responses(with_length.(61), key, thread.(61))
      assert conn.status == 200
      assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")

      assert [
               {"response.created", %{"status" => "in_progress", "id" => id}},
               {"response.failed",
                %{
                  "status" => "failed",
                  "id" => id,
                  "error" => %{"code" => "context_length_exceeded", "message" => _}
                }}
             ] =
               for(
                 event <- String.split(conn.resp_body, "\n\n", trim: true),
                 ["event: " <> type, "data: " <> data] = String.split(event, "\n"),
                 %{"type" => ^type, "response" => response} = Jason.decode!(data),
                 do: {type, response}
               )

      refute_received {:sent, _}
      assert AgentGuard.window_spend(agent.id) == 0
    end

    test "a non-streamed answer's usage is tapped too", %{conn: conn, agent: agent, key: key} do
      gateway_answers(fn conn ->
        Req.Test.json(conn, %{
          "object" => "response",
          "output" => [],
          "usage" => %{"input_tokens" => 2_000, "output_tokens" => 1_000}
        })
      end)

      conn = post_responses(conn, key, codex_body(%{"stream" => false}))
      assert %{"object" => "response"} = json_response(conn, 200)
      # 2_000 x 1.25 + 1_000 x 5.00 = 7_500 micros = 8 millicredits
      assert AgentGuard.window_spend(agent.id) == 8
    end

    test "an OpenRouter row's reported cost feeds the guard when it exceeds the token estimate",
         %{owner: owner} do
      {agent, runtime} = metered_codex_agent!(owner, "Lab", "fakelab/fake-model")
      assert runtime.harness == "codex"
      {:ok, key, agent} = RelayKey.mint(agent)
      on_exit(fn -> AgentGuard.clear(agent.id) end)

      gateway_answers(fn conn ->
        sse(conn, """
        data: {"type":"response.completed","response":{"id":"r","usage":{"input_tokens":1000,"output_tokens":100,"cost":0.05}}}

        """)
      end)

      assert build_conn() |> post_responses(key) |> Map.get(:status) == 200
      assert [{:gateway_call, @gateway_path, _, _, body}] = calls()
      assert Jason.decode!(body)["model"] == "fakelab/fake-model"
      # cost $0.05 = 50_000 micros = 50 millicredits (tokens alone: 1).
      assert AgentGuard.window_spend(agent.id) == 50
    end

    test "Codex's WebSocket try (GET /responses) is a plain 404, never a gateway call",
         %{conn: conn, key: key} do
      conn =
        conn
        |> put_req_header("authorization", "Bearer " <> key)
        |> put_req_header("upgrade", "websocket")
        |> get(@path)

      assert conn.status == 404

      assert calls() == []
    end
  end

  # A refusal as Codex 0.162.0 must see it: 200, SSE, response.created then
  # response.completed with no output and zero usage, and nothing a person
  # could read (no relay URL, no request id, no error text).
  defp assert_clean_empty_turn(conn) do
    assert conn.status == 200
    assert [type | _] = get_resp_header(conn, "content-type")
    assert type =~ "text/event-stream"

    events =
      conn.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.map(fn block ->
        [event_line, data_line] = String.split(block, "\n")
        assert "event: " <> event = event_line
        assert "data: " <> json = data_line
        data = Jason.decode!(json)
        assert data["type"] == event
        data
      end)

    assert Enum.map(events, & &1["type"]) == ["response.created", "response.completed"]
    completed = List.last(events)["response"]
    assert is_binary(completed["id"]) and completed["id"] != ""
    assert completed["status"] == "completed"
    assert completed["output"] == []

    assert %{"input_tokens" => 0, "output_tokens" => 0, "total_tokens" => 0} =
             completed["usage"]

    refute Map.has_key?(completed, "end_turn")
    refute conn.resp_body =~ "http"
    refute conn.resp_body =~ ~r/request.?id/i
    refute conn.resp_body =~ "error"
    events
  end

  describe "the guard and the limit" do
    test "a paused or limited codex agent makes zero gateway calls",
         %{conn: conn, agent: agent, key: key} do
      # Paused.
      {space, message} = waiting_message!(agent)
      {:ok, _} = AgentGuard.trip(agent, "spend")

      conn = post_responses(conn, key, carrying(message))

      assert_clean_empty_turn(conn)
      assert calls() == []
      assert [%{metadata: %{"cause" => "agent_paused"}}] = notices(space)

      # Positive control: once resumed, the same call reaches the gateway.
      {:ok, _} = AgentGuard.resume(Platform.TenancyFixtures.root_admin!(), Repo.reload!(agent))
      assert build_conn() |> post_responses(key) |> Map.get(:status) == 200
      assert [_] = calls()

      # The call that trips the request cap.
      Application.put_env(:platform, AgentGuard, max_requests_per_min: 1)
      AgentGuard.clear(agent.id)
      assert build_conn() |> post_responses(key) |> Map.get(:status) == 200
      assert [_] = calls()
      assert_clean_empty_turn(build_conn() |> post_responses(key))
      assert calls() == []
      Application.delete_env(:platform, AgentGuard)
      {:ok, _} = AgentGuard.resume(Platform.TenancyFixtures.root_admin!(), Repo.reload!(agent))
      AgentGuard.clear(agent.id)

      # Agent usage off (unlinked, suspended, credits off): limited at the
      # install, zero gateway calls.
      for state <- [%{linked: false}, %{ai_usage_suspended: true}, %{agent_credits: false}] do
        Dedupe.reset()
        GatewayStub.set(Map.merge(GatewayStub.linked(), state))
        {space, message} = waiting_message!(agent)

        conn = post_responses(build_conn(), key, carrying(message))

        assert_clean_empty_turn(conn)
        assert calls() == []
        assert [%{metadata: %{"cause" => "agent_usage_off"}}] = notices(space)
      end
    end
  end

  describe "refusals" do
    test "a refused metered Responses call is a clean empty turn and posts ONE chat line",
         %{conn: conn, agent: agent, key: key} do
      {space, message} = waiting_message!(agent)

      gateway_answers(
        refusal("monthly_cap_reached", 402, %{
          mode: "prepaid",
          provider: "openai",
          provider_label: "OpenAI"
        })
      )

      conn = post_responses(conn, key, carrying(message))

      assert_clean_empty_turn(conn)
      assert [_] = calls()
      assert GatewayStub.refusals() == [{:monthly_cap_reached, %{"mode" => "prepaid"}}]

      assert [notice] = notices(space)
      assert notice.metadata["cause"] == "monthly_cap_reached"
      assert notice.metadata["agent_id"] == agent.id

      # A second call (no retry is expected now, but any later call) still
      # posts no second line and is still a clean turn.
      assert_clean_empty_turn(post_responses(build_conn(), key, carrying(message)))
      assert [_] = notices(space)
    end

    test "a refusal that names the provider stores provider_label with the cause; one that does not stores none",
         %{agent: agent, key: key} do
      {space, message} = waiting_message!(agent)

      gateway_answers(
        refusal("gateway_provider_unavailable", 503, %{
          provider: "openrouter",
          provider_label: "OpenRouter"
        })
      )

      conn = post_responses(build_conn(), key, carrying(message))

      assert_clean_empty_turn(conn)

      assert [notice] = notices(space)
      assert notice.metadata["cause"] == "gateway_provider_unavailable"
      assert notice.metadata["usage"]["provider_label"] == "OpenRouter"
      assert notice.metadata["usage"]["provider"] == "openrouter"
      # Stage 4: the posted record names the provider.
      assert notice.content =~ "can't reply right now: OpenRouter's model service is down."

      Dedupe.reset()
      {space, message} = waiting_message!(agent)
      gateway_answers(refusal("gateway_provider_unavailable", 503))
      assert_clean_empty_turn(post_responses(build_conn(), key, carrying(message)))
      assert [notice] = notices(space)
      assert notice.metadata["cause"] == "gateway_provider_unavailable"
      refute Map.has_key?(notice.metadata["usage"] || %{}, "provider_label")
      assert notice.content =~ "can't reply right now: the model service is down."
    end

    test "every gateway refusal code maps to its chat cause", %{agent: agent, key: key} do
      for {code, status, cause} <- [
            {"out_of_credits", 402, "out_of_credits"},
            {"insufficient_credits_for_estimate", 402, "out_of_credits"},
            {"ai_usage_suspended", 403, "agent_usage_off"},
            {"price_not_configured", 404, "price_not_configured"},
            {"gateway_provider_unavailable", 503, "gateway_provider_unavailable"}
          ] do
        Dedupe.reset()
        {space, message} = waiting_message!(agent)
        gateway_answers(refusal(code, status))

        conn = post_responses(build_conn(), key, carrying(message))

        assert_clean_empty_turn(conn)

        assert [%{metadata: %{"cause" => ^cause}}] = notices(space), code
      end
    end

    test "a non-refusal gateway error passes through, with no chat line", %{
      agent: agent,
      key: key
    } do
      {space, message} = waiting_message!(agent)

      gateway_answers(fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          400,
          ~s({"error":{"code":"invalid_request","message":"bad input"}})
        )
      end)

      conn = post_responses(build_conn(), key, carrying(message))
      assert %{"error" => %{"code" => "invalid_request"}} = json_response(conn, 400)
      assert notices(space) == []
    end
  end

  describe "authentication and harness" do
    test "no key or a wrong key is 401 in OpenAI's shape, with no gateway call", %{conn: conn} do
      assert %{"error" => %{"code" => "invalid_api_key"}} =
               conn
               |> put_req_header("content-type", "application/json")
               |> post(@path, "{}")
               |> json_response(401)

      assert build_conn()
             |> post_responses("brk_" <> String.duplicate("x", 43))
             |> json_response(401)

      assert calls() == []
    end

    test "a metered Claude Code agent's key cannot use the Responses route", %{owner: owner} do
      {claude, runtime} = metered_agent!(owner, "Ada")
      assert runtime.harness == "claude_code"
      {:ok, claude_key, _} = RelayKey.mint(claude)

      assert %{"error" => %{"code" => "wrong_route"}} =
               build_conn() |> post_responses(claude_key) |> json_response(403)

      assert calls() == []
    end
  end
end
