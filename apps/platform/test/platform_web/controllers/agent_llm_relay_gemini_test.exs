defmodule PlatformWeb.AgentLlmRelayGeminiTest do
  @moduledoc """
  Core's LLM relay, Google generateContent route for metered Gemini agents
  (task 01a29ad3 stage 4):
  `POST /api/agents/llm/google/v1beta/models/<model>:streamGenerateContent`.

  What the engine does with each answer was measured with pi 1.7.0 and
  burrow-cli's bridge, and is why these tests count requests: a 429 or a 5xx is
  sent 4 times and then "I can't reach my model right now." is posted; any other
  4xx is sent once, with the same line; the empty turn is sent once and nothing
  is posted.

  Mutants these name:

    * forward the path's model -> "the agent's own model is what is asked for";
    * answer a refusal with its HTTP status -> "a usage refusal is one request,
      one system line and an empty turn";
    * retry a provider_error with no provider_status -> "a provider error that
      is not 429 or 5xx is never sent again";
    * recognise the agent through `harness_for/1` -> "a host that is away does
      not cut a running agent off";
    * log the forwarded headers -> "no key or token is logged";
    * wait less than the bridge does -> "the real limits";
    * lose the ids the request carried -> "each waiting person gets one line";
    * match the guard's old `:ok` -> "a call that works" and most others;
    * leave one ending without its verdict -> "every ending gives the call one
      verdict".
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentGuardFixtures
  import Platform.AgentUsageFixtures
  import Platform.WaitingMessageFixtures

  alias Platform.Chat.ReplyFailure
  alias Platform.Chat.ReplyFailure.Dedupe
  alias Platform.Hosting.{AgentGuard, AgentUsage, UsageNotices}
  alias Platform.Hosting.AgentUsage.{GatewayStub, RelayKey}
  alias Platform.Repo
  alias PlatformWeb.GeminiRelayCall

  @relay PlatformWeb.AgentLlmRelayController
  @base "/api/agents/llm/google/v1beta/models/"
  @stream @base <> "gemini-something-else:streamGenerateContent?alt=sse"
  @gateway "/api/gateway/v1/google/v1beta/models/gemini-4-carbon:streamGenerateContent"

  # Usage is cumulative: the last report counts. 10_000 in, 4_000 of it cached,
  # 1_500 out and 500 of thinking.
  @sse """
  data: {"candidates":[{"content":{"role":"model","parts":[{"text":"po"}]}}],"usageMetadata":{"promptTokenCount":10000,"candidatesTokenCount":900}}\r
  \r
  data: {"candidates":[{"content":{"role":"model","parts":[{"text":"ng"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":10000,"cachedContentTokenCount":4000,"candidatesTokenCount":1500,"thoughtsTokenCount":500}}\r
  \r
  """

  setup do
    previous = Application.get_env(:platform, AgentGuard)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, AgentGuard, previous),
        else: Application.delete_env(:platform, AgentGuard)

      Application.delete_env(:platform, :gemini_relay_limits)
      UsageNotices.reset_throttle()
      Dedupe.reset()
    end)

    limits!(retry_delays_ms: [0, 0])
    UsageNotices.reset_throttle()
    link = link_gemini!()
    owner = user!("owner")
    host = agent_host!()
    {agent, runtime} = metered_gemini_agent!(owner)
    assert runtime.harness == "openai_compatible"
    {:ok, key, agent} = RelayKey.mint(agent)
    on_exit(fn -> AgentGuard.clear(agent.id) end)
    gateway_answers(fn conn -> sse(conn, @sse) end)
    %{agent: agent, key: key, link: link, owner: owner, host: host}
  end

  defp limits!(overrides), do: Application.put_env(:platform, :gemini_relay_limits, overrides)

  defp gateway_answers(answer) do
    test_pid = self()

    Req.Test.stub(@relay, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      call = %{path: conn.request_path, query: conn.query_string, headers: conn.req_headers}
      send(test_pid, {:gateway_call, Map.merge(call, %{auth: auth_fp(conn), body: body})})
      answer.(conn)
    end)
  end

  defp sse(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
    |> Plug.Conn.send_resp(200, body)
  end

  defp answer(status, error) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(%{error: error}))
    end
  end

  defp provider_error(status \\ nil) do
    error = %{code: "provider_error", provider: "google", provider_label: "Google"}
    answer(502, if(status, do: Map.put(error, :provider_status, status), else: error))
  end

  defp body(text \\ "hi") do
    %{
      "contents" => [%{"role" => "user", "parts" => [%{"text" => text}]}],
      "generationConfig" => %{"maxOutputTokens" => 16_384}
    }
  end

  # What the bridge sends: its own key as a Bearer, and the engine's `accept`.
  defp ask(key, path \\ @stream, raw \\ nil) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("accept", "text/event-stream")
    |> put_req_header("x-goog-api-client", "engine/1")
    |> post(path, raw || Jason.encode!(body()))
  end

  # The turn the bridge runs for `message`: its tag is in the request.
  defp ask_about(key, message, path \\ @stream),
    do: ask(key, path, message |> channel_tag() |> body() |> Jason.encode!())

  defp calls do
    receive do
      {:gateway_call, call} -> [call | calls()]
    after
      0 -> []
    end
  end

  defp causes(space), do: for(m <- notices(space), do: m.metadata["cause"])
  defp lines(space), do: for(m <- notices(space), do: m.content)

  # One chunk: empty text, STOP, every count 0.
  defp empty_answer?(%{} = answer) do
    assert [%{"finishReason" => "STOP", "content" => %{"parts" => [%{"text" => ""}]}}] =
             answer["candidates"]

    assert answer["usageMetadata"] |> Map.values() |> Enum.uniq() == [0]
  end

  defp assert_empty_turn(conn) do
    assert conn.status == 200
    assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
    assert ["data: " <> json] = String.split(conn.resp_body, "\n\n", trim: true)
    json |> Jason.decode!() |> empty_answer?()
  end

  describe "a call that works" do
    test "streams back unchanged, with the install's token and the agent's ref, and feeds the guard",
         %{agent: agent, key: key, link: link} do
      conn = ask(key)
      assert conn.status == 200
      assert conn.resp_body == @sse
      assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")

      assert [%{path: @gateway, query: "alt=sse"} = call] = calls()
      assert call.auth == fp(link.token)
      assert Jason.decode!(call.body) == body()

      headers = Map.new(call.headers)
      assert headers["x-burrow-agent-ref"] == agent.id
      assert headers["content-type"] == "application/json"
      # The gateway's routes answer 406 to a caller that wants only SSE.
      refute Map.has_key?(headers, "accept")
      refute Map.has_key?(headers, "x-goog-api-client")

      # 6_000 x 1.25 + 4_000 cached x 0.125 + 2_000 x 5.00 = 18_000 micros.
      # Summing the two reports, or leaving thinking out, gives another number.
      assert AgentGuard.window_spend(agent.id) == 18
    end

    test "the agent's own model is what is asked for, whatever the path says", %{key: key} do
      assert ask(key, @base <> "gemini-helium:streamGenerateContent?alt=sse").status == 200
      assert [%{path: @gateway}] = calls()
    end

    test "only alt=sse of the query is sent on", %{key: key} do
      path = @base <> "x:streamGenerateContent?alt=sse&key=CANARY-query-key&fields=a"
      assert ask(key, path).status == 200
      assert [%{query: "alt=sse"}] = calls()
      assert ask(key, @base <> "x:streamGenerateContent?key=CANARY-query-key").status == 200
      assert [%{query: ""}] = calls()
    end

    test "a whole answer (generateContent) is passed back and tapped", %{agent: agent, key: key} do
      answer = %{
        "candidates" => [%{"content" => %{"parts" => [%{"text" => "pong"}]}}],
        "usageMetadata" => %{"promptTokenCount" => 2_000, "candidatesTokenCount" => 1_000}
      }

      gateway_answers(&Plug.Conn.send_resp(&1, 200, Jason.encode!(answer, pretty: true)))
      conn = ask(key, @base <> "x:generateContent")
      assert json_response(conn, 200) == answer

      assert [%{path: "/api/gateway/v1/google/v1beta/models/gemini-4-carbon:generateContent"}] =
               calls()

      # 2_000 x 1.25 + 1_000 x 5.00 = 7_500 micros
      assert AgentGuard.window_spend(agent.id) == 8
    end

    test "a host that is away does not cut a running agent off", %{key: key, host: host} do
      disconnect_host!(host)
      refute Platform.AgentHost.connected?()

      assert AgentUsage.harness_for(%{"wire" => "gemini_generate_content"}) ==
               {:error, :unsupported_wire}

      assert ask(key).resp_body == @sse
      assert [_] = calls()
    end

    test "a stream that stops after its first byte just ends, with no system line",
         %{agent: agent, key: key} do
      {space, message} = waiting_message!(agent)
      cut = ~s(data: {"candidates":[{"content":{"parts":[{"text":"half"}]}}]}\r\n\r\n)
      gateway_answers(&sse(&1, cut))
      conn = ask_about(key, message)
      assert conn.status == 200
      assert conn.resp_body == cut
      assert [_] = calls()
      # The bridge posts its own line for this one.
      assert causes(space) == []
    end
  end

  describe "refusals" do
    test "a usage refusal is one request, one system line and an empty turn",
         %{agent: agent, key: key} do
      for {code, status, cause} <- [
            {"out_of_credits", 402, "out_of_credits"},
            {"insufficient_credits_for_estimate", 402, "out_of_credits"},
            {"monthly_cap_reached", 402, "monthly_cap_reached"},
            {"ai_usage_suspended", 402, "agent_usage_off"},
            {"invalid_gateway_token", 401, "agent_usage_off"},
            {"price_not_configured", 503, "price_not_configured"},
            {"gateway_provider_unavailable", 503, "gateway_provider_unavailable"}
          ] do
        {space, message} = waiting_message!(agent)

        gateway_answers(
          answer(status, %{code: code, provider: "google", provider_label: "Google"})
        )

        assert_empty_turn(ask_about(key, message))
        assert {code, length(calls())} == {code, 1}
        assert {code, causes(space)} == {code, [cause]}
      end

      assert :out_of_credits in GatewayStub.refusals()
    end

    test "core's own refusals make no gateway call, and say why once", %{agent: agent, key: key} do
      {space, message} = waiting_message!(agent)
      {:ok, _} = AgentGuard.trip(agent, "spend")
      assert_empty_turn(ask_about(key, message))
      assert calls() == []
      assert causes(space) == ["agent_paused"]

      {:ok, _} = AgentGuard.resume(Platform.TenancyFixtures.root_admin!(), Repo.reload!(agent))
      assert ask_about(key, message).resp_body == @sse
      assert [_] = calls()

      for state <- [%{linked: false}, %{ai_usage_suspended: true}, %{agent_credits: false}] do
        GatewayStub.set(Map.merge(GatewayStub.linked(), state))
        {space, message} = waiting_message!(agent)
        assert_empty_turn(ask_about(key, message))
        assert calls() == []
        assert causes(space) == ["agent_usage_off"]
      end
    end

    test "each waiting person gets one line under their own message, from their own turn",
         %{agent: agent, key: key} do
      assert ReplyFailure.dedupe_window_ms() == 300_000
      space = space!()
      [alice, bob] = [person!(space, "Alice"), person!(space, "Bob")]
      # All three wait at once; the bridge runs one turn after the other, each
      # with the whole conversation so far.
      messages = for p <- [alice, bob, alice], do: deliver!(agent, post!(space, p), :mention)
      gateway_answers(provider_error(503))

      for n <- 1..3 do
        turns = messages |> Enum.take(n) |> Enum.map_join("\n", &channel_tag(&1, :mention))
        assert_empty_turn(ask(key, @stream, Jason.encode!(body(turns))))
        assert told(space) == messages |> Enum.take(n) |> Enum.map(& &1.id)
      end

      assert length(calls()) == 9
    end

    test "a refused whole answer is the same, as JSON", %{agent: agent, key: key} do
      {space, message} = waiting_message!(agent)
      gateway_answers(answer(402, %{code: "out_of_credits"}))

      ask_about(key, message, @base <> "x:generateContent")
      |> json_response(200)
      |> empty_answer?()

      assert causes(space) == ["out_of_credits"]
    end
  end

  describe "the provider fails" do
    test "a provider 429 or 5xx is exactly 3 gateway requests, one line, and an empty turn the engine does not retry",
         %{agent: agent, key: key} do
      for n <- [429, 500, 503, 504] do
        {space, message} = waiting_message!(agent)
        gateway_answers(provider_error(n))
        # Never a 429 or a 5xx to the engine: it would ask three more times,
        # and each of those would be three requests here.
        assert_empty_turn(ask_about(key, message))
        assert {n, length(calls())} == {n, 3}
        assert [line] = lines(space)
        assert line =~ "can't reply right now: Google's model service is down."
      end
    end

    test "a retry that works is an ordinary answer, and nobody is told", %{agent: agent, key: key} do
      {space, message} = waiting_message!(agent)
      {:ok, count} = Agent.start_link(fn -> 0 end)

      gateway_answers(fn conn ->
        case Agent.get_and_update(count, &{&1, &1 + 1}) do
          n when n < 2 -> provider_error(503).(conn)
          _ -> sse(conn, @sse)
        end
      end)

      assert ask_about(key, message).resp_body == @sse
      assert length(calls()) == 3
      assert causes(space) == []
      assert AgentGuard.window_spend(agent.id) == 18
    end

    test "a provider error that is not 429 or 5xx is never sent again", %{agent: agent, key: key} do
      # 400, 401 and 403: Burrow's key was refused. None: no readable answer
      # came, so the request may have been billed.
      for n <- [400, 401, 403, 302, nil] do
        {space, message} = waiting_message!(agent)
        gateway_answers(provider_error(n))
        assert_empty_turn(ask_about(key, message))
        assert {n, length(calls())} == {n, 1}
        assert {n, causes(space)} == {n, ["gateway_provider_unavailable"]}
      end
    end

    test "any other failure on the way is not sent again either, and never reaches the engine as an error",
         %{agent: agent, key: key} do
      html = fn status -> &Plug.Conn.send_resp(&1, status, "<html>Bad gateway</html>") end

      for {name, answer} <- [
            {"a proxy's 502", html.(502)},
            {"a proxy's 524", html.(524)},
            {"an older gateway's 404", html.(404)},
            {"an unknown gateway code", answer(403, %{code: "support_token_route"})},
            {"the provider's 402", answer(402, %{code: 402, message: "RAW-PROVIDER-TEXT"})},
            {"an empty stream", &sse(&1, "")},
            {"no connection", &Req.Test.transport_error(&1, :econnrefused)},
            {"no answer in time", &Req.Test.transport_error(&1, :timeout)}
          ] do
        {space, message} = waiting_message!(agent)
        gateway_answers(answer)
        assert_empty_turn(ask_about(key, message))
        assert {name, length(calls())} == {name, 1}
        assert {name, causes(space)} == {name, ["gateway_provider_unavailable"]}
      end
    end

    test "a request the provider refuses is one 400 in core's words: the bridge says so, and we do not",
         %{agent: agent, key: key} do
      for {status, error} <- [
            {400, %{code: 400, status: "INVALID_ARGUMENT", message: "RAW-PROVIDER-TEXT hi"}},
            {404, %{code: 404, status: "NOT_FOUND", message: "RAW-PROVIDER-TEXT overloaded"}},
            {400, %{code: "invalid_request", field: "tools[0].googleSearch"}}
          ] do
        {space, message} = waiting_message!(agent)
        gateway_answers(answer(status, error))

        log =
          capture_log(fn ->
            conn = ask_about(key, message)
            # The engine asks once for a 400, and the bridge posts its line.
            assert %{"error" => %{"code" => "invalid_request"}} = json_response(conn, 400)
            refute conn.resp_body =~ "RAW-PROVIDER-TEXT"
          end)

        assert log =~ (error[:field] || error[:status])
        refute log =~ "RAW-PROVIDER-TEXT"
        assert length(calls()) == 1
        assert causes(space) == []
      end
    end
  end

  # Task 01a29bff: what the guard's 60 a minute counts, and the wait.
  describe "the guard" do
    @no_usage ~s(data: {"candidates":[{"content":{"parts":[{"text":"half"}]}}]}\r\n\r\n)

    # {counted this minute, failed, still without a verdict}. The last is what
    # tells "counted" from an ending nobody judged: the count alone is the same.
    defp guard(agent) do
      failed = :ets.match(AgentGuard, {{:failed, agent.id, :_}, :"$1"}) |> List.flatten()
      open = :ets.match(AgentGuard, {{:call, agent.id, :"$1"}, :_})
      {guard_count(agent) || 0, Enum.sum(failed), length(open)}
    end

    test "every ending gives the call one verdict: usage counts, everything else is given back",
         %{agent: agent, key: key} do
      whole = @base <> "x:generateContent"
      usage = %{"promptTokenCount" => 2, "candidatesTokenCount" => 1}
      json = fn answer -> &Plug.Conn.send_resp(&1, 200, Jason.encode!(answer)) end

      # The answer, the route, what the engine gets, and the gateway requests.
      counted = [
        {"a stream with usage", &sse(&1, @sse), @stream, 200, 1},
        {"a whole answer with usage", json.(%{usageMetadata: usage}), whole, 200, 1}
      ]

      free = [
        {"a stream without usage", &sse(&1, @no_usage), @stream, 200, 1},
        {"a whole answer without usage", json.(%{candidates: []}), whole, 200, 1},
        {"an empty stream", &sse(&1, ""), @stream, 200, 1},
        {"a usage refusal", answer(402, %{code: "out_of_credits"}), @stream, 200, 1},
        {"a model off sale", answer(503, %{code: "price_not_configured"}), @stream, 200, 1},
        {"a provider 503, three tries", provider_error(503), @stream, 200, 3},
        {"another provider error", provider_error(), @stream, 200, 1},
        {"a request refused", answer(400, %{code: "invalid_request"}), @stream, 400, 1},
        {"an unknown answer", &Plug.Conn.send_resp(&1, 502, "<html>"), @stream, 200, 1},
        {"no connection", &Req.Test.transport_error(&1, :econnrefused), @stream, 200, 1},
        {"a call that raises", fn _conn -> raise "the stub broke" end, @stream, 200, 1}
      ]

      for {endings, verdict} <- [{counted, {1, 0, 0}}, {free, {0, 1, 0}}],
          {name, answer, path, status, requests} <- endings do
        guard!()
        AgentGuard.clear(agent.id)
        gateway_answers(answer)
        assert {name, ask(key, path).status} == {name, status}
        assert {name, length(calls())} == {name, requests}
        assert {name, guard(agent)} == {name, verdict}
      end
    end

    test "a call core refuses after the guard is given back: nothing was sent",
         %{agent: agent, key: key} do
      linked = GatewayStub.state()

      for {raw, state, status} <- [
            {"[]", linked, 400},
            {"nope", linked, 400},
            {String.duplicate("x", 33 * 1024 * 1024), linked, 413},
            {nil, %{linked | base_url: nil}, 200}
          ] do
        guard!()
        AgentGuard.clear(agent.id)
        GatewayStub.set(state)
        assert ask(key, @stream, raw).status == status
        assert calls() == []
        assert guard(agent) == {0, 1, 0}
      end
    end

    test "an outage pauses nobody: 80 messages in one minute, and the next one is answered",
         %{agent: agent, key: key} do
      guard!()
      gateway_answers(provider_error(503))
      for _ <- 1..80, do: assert_empty_turn(ask(key))
      assert length(calls()) == 240
      refute AgentGuard.paused?(Repo.reload!(agent))

      gateway_answers(&sse(&1, @sse))
      assert ask(key).resp_body == @sse
      assert guard(agent) == {1, 80, 0}
    end

    test "a waiting agent: one line per person, an empty turn, no gateway call; it goes on by itself",
         %{agent: agent, key: key} do
      for {error, cause} <- [
            {%{code: "invalid_request"}, "gateway_provider_unavailable"},
            {%{code: "out_of_credits"}, "out_of_credits"}
          ] do
        guard!(max_failed: 2)
        AgentGuard.clear(agent.id)
        gateway_answers(answer(400, error))
        for _ <- 1..2, do: ask(key)
        assert length(calls()) == 2

        waiting = for _ <- 1..2, do: waiting_message!(agent)
        {later_space, later} = waiting_message!(agent)

        for _ <- 1..2, {_space, message} <- waiting do
          assert_empty_turn(ask_about(key, message))
        end

        {space, message} = waiting_message!(agent)

        ask_about(key, message, @base <> "x:generateContent")
        |> json_response(200)
        |> empty_answer?()

        assert calls() == []

        for {space, message} <- [{space, message} | waiting] do
          assert told(space) == [message.id]
          assert causes(space) == [cause]
        end

        refute AgentGuard.paused?(Repo.reload!(agent))
        move_clock!(180)
        gateway_answers(&sse(&1, @sse))
        assert ask_about(key, later).resp_body == @sse
        assert [_] = calls()
        assert causes(later_space) == []
      end
    end
  end

  describe "waiting" do
    test "the real limits: longer than the bridge, shorter than the engine, and headers before either" do
      Application.delete_env(:platform, :gemini_relay_limits)
      limits = GeminiRelayCall.limits()
      # burrow-cli src/pi/api.ts: GOOGLE_ENDPOINT_TIMEOUT_MS (to the first
      # headers) and GOOGLE_ENGINE_IDLE_TIMEOUT_MS (without a byte).
      bridge = 600_000
      engine = 630_000

      assert limits[:first_byte_ms] >= bridge
      assert limits[:first_byte_ms] < engine
      assert limits[:open_after_ms] < bridge
      assert limits[:idle_ms] >= bridge and limits[:idle_ms] < engine
      assert limits[:retry_delays_ms] == [1_000, 3_000]
      # A retried call must still have the bridge's whole patience, near enough.
      assert limits[:first_byte_ms] - limits[:retry_within_ms] >= 540_000
    end

    test "a slow answer: the headers go out first, and the request is sent once", %{key: key} do
      limits!(open_after_ms: 50, first_byte_ms: 5_000)

      gateway_answers(fn conn ->
        Process.sleep(300)
        sse(conn, @sse)
      end)

      conn = ask(key)
      assert conn.state == :chunked
      assert conn.resp_body == @sse
      assert length(calls()) == 1
    end

    test "an answer that never comes: one request, one line, an empty turn on the open response",
         %{agent: agent, key: key} do
      limits!(open_after_ms: 50, first_byte_ms: 250)
      {space, message} = waiting_message!(agent)

      gateway_answers(fn conn ->
        Process.sleep(2_000)
        sse(conn, @sse)
      end)

      started = System.monotonic_time(:millisecond)
      conn = ask_about(key, message)
      assert System.monotonic_time(:millisecond) - started < 1_500
      assert conn.state == :chunked
      assert_empty_turn(conn)
      assert length(calls()) == 1
      assert causes(space) == ["gateway_provider_unavailable"]
    end

    test "a refusal after the headers are out is still a finished turn and one line",
         %{agent: agent, key: key} do
      limits!(open_after_ms: 20, first_byte_ms: 5_000)

      for error <- [%{code: "out_of_credits"}, %{code: 400, message: "RAW-PROVIDER-TEXT"}] do
        {space, message} = waiting_message!(agent)

        gateway_answers(fn conn ->
          Process.sleep(150)
          answer(400, error).(conn)
        end)

        assert_empty_turn(ask_about(key, message))
        assert length(calls()) == 1
        assert length(causes(space)) == 1
      end
    end

    test "a provider that took long to fail is not asked again", %{key: key} do
      limits!(retry_delays_ms: [0, 0], retry_within_ms: 50)

      gateway_answers(fn conn ->
        Process.sleep(120)
        provider_error(503).(conn)
      end)

      assert_empty_turn(ask(key))
      assert length(calls()) == 1
    end

    test "a call that fails more than ten minutes after its message still posts its line",
         %{agent: agent, key: key} do
      limits!(open_after_ms: 20, first_byte_ms: 100)
      space = space!()
      message = post!(space, person!(space))
      # Delivered 11 minutes ago: it queued, or its own calls took that long.
      then_ms = System.monotonic_time(:millisecond) - 11 * 60_000
      info = %{message_id: message.id, agent_participant_id: nil, reason: :directed}
      :ok = Dedupe.put_waiting(agent.id, info, then_ms)
      :ok = Dedupe.put_pending(agent.id, info, then_ms)

      gateway_answers(fn conn ->
        Process.sleep(1_000)
        sse(conn, @sse)
      end)

      conn = ask_about(key, message)
      assert conn.state == :chunked
      assert_empty_turn(conn)
      assert length(calls()) == 1
      assert told(space) == [message.id]
      assert causes(space) == ["gateway_provider_unavailable"]
      # The control: the one older record of a delivery is gone by then.
      assert Dedupe.take_pending(agent.id) == nil
    end
  end

  # Req's own client over a real socket, which the stub above replaces.
  describe "over a real connection" do
    setup do
      previous = Application.get_env(:platform, :agent_llm_relay_req_options)
      Application.put_env(:platform, :agent_llm_relay_req_options, [])
      on_exit(fn -> Application.put_env(:platform, :agent_llm_relay_req_options, previous) end)
    end

    # Accepts connections for ever, sends each request's head to the test,
    # writes `reply` and closes.
    defp server!(link, reply) do
      test_pid = self()
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listen)
      pid = spawn_link(fn -> accept(listen, test_pid, reply) end)
      on_exit(fn -> Process.exit(pid, :kill) end)
      GatewayStub.set(%{link | base_url: "http://127.0.0.1:#{port}/api/gateway/v1"})
      # The model list was read before the address changed.
      :ok
    end

    defp accept(listen, test_pid, reply) do
      {:ok, socket} = :gen_tcp.accept(listen)
      {:ok, head} = :gen_tcp.recv(socket, 0, 5_000)
      send(test_pid, {:head, head})
      if reply, do: :gen_tcp.send(socket, reply), else: Process.sleep(1_000)
      :gen_tcp.close(socket)
      accept(listen, test_pid, reply)
    end

    test "a connection lost after the first byte ends the stream; it is not asked for again",
         %{agent: agent, key: key, link: link} do
      {space, message} = waiting_message!(agent)
      part = ~s(data: {"candidates":[{"content":{"parts":[{"text":"half"}]}}]}\r\n\r\n)

      server!(link, [
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n",
        [Integer.to_string(byte_size(part), 16), "\r\n", part, "\r\n"]
      ])

      conn = ask_about(key, message)
      assert conn.status == 200
      assert conn.resp_body == part
      assert_received {:head, head}
      refute_receive {:head, _}, 200
      refute String.downcase(head) =~ "accept: text/event-stream"
      assert causes(space) == []
    end

    test "a connection lost, or silent, before the first byte is not asked for again",
         %{agent: agent, key: key, link: link} do
      for reply <- ["", nil] do
        limits!(retry_delays_ms: [0, 0], open_after_ms: 100, first_byte_ms: 400)
        {space, message} = waiting_message!(agent)
        server!(link, reply)
        assert_empty_turn(ask_about(key, message))
        assert_received {:head, _}
        refute_receive {:head, _}, 200
        assert causes(space) == ["gateway_provider_unavailable"]
      end
    end
  end

  describe "who may call" do
    test "no key or a wrong key is 401, with no gateway call" do
      assert build_conn()
             |> put_req_header("content-type", "application/json")
             |> post(@stream, "{}")
             |> json_response(401)

      assert ask("brk_" <> String.duplicate("x", 43)).status == 401
      assert calls() == []
    end

    test "another harness's agent is refused here, and this one on their routes",
         %{owner: owner, key: key} do
      {claude, _} = metered_agent!(owner)
      {codex, _} = metered_codex_agent!(owner)

      for agent <- [claude, codex] do
        {:ok, other, _} = RelayKey.mint(agent)
        assert %{"error" => %{"code" => "wrong_route"}} = other |> ask() |> json_response(403)
      end

      assert %{"error" => %{"code" => "wrong_route"}} =
               key |> ask("/api/agents/llm/openai/v1/responses") |> json_response(403)

      assert calls() == []
    end

    test "an agent whose model moved to another wire is refused; one no longer listed is the gateway's to answer",
         %{agent: agent, key: key} do
      put_model!(agent, "fake-gpt")
      assert ask(key).status == 403
      assert calls() == []

      put_model!(agent, "gemini-withdrawn")
      gateway_answers(answer(503, %{code: "price_not_configured"}))
      {space, message} = waiting_message!(agent)
      assert_empty_turn(ask_about(key, message))
      assert [%{path: path}] = calls()
      assert path =~ "/models/gemini-withdrawn:streamGenerateContent"
      assert causes(space) == ["price_not_configured"]
    end

    defp put_model!(agent, model) do
      agent = Repo.reload!(agent)
      usage = Map.put(agent.metadata["usage"], "model", model)

      agent
      |> Platform.Agents.Agent.changeset(%{metadata: Map.put(agent.metadata, "usage", usage)})
      |> Repo.update!()
    end

    test "another action, and a body that is not an object, never reach the gateway", %{key: key} do
      for action <- ["countTokens", "embedContent", ""] do
        assert ask(key, @base <> "gemini-4-carbon:" <> action).status == 404
      end

      assert ask(key, @base <> "gemini-4-carbon").status == 404
      for raw <- ["[]", "nope", ""], do: assert(ask(key, @stream, raw).status == 400)
      assert calls() == []
    end
  end

  test "no key or token is logged, whatever happens", %{key: key, link: link} do
    previous = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log(fn ->
        for answer <- [
              &sse(&1, @sse),
              provider_error(503),
              provider_error(),
              answer(400, %{code: 400, message: "m"}),
              answer(402, %{code: "out_of_credits"}),
              &Req.Test.transport_error(&1, :timeout),
              fn _conn -> raise "the stub broke" end
            ] do
          gateway_answers(answer)
          ask(key)
        end
      end)

    # Positive control: the relay did log these calls.
    assert log =~ "[agent_llm_relay] authenticated via=bearer"
    assert log =~ "provider unavailable"

    for secret <- [key, link.token, "brk_", "bgw_"] do
      refute String.contains?(log, secret)
    end
  end
end
