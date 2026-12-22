defmodule PlatformWeb.AgentLlmRelayTest do
  @moduledoc """
  Core's LLM relay for metered native agents (task 01a22e24 stage 3).

  Token rule: the `bgw_` token is never exposed through any Burrow surface;
  if an agent with root takes it, spend is bounded by the per-install
  monthly limit. Hosted agents have `%burrow-agents NOPASSWD:ALL` (research
  01a22e44); a root agent can read the install's bgw_ or imitate the relay;
  the per-install monthly limit bounds spend.

  The gateway is a `Req.Test` stub with a call counter (every call sends
  `{:gateway_call, ...}` to the test process); the Burrow Cloud link is the
  seam stub `Platform.Hosting.AgentUsage.GatewayStub` (production:
  `Gateway.Live`, step 2's GatewayRoute and CloudLink). Secrets are compared by sha256 prefix only.

  Mutants these name:

    * run the guard after the gateway call -> "a paused agent's call makes
      zero gateway calls" goes red;
    * skip the model rewrite -> "the relay pins the agent's model" and "an
      agent sold Opus 5.5 that asks for Opus 5.6 ..." go red.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentUsageFixtures

  alias Platform.Chat
  alias Platform.Chat.ReplyFailure
  alias Platform.Chat.ReplyFailure.Dedupe
  alias Platform.Hosting.{AgentGuard, UsageNotices}
  alias Platform.Hosting.AgentUsage.{GatewayStub, RelayKey}
  alias Platform.Repo

  @relay PlatformWeb.AgentLlmRelayController

  @sse """
  event: message_start
  data: {"type":"message_start","message":{"id":"msg_1","type":"message","role":"assistant","model":"fake-claude","content":[],"usage":{"input_tokens":1000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":1}}}

  event: content_block_start
  data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

  event: content_block_delta
  data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}

  event: message_delta
  data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2000}}

  event: message_stop
  data: {"type":"message_stop"}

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
    link = link!()
    owner = user!("owner")
    {agent, _} = metered_agent!(owner, "Ada")
    {:ok, key, agent} = RelayKey.mint(agent)
    on_exit(fn -> AgentGuard.clear(agent.id) end)
    gateway_answers(fn conn -> sse(conn) end)
    %{agent: agent, key: key, link: link}
  end

  # The gateway stub: counts every call to the test process, then answers.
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

  defp sse(conn) do
    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
    |> Plug.Conn.send_resp(200, @sse)
  end

  defp refusal(code, status, extra \\ %{}) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(%{error: Map.put(extra, :code, code)}))
    end
  end

  defp post_messages(conn, key, body \\ nil) do
    body =
      body ||
        %{
          "model" => "claude-opus-4-1",
          "max_tokens" => 1024,
          "stream" => true,
          "messages" => [%{"role" => "user", "content" => "hi"}]
        }

    conn
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("anthropic-version", "2023-06-01")
    |> post("/api/agents/llm/v1/messages", Jason.encode!(body))
  end

  defp calls do
    receive do
      {:gateway_call, _, _, _, _} = call -> [call | calls()]
    after
      0 -> []
    end
  end

  # A message the agent was answering, remembered as its pending delivery.
  defp pending_message!(agent) do
    {:ok, space} =
      Chat.create_space(%{
        name: "Relay",
        slug: "relay-#{System.unique_integer([:positive])}",
        kind: "channel"
      })

    {:ok, person} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: "Alice",
        joined_at: DateTime.utc_now()
      })

    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: person.id,
        content_type: "text",
        content: "hello there"
      })

    :ok = Dedupe.put_pending(agent.id, %{message_id: message.id, agent_participant_id: nil})
    {space, message}
  end

  defp notices(space) do
    space.id |> Chat.list_messages(limit: 100) |> Enum.filter(&ReplyFailure.notice?/1)
  end

  describe "a metered agent's call" do
    test "streams through with the bgw_ token and its agent ref, tapping usage for the guard",
         %{conn: conn, agent: agent, key: key, link: link} do
      log =
        capture_log(fn ->
          conn = post_messages(conn, key)
          assert conn.status == 200
          assert conn.resp_body == @sse
          assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
        end)

      assert [{:gateway_call, "/api/gateway/v1/anthropic/v1/messages", auth, [ref], _body}] =
               calls()

      assert auth == fp(link.token)
      assert ref == agent.id

      # Settled on the FINAL message_delta usage: 1000 in x 3.75 + 2000 out x
      # 18.75 = 41_250 micros = 42 millicredits (message_start's output
      # count of 1 would give 4).
      assert AgentGuard.window_spend(agent.id) == 42

      # The bgw_ token reached only the outbound header.
      refute log =~ link.token
      refute log =~ "bgw_"
    end

    test "the relay pins the agent's model", %{conn: conn, key: key} do
      _ = post_messages(conn, key)
      assert [{:gateway_call, _, _, _, body}] = calls()
      assert %{"model" => "fake-claude", "max_tokens" => 1024} = Jason.decode!(body)

      gateway_answers(fn conn -> Req.Test.json(conn, %{"input_tokens" => 12}) end)

      conn =
        build_conn()
        |> put_req_header("x-api-key", key)
        |> put_req_header("content-type", "application/json")
        |> post(
          "/api/agents/llm/v1/messages/count_tokens",
          Jason.encode!(%{"model" => "claude-haiku", "messages" => []})
        )

      assert json_response(conn, 200) == %{"input_tokens" => 12}

      assert [{:gateway_call, "/api/gateway/v1/anthropic/v1/messages/count_tokens", _, _, body}] =
               calls()

      assert Jason.decode!(body)["model"] == "fake-claude"
    end

    # Task 01a29a85: Claude Code 2.1.354's own Opus is 5.6, which is not sold.
    # The start env names the sold model under every alias; this is what holds
    # when a request asks for another model anyway.
    test "an agent sold Opus 5.5 that asks for Opus 5.6 reaches the gateway as Opus 5.5",
         %{conn: conn, agent: agent, key: key} do
      agent
      |> Ecto.Changeset.change(
        metadata: put_in(agent.metadata, ["usage", "model"], "claude-opus-5-5")
      )
      |> Platform.Repo.update!()

      conn =
        post_messages(conn, key, %{
          "model" => "claude-opus-5-6",
          "max_tokens" => 1024,
          "stream" => true,
          "messages" => [%{"role" => "user", "content" => "hi"}]
        })

      assert conn.status == 200
      assert [{:gateway_call, _, _, _, body}] = calls()
      assert Jason.decode!(body)["model"] == "claude-opus-5-5"
    end

    test "a non-streamed answer's usage is tapped too", %{conn: conn, agent: agent, key: key} do
      gateway_answers(fn conn ->
        Req.Test.json(conn, %{
          "type" => "message",
          "content" => [],
          "usage" => %{"input_tokens" => 2000, "output_tokens" => 1000}
        })
      end)

      conn = post_messages(conn, key, %{"model" => "x", "max_tokens" => 10, "messages" => []})
      assert %{"type" => "message"} = json_response(conn, 200)
      # 2000 x 3.75 + 1000 x 18.75 = 26_250 micros = 27 millicredits
      assert AgentGuard.window_spend(agent.id) == 27
    end
  end

  describe "the guard" do
    test "a paused agent's call makes zero gateway calls", %{conn: conn, agent: agent, key: key} do
      {space, _message} = pending_message!(agent)
      {:ok, _} = AgentGuard.trip(agent, "spend")

      conn = post_messages(conn, key)

      assert %{"type" => "error", "error" => %{"type" => "permission_error", "message" => msg}} =
               json_response(conn, 403)

      assert msg =~ "paused"
      assert calls() == []
      assert [%{metadata: %{"cause" => "agent_paused"}}] = notices(space)

      # Positive control: once resumed, the same call reaches the gateway.
      {:ok, _} = AgentGuard.resume(Platform.TenancyFixtures.root_admin!(), Repo.reload!(agent))
      assert build_conn() |> post_messages(key) |> Map.get(:status) == 200
      assert [_] = calls()
    end

    test "the call that trips the request cap makes zero gateway calls", %{conn: conn, key: key} do
      Application.put_env(:platform, AgentGuard, max_requests_per_min: 1)

      assert post_messages(conn, key).status == 200
      assert [_] = calls()

      assert build_conn() |> post_messages(key) |> json_response(403)
      assert calls() == []
    end

    test "spend past the window pauses; the next call makes zero gateway calls",
         %{conn: conn, agent: agent, key: key} do
      Application.put_env(:platform, AgentGuard, max_millicredits: 50)

      assert post_messages(conn, key).status == 200
      assert post_messages(build_conn(), key).status == 200
      assert length(calls()) == 2
      assert AgentGuard.paused?(Repo.reload!(agent))

      assert post_messages(build_conn(), key).status == 403
      assert calls() == []
    end
  end

  describe "refusals" do
    test "monthly_cap_reached: an Anthropic-shaped 402 for the harness and ONE chat line",
         %{conn: conn, agent: agent, key: key} do
      {space, _message} = pending_message!(agent)
      gateway_answers(refusal("monthly_cap_reached", 402, %{mode: "postpaid"}))

      conn = post_messages(conn, key)

      assert %{"type" => "error", "error" => %{"type" => "billing_error", "message" => msg}} =
               json_response(conn, 402)

      assert msg =~ "monthly agent usage limit"
      assert [_] = calls()
      assert GatewayStub.refusals() == [{:monthly_cap_reached, %{"mode" => "postpaid"}}]

      assert [notice] = notices(space)
      assert notice.metadata["cause"] == "monthly_cap_reached"
      assert notice.metadata["agent_id"] == agent.id

      # The harness retries: still one line.
      assert post_messages(build_conn(), key).status == 402
      assert [_] = notices(space)
    end

    test "every gateway refusal code maps to its chat cause", %{agent: agent, key: key} do
      for {code, status, type, cause} <- [
            {"out_of_credits", 402, "billing_error", "out_of_credits"},
            {"insufficient_credits_for_estimate", 402, "billing_error", "out_of_credits"},
            {"ai_usage_suspended", 403, "permission_error", "agent_usage_off"},
            {"price_not_configured", 404, "not_found_error", "price_not_configured"},
            {"gateway_provider_unavailable", 503, "api_error", "gateway_provider_unavailable"}
          ] do
        Platform.Chat.ReplyFailure.Dedupe.reset()
        {space, _} = pending_message!(agent)
        gateway_answers(refusal(code, status))

        conn = post_messages(build_conn(), key)
        assert %{"error" => %{"type" => ^type}} = json_response(conn, status), code
        assert [%{metadata: %{"cause" => ^cause}}] = notices(space), code
      end
    end

    test "reload_card_declined is never a refusal: a non-refusal error passes through",
         %{conn: conn, agent: agent, key: key} do
      {space, _} = pending_message!(agent)

      gateway_answers(fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          400,
          ~s({"type":"error","error":{"type":"invalid_request_error","message":"max_tokens: required"}})
        )
      end)

      conn = post_messages(conn, key)
      assert %{"error" => %{"type" => "invalid_request_error"}} = json_response(conn, 400)
      assert notices(space) == []
      assert GatewayStub.refusals() == []
    end

    test "agent usage off: an unlinked or suspended install refuses with zero gateway calls",
         %{agent: agent, key: key} do
      for state <- [%{linked: false}, %{ai_usage_suspended: true}, %{agent_credits: false}] do
        Platform.Chat.ReplyFailure.Dedupe.reset()
        GatewayStub.set(Map.merge(GatewayStub.linked(), state))
        {space, _} = pending_message!(agent)

        conn = post_messages(build_conn(), key)
        assert %{"error" => %{"type" => "permission_error"}} = json_response(conn, 403)
        assert calls() == []
        assert [%{metadata: %{"cause" => "agent_usage_off"}}] = notices(space)
      end
    end
  end

  describe "authentication" do
    test "no key, a wrong key or a non-metered agent's key is 401, with no gateway call",
         %{conn: conn, key: key} do
      assert conn
             |> put_req_header("content-type", "application/json")
             |> post("/api/agents/llm/v1/messages", "{}")
             |> json_response(401)

      assert %{"error" => %{"type" => "authentication_error"}} =
               build_conn()
               |> post_messages("brk_" <> String.duplicate("x", 43))
               |> json_response(401)

      # A key whose agent is no longer metered stops working.
      {:ok, agent} = RelayKey.verify(key)

      key_id = agent.metadata["usage"]["key_id"]

      agent
      |> Platform.Agents.Agent.changeset(%{metadata: %{"usage" => %{"key_id" => key_id}}})
      |> Repo.update!()

      assert build_conn() |> post_messages(key) |> json_response(401)
      assert calls() == []
    end

    test "GET /v1/models answers the agent's own model, with no gateway call", %{key: key} do
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> key)
        |> get("/api/agents/llm/v1/models")

      assert %{"data" => [%{"id" => "fake-claude", "type" => "model"}]} = json_response(conn, 200)
      assert calls() == []

      assert build_conn()
             |> put_req_header("authorization", "Bearer brk_nope")
             |> get("/api/agents/llm/v1/models")
             |> json_response(401)
    end
  end

  # Task 01a290c5: Anthropic SDKs send the key as `x-api-key`, not Bearer.
  # Mutant: drop the `{_, [key | _]}` clause in authenticate/1 -> (a), (b)
  # and (d) go red.
  describe "x-api-key auth on every Anthropic route" do
    defp x_api_key_conn(key) do
      build_conn()
      |> put_req_header("x-api-key", key)
      |> put_req_header("content-type", "application/json")
      |> put_req_header("anthropic-version", "2023-06-01")
    end

    @body %{
      "model" => "claude-opus-4-1",
      "max_tokens" => 1024,
      "stream" => true,
      "messages" => [%{"role" => "user", "content" => "hi"}]
    }

    test "(a) messages with only x-api-key streams; the gateway sees the bgw_ Bearer, never the brk_",
         %{key: key, link: link} do
      log =
        capture_log(fn ->
          conn = x_api_key_conn(key) |> post("/api/agents/llm/v1/messages", Jason.encode!(@body))
          assert get_req_header(conn, "authorization") == []
          assert conn.status == 200
          assert conn.resp_body == @sse
        end)

      assert [{:gateway_call, "/api/gateway/v1/anthropic/v1/messages", auth, _, _}] = calls()
      assert auth == fp(link.token)
      refute auth == fp(key)
      refute log =~ key
    end

    test "(b) models with only x-api-key answers the agent's model", %{key: key} do
      log =
        capture_log(fn ->
          conn = x_api_key_conn(key) |> get("/api/agents/llm/v1/models")

          assert %{"data" => [%{"id" => "fake-claude", "type" => "model"}]} =
                   json_response(conn, 200)
        end)

      assert calls() == []
      refute log =~ key
    end

    test "(c) a wrong or revoked x-api-key is 401 authentication_error, with no gateway call",
         %{agent: agent, key: key} do
      log =
        capture_log(fn ->
          wrong = "brk_" <> String.duplicate("x", 43)

          for path <- ["/api/agents/llm/v1/messages", "/api/agents/llm/v1/messages/count_tokens"] do
            assert %{"error" => %{"type" => "authentication_error"}} =
                     x_api_key_conn(wrong)
                     |> post(path, Jason.encode!(@body))
                     |> json_response(401)
          end

          assert %{"error" => %{"type" => "authentication_error"}} =
                   x_api_key_conn(wrong) |> get("/api/agents/llm/v1/models") |> json_response(401)

          # Positive control, then revoke: the same key stops working.
          assert x_api_key_conn(key) |> get("/api/agents/llm/v1/models") |> json_response(200)
          :ok = RelayKey.revoke(agent)

          assert %{"error" => %{"type" => "authentication_error"}} =
                   x_api_key_conn(key)
                   |> post("/api/agents/llm/v1/messages", Jason.encode!(@body))
                   |> json_response(401)
        end)

      assert calls() == []
      refute log =~ key
    end

    test "(d) authorization: Basic plus a valid x-api-key authenticates via x-api-key",
         %{key: key, link: link} do
      log =
        capture_log(fn ->
          conn =
            x_api_key_conn(key)
            |> put_req_header("authorization", "Basic " <> Base.encode64("user:pass"))
            |> post("/api/agents/llm/v1/messages", Jason.encode!(@body))

          assert conn.status == 200
        end)

      assert [{:gateway_call, _, auth, _, _}] = calls()
      assert auth == fp(link.token)
      refute log =~ key
    end

    # Stage 3's real Claude Code smoke asserts on this debug line. Mutant:
    # swap the `via` labels in authenticate/1 -> this goes red.
    test "the debug log names which header carried the key, never the key",
         %{agent: agent, key: key} do
      # Global, as sign_in_admin_test and mobile_test do: this module is async: false.
      previous = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: previous) end)

      log =
        capture_log([level: :debug], fn ->
          x_api_key_conn(key) |> post("/api/agents/llm/v1/messages", Jason.encode!(@body))

          build_conn()
          |> put_req_header("authorization", "Bearer " <> key)
          |> get("/api/agents/llm/v1/models")
        end)

      assert log =~
               "authenticated via=x-api-key agent=#{agent.id} path=/api/agents/llm/v1/messages"

      assert log =~ "authenticated via=bearer agent=#{agent.id} path=/api/agents/llm/v1/models"
      refute log =~ key
    end
  end

  describe "stage 5" do
    test "a gateway error not in Anthropic's shape reaches the harness in it", %{
      conn: conn,
      key: key
    } do
      gateway_answers(fn conn ->
        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(502, ~s({"error":{"code":"provider_error"}}))
      end)

      assert %{"type" => "error", "error" => %{"type" => "api_error", "message" => _}} =
               conn |> post_messages(key) |> json_response(502)
    end

    test "the guard prices spend at the model's own micros_per_credit", %{
      conn: conn,
      agent: agent,
      key: key
    } do
      models =
        update_in(models_body(), ["models"], fn [first | rest] ->
          [Map.put(first, "micros_per_credit", 100_000) | rest]
        end)

      Req.Test.stub(Platform.Hosting.AgentUsage, fn conn ->
        case conn.request_path do
          "/api/gateway/v1/models" -> Req.Test.json(conn, models)
          _ -> Req.Test.json(conn, %{"used_pct" => 0})
        end
      end)

      Platform.Hosting.AgentUsage.reset_cache()
      assert post_messages(conn, key).status == 200
      # 41_250 micros at 100_000 micros a credit = 412.5 -> 413 millicredits.
      assert AgentGuard.window_spend(agent.id) == 413
    end
  end
end
