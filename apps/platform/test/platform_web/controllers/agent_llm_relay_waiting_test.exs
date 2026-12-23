defmodule PlatformWeb.AgentLlmRelayWaitingTest do
  @moduledoc """
  Who is told when core's LLM relay refuses a metered agent's call (task
  01a29c15): every person whose message the call belongs to, on every route.

  One table of routes (`routes/1`) runs every test on the Messages route
  (Claude Code) and the Responses route (Codex). The notice window stays at its
  default of 300 s and messages are sent back to back.

  Mutants these name:

    * always tell every waiting message -> "a call for the agent's own work"
      goes red;
    * read a missing id set as an empty one -> "a paused agent" goes red;
    * match any UUID in the body -> "an id in a tool result" goes red;
    * keep only the first id found -> "one body with two people's messages"
      goes red;
    * skip `note_carried/2` -> "an answered message" goes red;
    * collect the ids for the Claude route only -> the code table goes red on
      the Responses route;
    * drop the reaction check -> "a reaction by the agent" goes red;
    * drop `x-should-retry` from refusals -> the code table goes red.

  And who is told when a call FAILS (task 01a29c1b), which on the Claude route
  waits until Claude Code is done trying (`FailedCalls` and its own tests):

    * post at the first failed try, or never send `x-should-retry` -> "every
      failure" goes red;
    * send it on the agent's own work -> "an answered message" goes red;
    * send it for a provider's 401, 402 or 403 only when somebody waits -> "a
      provider's 401, 402 or 403" goes red;
    * let a 400 start the minute -> "a 400, a minute later one 500" goes red;
    * track calls without tools -> "a side request" goes red;
    * read a 402 `provider_error` as out of credits, or know `provider_error` by
      its 502 only -> "every failure" goes red;
    * pass a provider's 401 on -> "every failure" goes red;
    * track the Codex route -> "a failed Codex call" goes red;
    * claim an `unknown` in the agent's window -> "a second person" goes red;
    * give no verdict on a refused call -> "with the guard" goes red;
    * take a 200 without `message_stop` for a success -> "an answer that breaks
      off" goes red.

  And when a call gets NO answer (task 01a29e21):

    * no wait after a silent call -> "three people" goes red;
    * the 600 s back -> the same;
    * tell the guard of a call whose engine had gone -> "an engine that has gone" goes
      red;
    * a clean end instead of the break -> "keep-alives and no answer" goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentGuardFixtures
  import Platform.AgentUsageFixtures
  import Platform.AsyncAssertions
  import Platform.WaitingMessageFixtures

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.ReplyFailure
  alias Platform.Chat.ReplyFailure.{Dedupe, FailedCalls, Watchdog}
  alias Platform.Hosting.{AgentGuard, UsageNotices}
  alias Platform.Hosting.AgentUsage.{GatewayStub, RelayKey}
  alias Platform.Repo
  alias Platform.ScriptedGateway

  @relay PlatformWeb.AgentLlmRelayController
  @root "/api/agents/llm"

  defmodule BodyReads do
    @moduledoc "The test adapter, telling the test process when the body is read."
    @behaviour Plug.Conn.Adapter
    alias Plug.Adapters.Test.Conn, as: Inner

    @impl true
    def read_req_body(state, opts) do
      send(self(), :body_read)
      Inner.read_req_body(state, opts)
    end

    @impl true
    defdelegate send_resp(state, status, headers, body), to: Inner
    @impl true
    defdelegate send_file(state, status, headers, path, offset, length), to: Inner
    @impl true
    defdelegate send_chunked(state, status, headers), to: Inner
    @impl true
    defdelegate chunk(state, body), to: Inner
    @impl true
    defdelegate inform(state, status, headers), to: Inner
    @impl true
    defdelegate upgrade(state, protocol, opts), to: Inner
    @impl true
    defdelegate push(state, path, headers), to: Inner
    @impl true
    defdelegate get_peer_data(state), to: Inner
    @impl true
    defdelegate get_sock_data(state), to: Inner
    @impl true
    defdelegate get_ssl_data(state), to: Inner
    @impl true
    defdelegate get_http_protocol(state), to: Inner
  end

  # Typed out, not built by calling the functions under test.
  @headline "Ada couldn't reply to this message.\n"
  @out_of_credits "Ada can't reply: this install has no agent credits left. Ask an admin."
  @usage_off "Agent usage is off for this install. Ask an admin."
  @paused "Ada is paused for spending too fast. Ask an admin to resume it."

  # {gateway code, status, extra error fields, line 2}
  @codes [
    {"monthly_cap_reached", 402, %{},
     "Ada can't reply: this install reached its monthly limit. Ask an admin to raise it."},
    {"out_of_credits", 402, %{}, @out_of_credits},
    {"insufficient_credits_for_estimate", 402, %{}, @out_of_credits},
    {"ai_usage_suspended", 403, %{}, @usage_off},
    {"invalid_gateway_token", 401, %{}, @usage_off},
    {"price_not_configured", 404, %{}, "Ada can't reply: its model isn't available right now."},
    {"gateway_provider_unavailable", 503, %{},
     "Ada can't reply right now: the model service is down."},
    {"gateway_provider_unavailable", 503, %{provider: "openai", provider_label: "OpenAI"},
     "Ada can't reply right now: OpenAI's model service is down."}
  ]

  setup do
    guard = Application.get_env(:platform, AgentGuard)
    window = Application.get_env(:platform, :reply_failure_notice_dedupe_s)
    engine_retry = Application.get_env(:platform, :reply_failure_engine_retry)

    on_exit(fn ->
      restore(AgentGuard, guard)
      restore(:reply_failure_notice_dedupe_s, window)
      restore(:reply_failure_engine_retry, engine_retry)
      FailedCalls.reset()
      UsageNotices.reset_throttle()
      Dedupe.reset()
    end)

    Application.delete_env(:platform, :reply_failure_notice_dedupe_s)
    assert ReplyFailure.dedupe_window_ms() == 300_000
    # No test here is about the guard's request cap.
    Application.put_env(:platform, AgentGuard, max_requests_per_min: 10_000)
    UsageNotices.reset_throttle()
    Dedupe.reset()
    link_codex!()
    refuse_with("out_of_credits", 402)
    %{owner: user!("owner")}
  end

  defp restore(key, nil), do: Application.delete_env(:platform, key)
  defp restore(key, value), do: Application.put_env(:platform, key, value)

  # A fresh agent called Ada for each route.
  defp routes(owner) do
    for {name, create} <- [messages: &metered_agent!/2, responses: &metered_codex_agent!/2],
        do: route(name, create.(owner, unique("Ada")))
  end

  # Slugs are unique, names are not: the lines all name Ada.
  defp unique(name), do: "#{name} #{System.unique_integer([:positive])}"

  defp route(name, {agent, _runtime}) do
    agent = agent |> Agent.changeset(%{name: "Ada"}) |> Repo.update!()
    {:ok, key, agent} = RelayKey.mint(agent)
    on_exit(fn -> AgentGuard.clear(agent.id) end)
    %{name: name, agent: agent, key: key}
  end

  # One call of the route's engine, with `texts` as the user's turns.
  defp call(%{name: name, key: key}, texts, tool_results \\ []) do
    {path, body} = body(name, texts, tool_results)

    build_conn()
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", "application/json")
    |> post(@root <> path, body)
  end

  defp body(:messages, texts, tool_results) do
    turns =
      for text <- texts, do: %{role: "user", content: [%{type: "text", text: text}]}

    results =
      for text <- tool_results,
          do: %{
            role: "user",
            content: [%{type: "tool_result", tool_use_id: "toolu_1", content: text}]
          }

    {"/v1/messages",
     Jason.encode!(%{model: "x", max_tokens: 1024, stream: true, messages: turns ++ results})}
  end

  defp body(:responses, texts, tool_results) do
    turns =
      for text <- texts,
          do: %{type: "message", role: "user", content: [%{type: "input_text", text: text}]}

    results =
      for text <- tool_results,
          do: %{type: "function_call_output", call_id: "call_1", output: text}

    {"/openai/v1/responses", Jason.encode!(%{model: "x", stream: true, input: turns ++ results})}
  end

  # What the route's engine must be given for a refusal: never changed here.
  defp assert_refused(%{name: :messages}, conn, status) do
    # The line is out: no later try may answer after it.
    assert stopped?(conn)

    assert %{"type" => "error", "error" => %{"type" => _, "message" => _}} =
             json_response(conn, status)
  end

  defp assert_refused(%{name: :responses}, conn, _status) do
    refute stopped?(conn)
    assert conn.status == 200
    assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
    assert [created, completed] = String.split(conn.resp_body, "\n\n", trim: true)
    assert "event: response.created\n" <> _ = created
    assert "event: response.completed\ndata: " <> json = completed
    assert %{"response" => %{"output" => [], "status" => "completed"}} = Jason.decode!(json)
  end

  # Was the engine told not to try again?
  defp stopped?(conn), do: get_resp_header(conn, "x-should-retry") == ["false"]

  defp gateway_answers(answer) do
    test_pid = self()

    Req.Test.stub(@relay, fn conn ->
      send(test_pid, :gateway_call)
      answer.(conn)
    end)
  end

  defp refuse_with(code, status, extra \\ %{}) do
    gateway_answers(fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(%{error: Map.put(extra, :code, code)}))
    end)
  end

  defp gateway_calls(count \\ 0) do
    receive do
      :gateway_call -> gateway_calls(count + 1)
    after
      0 -> count
    end
  end

  # Two messages from one person, each refused, then one from somebody else:
  # a line under each, on this route.
  defp assert_every_person_told(route, line, status) do
    label = inspect({route.name, line})
    space = space!()
    person = person!(space)

    ids =
      for text <- ["one", "two"] do
        message = deliver!(route.agent, post!(space, person, text))
        assert_refused(route, call(route, [channel_tag(message)]), status)
        message.id
      end

    assert told(space) == ids, label

    {other_space, other} = waiting_message!(route.agent, :mention)
    assert_refused(route, call(route, [channel_tag(other)]), status)
    assert told(other_space) == [other.id], label

    for notice <- notices(space) ++ notices(other_space) do
      assert notice.content == @headline <> line
      assert notice.metadata["agent_id"] == route.agent.id
      assert notice.metadata["detail"] == "llm_relay"
    end
  end

  test "every gateway code: each message and each person gets a line", %{owner: owner} do
    codes = MapSet.new(@codes, &elem(&1, 0))
    assert codes == @relay.refusals() |> Map.keys() |> gateway_codes()

    for {code, status, extra, line} <- @codes, route <- routes(owner) do
      {answer, _type, _cause} = Map.fetch!(@relay.refusals(), String.to_existing_atom(code))
      refuse_with(code, status, extra)
      assert_every_person_told(route, line, answer)
      assert gateway_calls() == 3
    end
  end

  # The table's codes minus the two that only core itself answers with.
  defp gateway_codes(codes),
    do: MapSet.new(codes -- [:agent_paused, :agent_usage_off], &Atom.to_string/1)

  test "both of core's own checks: each message and each person gets a line", %{owner: owner} do
    for route <- routes(owner) do
      {:ok, _} = AgentGuard.trip(route.agent, "spend")
      assert_every_person_told(route, @paused, 403)
    end

    routes = routes(owner)
    GatewayStub.set(GatewayStub.linked(%{ai_usage_suspended: true}))
    for route <- routes, do: assert_every_person_told(route, @usage_off, 403)
    assert gateway_calls() == 0
  end

  test "30 failing calls for one message, five at a time: one line", %{owner: owner} do
    refuse_with("gateway_provider_unavailable", 503)

    for route <- routes(owner) do
      {space, message} = waiting_message!(route.agent)

      for _ <- 1..6 do
        1..5
        |> Enum.map(fn _ -> Task.async(fn -> call(route, [channel_tag(message)]) end) end)
        |> Task.await_many(30_000)
        |> Enum.each(&assert_refused(route, &1, 503))
      end

      assert gateway_calls() == 30
      refute AgentGuard.paused?(Repo.reload!(route.agent))
      assert told(space) == [message.id]
    end
  end

  test "one body with two people's messages in two tags: a line under each", %{owner: owner} do
    for route <- routes(owner) do
      space = space!()
      first = deliver!(route.agent, post!(space, person!(space, "Alice")), :mention)
      second = deliver!(route.agent, post!(space, person!(space, "Bob")), :mention)

      log =
        capture_log(fn ->
          # The bridge's backlog: one turn, one tag per message.
          text = channel_tag(first) <> "\n\n" <> channel_tag(second)
          assert_refused(route, call(route, [text]), 402)
        end)

      assert told(space) == [first.id, second.id]
      # Counted, never quoted.
      if Logger.level() in [:debug, :info], do: assert(log =~ "carried=2 lines=2")
      refute log =~ first.content
    end
  end

  test "a call for the agent's own work tells nobody; the waiting message is told by its own", %{
    owner: owner
  } do
    for route <- routes(owner) do
      {space, message} = waiting_message!(route.agent)

      assert_refused(route, call(route, ["Tidy up your notes."]), 402)
      assert told(space) == []

      assert_refused(route, call(route, [channel_tag(message)]), 402)
      assert told(space) == [message.id]
    end
  end

  test "an answered message still in a later call's history gets no line", %{owner: owner} do
    for route <- routes(owner) do
      {space, message} = waiting_message!(route.agent)

      gateway_answers(&Req.Test.json(&1, %{"output" => [], "content" => []}))
      assert call(route, [channel_tag(message)]).status == 200
      post!(space, seat!(space, route.agent), "done")

      refuse_with("out_of_credits", 402)
      assert_refused(route, call(route, [channel_tag(message), "Now tidy up."]), 402)
      assert told(space) == []
    end
  end

  test "a reaction by the agent answers a message; anybody else's does not", %{owner: owner} do
    for route <- routes(owner) do
      gateway_answers(&Req.Test.json(&1, %{"output" => [], "content" => []}))
      space = space!()
      person = person!(space)
      messages = for n <- 1..5, do: deliver!(route.agent, post!(space, person, "thanks #{n}"))
      [first, second, untouched, by_others, removed] = messages
      tags = Enum.map(messages, &channel_tag/1)
      assert call(route, tags).status == 200

      seat = seat!(space, route.agent)
      {other_agent, _} = metered_agent!(owner, unique("Bea"))
      for message <- [first, second, removed], do: react!(message, seat)
      react!(by_others, person!(space, "Bob"))
      react!(by_others, seat!(space, other_agent))
      {:ok, _} = Chat.remove_reaction(removed.id, seat.id, "👍")

      refuse_with("out_of_credits", 402)
      assert_refused(route, call(route, tags), 402)
      assert told(space) == [untouched.id, by_others.id, removed.id]
    end
  end

  defp react!(message, participant) do
    {:ok, _} =
      Chat.add_reaction(%{message_id: message.id, participant_id: participant.id, emoji: "👍"})
  end

  test "an id in a tool result, or as in_reply_to_message_id, is not a carried message", %{
    owner: owner
  } do
    for route <- routes(owner) do
      {space, message} = waiting_message!(route.agent)
      {other_space, other} = waiting_message!(route.agent)

      results = [
        Jason.encode!(%{"message_id" => other.id, "content" => "hello"}),
        ~s(<note in_reply_to_message_id="#{other.id}">ok</note>),
        "message #{other.id}",
        ~s(message_id=#{other.id} and message_id="not-a-uuid")
      ]

      assert_refused(route, call(route, [channel_tag(message)], results), 402)
      assert told(space) == [message.id]
      assert told(other_space) == []

      # Control: the same message in its tag, quoted once more inside a tool
      # result (its quotes escaped twice), is found.
      nested = Jason.encode!(%{"text" => channel_tag(other)})
      assert_refused(route, call(route, ["next"], [nested]), 402)
      assert told(other_space) == [other.id]
    end
  end

  test "a paused agent: every waiting message is told, no gateway call, the body not read", %{
    owner: owner
  } do
    for route <- routes(owner) do
      {space_a, first} = waiting_message!(route.agent)
      {space_b, second} = waiting_message!(route.agent)

      # Control: a call that reaches the gateway has its body read.
      assert_refused(route, watched_call(route, ["own work"]), 402)
      assert gateway_calls() == 1
      assert_received :body_read

      flush_body_reads()
      {:ok, _} = AgentGuard.trip(route.agent, "spend")
      assert_refused(route, watched_call(route, ["own work"]), 403)
      assert gateway_calls() == 0
      refute_received :body_read

      assert told(space_a) == [first.id]
      assert told(space_b) == [second.id]
    end
  end

  # `call/2` over an adapter that reports each read of the body.
  defp watched_call(route, texts) do
    {path, body} = body(route.name, texts, [])

    build_conn()
    |> put_req_header("authorization", "Bearer " <> route.key)
    |> put_req_header("content-type", "application/json")
    |> Plug.Adapters.Test.Conn.conn(:post, @root <> path, body)
    |> Map.update!(:adapter, fn {_adapter, state} -> {BodyReads, state} end)
    |> @endpoint.call(@endpoint.init([]))
  end

  defp flush_body_reads do
    receive do
      :body_read -> flush_body_reads()
    after
      0 -> :ok
    end
  end

  test "20 ambient messages share one line in the window; a mention gets its own", %{
    owner: owner
  } do
    for route <- routes(owner) do
      space = space!()
      people = [person!(space, "Alice"), person!(space, "Bob")]
      refused = fn message -> assert_refused(route, call(route, [channel_tag(message)]), 402) end

      ambient =
        for n <- 1..10, person <- people do
          message = deliver!(route.agent, post!(space, person, "chatter #{n}"), :active_agent)
          refused.(message)
          message
        end

      assert length(ambient) == 20
      assert told(space) == [hd(ambient).id]

      mention = deliver!(route.agent, post!(space, hd(people), "hey, you there?"), :mention)
      refused.(mention)
      assert told(space) == [hd(ambient).id, mention.id]
    end
  end

  test "two failing agents addressing each other: one line per agent", %{owner: owner} do
    routes = [ada, bea] = routes(owner)

    # Each writes in a space of its own, so nothing is routed for real.
    seats =
      for route <- routes do
        space = space!()
        {space, seat!(space, route.agent)}
      end

    for n <- 1..10, {{space, seat}, to} <- Enum.zip(seats, [bea, ada]) do
      message = deliver!(to.agent, post!(space, seat, "ping #{n}"), :mention)
      assert_refused(to, call(to, [channel_tag(message, :mention)]), 402)
    end

    per_agent = seats |> Enum.flat_map(fn {space, _} -> notices(space) end)

    assert per_agent |> Enum.map(& &1.metadata["agent_id"]) |> Enum.sort() ==
             Enum.sort([ada.agent.id, bea.agent.id])

    # A person is still told inside that window.
    for route <- routes do
      {space, message} = waiting_message!(route.agent)
      assert_refused(route, call(route, [channel_tag(message)]), 402)
      assert told(space) == [message.id]
    end
  end

  test "no key is 401 on every action, and nobody is told", %{owner: owner} do
    [%{agent: agent} | _] = routes(owner)
    {space, message} = waiting_message!(agent)

    for path <- ["/v1/messages", "/v1/messages/count_tokens", "/openai/v1/responses"] do
      assert build_conn()
             |> put_req_header("content-type", "application/json")
             |> post(@root <> path, Jason.encode!(%{input: channel_tag(message)}))
             |> json_response(401)
    end

    assert build_conn() |> get(@root <> "/v1/models") |> json_response(401)
    assert gateway_calls() == 0
    assert told(space) == []
  end

  # ── Failed calls (task 01a29c1b) ──────────────────────────────────────

  @marker "PROVIDER-TEXT-7f3a"
  @down "Ada can't reply right now: the model service is down."
  @unknown "Something went wrong before Ada could reply."
  @our_words "The model service returned an error."

  @message_start ~s(event: message_start\ndata: {"type":"message_start","message":{"id":"m","usage":{"input_tokens":10,"output_tokens":1}}}\n\n)
  @message_stop ~s(event: message_stop\ndata: {"type":"message_stop"}\n\n)
  @stream_error ~s(event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"#{@marker}"}}\n\n)

  # No timer fires by itself in either: `:passed` makes the next failure the
  # last one Claude Code is allowed.
  defp limit!(:ahead), do: times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 60_000)
  defp limit!(:passed), do: times!(retry_ms: 0, decide_ms: 60_000, quiet_ms: 60_000)

  defp times!(times) do
    FailedCalls.reset()
    Application.put_env(:platform, :reply_failure_engine_retry, times)
  end

  # Long enough for a timer of 200 ms or less to have fired, and its post.
  defp settle, do: Process.sleep(700)

  defp claude(owner), do: route(:messages, metered_agent!(owner, unique("Ada")))
  defp codex(owner), do: route(:responses, metered_codex_agent!(owner, unique("Ada")))

  # A main call of the route's engine: with tools, as the real ones have.
  defp main_call(route, messages, path \\ nil) do
    {route_path, body} = body(route.name, Enum.map(messages, &channel_tag/1), [])
    body = body |> Jason.decode!() |> Map.put("tools", [%{name: "burrow_reply"}])

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> route.key)
      |> put_req_header("content-type", "application/json")
      |> post(@root <> (path || route_path), Jason.encode!(body))

    # Whatever the answer was, the call got its verdict.
    assert :sys.get_state(FailedCalls).calls == %{}
    conn
  end

  defp stream(body) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("text/event-stream", nil)
      |> Plug.Conn.send_resp(200, body)
    end
  end

  defp gateway_works, do: gateway_answers(stream(@message_start <> @message_stop))

  defp answer_json(status, body) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end
  end

  # The gateway's word for a provider that failed.
  defp provider_error(status),
    do: answer_json(status, %{error: %{code: "provider_error", message: @marker}})

  # The provider's own answer, passed through by the gateway.
  defp own_error(status),
    do: answer_json(status, %{type: "error", error: %{type: "some_error", message: @marker}})

  defp unreachable, do: &Req.Test.transport_error(&1, :econnrefused)

  # {what the gateway does, class, line 2, the engine's status}
  defp failures do
    [
      {:unreachable, unreachable(), :retry, @down, 502},
      {:timeout, &Req.Test.transport_error(&1, :timeout), :retry, @down, 502}
    ] ++
      for(
        {status, class, engine} <- [
          {400, :decide, 400},
          {401, :stop, 502},
          {402, :stop, 502},
          {403, :stop, 502},
          {404, :decide, 404},
          {429, :retry, 429},
          {500, :retry, 500},
          {502, :retry, 502},
          {503, :retry, 503},
          {529, :retry, 529}
        ],
        do: {{:provider_error, status}, provider_error(status), class, @down, engine}
      ) ++
      for {status, class, line, engine} <- [
            {400, :decide, @unknown, 400},
            {401, :stop, @down, 502},
            {402, :stop, @down, 502},
            {403, :stop, @down, 502},
            {404, :decide, @unknown, 404},
            {408, :retry, @down, 408},
            {409, :retry, @down, 409},
            {413, :decide, @unknown, 413},
            {422, :decide, @unknown, 422},
            {429, :retry, @down, 429},
            {500, :retry, @down, 500},
            {502, :retry, @down, 502},
            {503, :retry, @down, 503},
            {529, :retry, @down, 529}
          ],
          do: {{:own, status}, own_error(status), class, line, engine}
  end

  test "every failure on the Claude route: when the line comes, its words, what the engine gets",
       %{owner: owner} do
    route = claude(owner)

    for {name, answer, class, line, status} <- failures() do
      label = inspect(name)
      gateway_answers(answer)
      {space, message} = waiting_message!(route.agent)

      log =
        capture_log(fn ->
          limit!(:ahead)
          conn = main_call(route, [message])
          assert conn.status == status, label
          assert stopped?(conn) == (class == :stop), label
          assert told(space) == if(class == :stop, do: [message.id], else: []), label

          # A provider's own error reaches the engine as it is, but for the three.
          case name do
            {:own, _} when class != :stop ->
              assert %{"error" => %{"message" => @marker}} = json_response(conn, status)

            {_, _} ->
              assert %{"type" => "error", "error" => %{"message" => @our_words}} =
                       json_response(conn, status)

            _ ->
              assert %{"error" => %{"type" => "api_error"}} = json_response(conn, status)
          end

          case class do
            :stop ->
              :ok

            :retry ->
              limit!(:passed)
              conn = main_call(route, [message])
              assert {conn.status, stopped?(conn)} == {status, true}, label

            :decide ->
              times!(retry_ms: 0, decide_ms: 50, quiet_ms: 60_000)
              conn = main_call(route, [message])
              assert {conn.status, stopped?(conn)} == {status, false}, label
              assert_eventually(fn -> told(space) == [message.id] end)
          end
        end)

      assert [notice] = notices(space), label
      assert notice.metadata["message_id"] == message.id
      assert notice.content == @headline <> line, label
      refute inspect(notice.metadata) =~ @marker, label
      refute log =~ @marker, label

      usage = if line == @down, do: %{"code" => "gateway_provider_unavailable"}
      assert notice.metadata["usage"] == usage, label
    end
  end

  test "the line names the provider when the gateway does, and only then", %{owner: owner} do
    route = claude(owner)
    limit!(:ahead)

    for {code, line} <- [
          {"provider_error", "Ada can't reply right now: OpenAI's model service is down."},
          {"something_else", @down}
        ] do
      error = %{code: code, provider_label: "OpenAI", message: @marker}
      gateway_answers(answer_json(402, %{error: error}))
      {space, message} = waiting_message!(route.agent)
      assert main_call(route, [message]).status == 502
      assert [%{content: content}] = notices(space)
      assert content == @headline <> line
    end
  end

  # No retry repairs our account with the provider, whoever waits.
  test "a provider's 401, 402 or 403 is a 502 with the header on every call, also own work", %{
    owner: owner
  } do
    route = claude(owner)
    limit!(:passed)
    {space, message} = waiting_message!(route.agent)

    for status <- [401, 402, 403], answer <- [own_error(status), provider_error(status)] do
      gateway_answers(answer)

      for conn <- [
            main_call(route, []),
            call(route, [channel_tag(message)]),
            main_call(route, [message], "/v1/messages/count_tokens")
          ] do
        assert json_response(conn, 502) ==
                 %{
                   "type" => "error",
                   "error" => %{"type" => "api_error", "message" => @our_words}
                 }

        assert stopped?(conn)
      end
    end

    assert told(space) == []
  end

  test "a 400, a minute later one 500, then an answer: no line and no header", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 300, decide_ms: 100, quiet_ms: 300)
    gateway_answers(own_error(400))
    {first_space, first} = waiting_message!(route.agent)
    refute stopped?(main_call(route, [first]))
    assert_eventually(fn -> told(first_space) == [first.id] end)
    # Another, so that no quiet time lies between the first 400 and the 500.
    {_space, other} = waiting_message!(route.agent)
    refute stopped?(main_call(route, [other]))
    Process.sleep(250)

    {space, message} = waiting_message!(route.agent)
    gateway_answers(own_error(500))
    refute stopped?(main_call(route, [message]))
    gateway_works()
    assert main_call(route, [message]).status == 200
    settle()
    assert told(space) == []
  end

  test "a success on a later try: no line, and the next outage starts anew", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 100, decide_ms: 200, quiet_ms: 200)
    {space, message} = waiting_message!(route.agent)

    gateway_answers(own_error(400))
    refute stopped?(main_call(route, [message]))
    gateway_answers(provider_error(502))
    refute stopped?(main_call(route, [message]))
    gateway_works()
    assert main_call(route, [message]).status == 200
    settle()
    assert told(space) == []

    # The message still waits, and this is a first failure again.
    gateway_answers(provider_error(502))
    refute stopped?(main_call(route, [message]))
    # Control: with no success after it, the line does come.
    assert_eventually(fn -> told(space) == [message.id] end)
  end

  test "a side request without tools neither tells nor ends anything", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 0, decide_ms: 50, quiet_ms: 50)
    {space, message} = waiting_message!(route.agent)

    for answer <- [own_error(500), own_error(400), unreachable()] do
      gateway_answers(answer)
      refute stopped?(call(route, [channel_tag(message)]))
    end

    settle()
    assert told(space) == []

    gateway_works()
    assert main_call(route, [message]).status == 200
    settle()
    assert told(space) == []

    # Control: the same failure of a main call.
    gateway_answers(own_error(500))
    assert stopped?(main_call(route, [message]))
    assert told(space) == [message.id]
  end

  test "an answered message leaves the agent its own work, with every retry", %{owner: owner} do
    route = claude(owner)
    limit!(:passed)
    {space, message} = waiting_message!(route.agent)
    gateway_works()
    assert main_call(route, [message]).status == 200
    post!(space, seat!(space, route.agent), "on it")

    for answer <- [unreachable(), own_error(500), own_error(400), provider_error(429)] do
      gateway_answers(answer)
      refute stopped?(main_call(route, [message]))
      refute stopped?(main_call(route, []))
    end

    assert told(space) == []
  end

  test "messages queued behind a failing turn get their line on their own first failure", %{
    owner: owner
  } do
    route = claude(owner)
    times!(retry_ms: 60, decide_ms: 60_000, quiet_ms: 60_000)
    gateway_answers(provider_error(502))
    {space, first} = waiting_message!(route.agent)
    refute stopped?(main_call(route, [first]))

    {space_a, queued_a} = waiting_message!(route.agent)
    {space_b, queued_b} = waiting_message!(route.agent, :mention)
    Process.sleep(80)
    assert stopped?(main_call(route, [first]))
    assert told(space) == [first.id]
    assert told(space_a) ++ told(space_b) == []

    assert stopped?(main_call(route, [first, queued_a, queued_b]))
    assert told(space_a) == [queued_a.id]
    assert told(space_b) == [queued_b.id]
    # Its tag was in that request too.
    assert told(space) == [first.id]
  end

  test "a second person inside the five minutes is told of an unknown cause too", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 60_000, decide_ms: 50, quiet_ms: 60_000)
    gateway_answers(own_error(400))

    for _person <- 1..2 do
      {space, message} = waiting_message!(route.agent)
      main_call(route, [message])
      assert_eventually(fn -> told(space) == [message.id] end)
      assert [%{metadata: %{"cause" => "unknown"}}] = notices(space)
    end
  end

  test "the watchdog and a failed call post one line between them", %{owner: owner} do
    route = claude(owner)
    limit!(:passed)
    gateway_answers(own_error(500))

    watchdog = fn message ->
      ReplyFailure.no_response(%{
        agent_id: route.agent.id,
        message_id: message.id,
        space_id: message.space_id,
        reason: :directed,
        final: true
      })
    end

    {space, message} = waiting_message!(route.agent)
    assert stopped?(main_call(route, [message]))
    assert watchdog.(message) == :none
    assert told(space) == [message.id]

    {space, message} = waiting_message!(route.agent)
    assert {:ok, _} = watchdog.(message)
    main_call(route, [message])
    assert told(space) == [message.id]
  end

  # burrow-cli posts the line for a failed Codex turn itself, as the agent.
  test "a failed Codex call: no line from core, and nothing changed for the engine", %{
    owner: owner
  } do
    route = codex(owner)
    times!(retry_ms: 0, decide_ms: 50, quiet_ms: 50)

    for {answer, status} <- [
          {unreachable(), 502},
          {own_error(400), 400},
          {own_error(401), 401},
          {own_error(500), 500},
          {provider_error(402), 402},
          {provider_error(429), 429},
          {stream(@message_start), 200}
        ] do
      gateway_answers(answer)
      {space, message} = waiting_message!(route.agent)

      for _ <- 1..2 do
        conn = main_call(route, [message])
        assert {conn.status, stopped?(conn)} == {status, false}
      end

      settle()
      assert told(space) == [], inspect(status)
    end
  end

  test "an answer that breaks off is a failure, one that ends is not", %{owner: owner} do
    route = claude(owner)
    json = answer_json(200, %{content: []})

    for {answer, line} <- [
          {stream(@message_start), @unknown},
          {stream(@message_start <> @stream_error), @unknown},
          # Nothing of an answer came.
          {stream(""), @down},
          {stream(@message_start <> @message_stop), nil},
          {json, nil}
        ] do
      times!(retry_ms: 0, decide_ms: 60_000, quiet_ms: 100)
      gateway_answers(answer)
      {space, message} = waiting_message!(route.agent)
      conn = main_call(route, [message])
      # The 200 was out: no header, and no line before the quiet time.
      assert {conn.status, stopped?(conn)} == {200, false}
      settle()

      if line do
        assert [%{content: content}] = notices(space)
        assert content == @headline <> line
      else
        assert told(space) == []
      end
    end
  end

  # Over real sockets on both sides: `Req.Test` cannot break an answer off, and
  # the test adapter does not show what is on the wire.
  test "a stream that breaks is broken off towards the engine, with no second answer", %{
    owner: owner
  } do
    port = serve_core!()

    for route <- [claude(owner), codex(owner)], ending <- [:cut, :complete] do
      times!(retry_ms: 0, decide_ms: 60_000, quiet_ms: 100)
      socket_gateway!("text/event-stream", @message_start, ending)
      {space, message} = waiting_message!(route.agent)
      answer = raw_call(port, route, message)
      label = inspect({route.name, ending})

      assert "HTTP/1.1 200 OK\r\n" <> rest = answer, label
      assert rest =~ "message_start", label
      refute rest =~ "HTTP/1.1", label
      refute rest =~ "unreachable", label
      # The last chunk is what tells the engine that the answer is whole.
      assert String.ends_with?(rest, "\r\n0\r\n\r\n") == (ending == :complete), label

      settle()
      assert told(space) == if(route.name == :messages, do: [message.id], else: []), label
    end
  end

  # Core's endpoint on a port of its own.
  defp serve_core! do
    server =
      start_supervised!(
        {Bandit, plug: PlatformWeb.Endpoint, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    port
  end

  # Everything the server sends for one main call, until it closes.
  defp raw_call(port, route, message) do
    socket = connect!(port)
    send_call!(socket, route, message, "close")
    receive_all(socket, "")
  end

  defp connect!(port) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    socket
  end

  defp send_call!(socket, route, message, connection) do
    {path, body} = body(route.name, [channel_tag(message)], [])
    body = body |> Jason.decode!() |> Map.put("tools", [%{name: "t"}]) |> Jason.encode!()

    :ok =
      :gen_tcp.send(socket, [
        "POST #{@root}#{path} HTTP/1.1\r\nhost: localhost\r\nconnection: #{connection}\r\n",
        "authorization: Bearer #{route.key}\r\ncontent-type: application/json\r\n",
        "content-length: #{byte_size(body)}\r\n\r\n",
        body
      ])
  end

  defp receive_all(socket, seen) do
    case :gen_tcp.recv(socket, 0, 10_000) do
      {:ok, data} -> receive_all(socket, seen <> data)
      {:error, :closed} -> seen
    end
  end

  # Both watch every call: the guard counts it, `FailedCalls` tells its people.
  test "with the guard: failed calls are free, and a waiting agent's refusal is the only line", %{
    owner: owner
  } do
    guard!(max_failed: 3)
    route = claude(owner)
    times!(retry_ms: 60_000, decide_ms: 200, quiet_ms: 200)
    gateway_answers(provider_error(502))
    {space, message} = waiting_message!(route.agent)

    for _ <- 1..3, do: refute(stopped?(main_call(route, [message])))
    assert guard_count(route.agent) == 0
    assert gateway_calls() == 3
    assert told(space) == []

    # The agent waits now: refused without a gateway call, line and header.
    assert_refused(route, main_call(route, [message]), 503)
    assert gateway_calls() == 0
    assert told(space) == [message.id]
    settle()
    assert [_one] = notices(space)

    # A refusal by the gateway itself, which `FailedCalls` had taken for a call.
    guard!(max_failed: 100)
    move_clock!(180)
    refuse_with("out_of_credits", 402)
    {space, message} = waiting_message!(route.agent)
    assert_refused(route, main_call(route, [message]), 402)
    settle()
    assert [%{metadata: %{"cause" => "out_of_credits"}}] = notices(space)
  end

  test "a waiting agent's refusals are no failure run", %{owner: owner} do
    guard!(max_failed: 1)
    route = claude(owner)
    times!(retry_ms: 50, decide_ms: 60_000, quiet_ms: 60_000)
    gateway_answers(provider_error(502))
    # The agent's own work brings the wait, so there is no run yet.
    main_call(route, [])

    {space, first} = waiting_message!(route.agent)
    assert_refused(route, main_call(route, [first]), 503)
    assert told(space) == [first.id]
    Process.sleep(80)

    guard!(max_failed: 100)
    move_clock!(180)
    {space, second} = waiting_message!(route.agent)
    refute stopped?(main_call(route, [second]))
    assert told(space) == []

    # Control: with a failure 50 ms ago, there is one.
    Process.sleep(80)
    assert stopped?(main_call(route, [second]))
    assert told(space) == [second.id]
  end

  # ── A call that gets no answer (task 01a29e21) ────────────────────────

  @sse "text/event-stream"

  # Core gives up after `ms`, and one such call makes the agent wait.
  defp give_up_after!(ms) do
    previous = Application.fetch_env(:platform, PlatformWeb.AgentLlmRelayPool)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:platform, PlatformWeb.AgentLlmRelayPool, value)
        :error -> Application.delete_env(:platform, PlatformWeb.AgentLlmRelayPool)
      end
    end)

    Application.put_env(:platform, PlatformWeb.AgentLlmRelayPool, not_begun_ms: ms)
    guard!(silent_ms: 100, silent_line_ms: ms, max_requests_per_min: 10_000)
  end

  # One turn of the engine for `message`, with its tries: Claude Code stops at the
  # header, Codex at a finished turn. How many tries it took.
  defp turn(route, message, tries \\ 1) do
    conn = main_call(route, [message])

    over? =
      if route.name == :messages,
        do: stopped?(conn),
        else: conn.resp_body =~ "response.completed"

    max = if route.name == :messages, do: 11, else: 30
    if over? or tries == max, do: tries, else: turn(route, message, tries + 1)
  end

  defp asked(count \\ 0) do
    receive do
      {:asked, _pid, _path} -> asked(count + 1)
    after
      0 -> count
    end
  end

  # Watched for a missing reply as in production, and shown as busy.
  defp watched_message!(route) do
    {space, message} = waiting_message!(route.agent)
    [watch] = Enum.filter(Watchdog.watches(), &(&1.message_id == message.id))
    busy = %{state: "busy"}
    watch = %{watch | agent_participant_id: Ecto.UUID.generate()}
    GenServer.cast(Watchdog, {:busy, watch, busy})
    assert map_size(Watchdog.busy_in_space(space.id)) == 1
    {space, message, watch}
  end

  @tag :capture_log
  test "three people in three conversations each read one line, after one call to the gateway", %{
    owner: owner
  } do
    window = Application.fetch_env!(:platform, :native_reply_watchdog_ms)
    on_exit(fn -> Application.put_env(:platform, :native_reply_watchdog_ms, window) end)
    Application.put_env(:platform, :native_reply_watchdog_ms, 60_000)
    ping = ~s(data: {"type":"ping"}\n\n)

    for create <- [&claude/1, &codex/1],
        script <- [[:hang], [{:head, 200, @sse}, {:every, 20, ping}]] do
      route = create.(owner)
      on_exit(fn -> Watchdog.disarm(route.agent.id) end)
      limit!(:ahead)
      give_up_after!(300)
      ScriptedGateway.start!()
      ScriptedGateway.script!(script)
      waiting = for _ <- 1..3, do: watched_message!(route)

      # The first turn; the other two queue behind it.
      tries = for {_space, message, _watch} <- waiting, do: turn(route, message)
      assert tries == [2, 1, 1]
      assert asked() == 1

      for {space, message, watch} <- waiting do
        assert told(space) == [message.id]
        assert [%{content: content}] = notices(space)

        assert content ==
                 "Ada couldn't reply to this message.\n" <>
                   "Ada can't reply right now: the model service is down."

        # Nobody reads busy, and the watchdog's cap adds nothing.
        assert Watchdog.busy_in_space(space.id) == %{}
        assert ReplyFailure.no_response(Map.put(watch, :final, true)) == :none
      end

      settle()
      for {space, _message, _watch} <- waiting, do: assert([_one] = notices(space))
      # A free call, whatever it took.
      assert guard_count(route.agent) == 0

      # The wait ends by itself, and the next message is answered.
      move_clock!(180)
      ScriptedGateway.script!([{:head, 200, @sse}, {:chunk, @message_start}, :hang])
      {space, message, _watch} = watched_message!(route)
      caller = Task.async(fn -> main_call_unchecked(route, message) end)
      assert_receive {:asked, _pid, _path}, 5_000
      Task.shutdown(caller, :brutal_kill)
      assert told(space) == []
    end
  end

  defp main_call_unchecked(route, message) do
    {path, body} = body(route.name, [channel_tag(message)], [])

    build_conn()
    |> put_req_header("authorization", "Bearer " <> route.key)
    |> put_req_header("content-type", "application/json")
    |> post(@root <> path, body)
  end

  # Claude Code gives up by itself when nothing more comes: the quiet time posts it.
  @tag :capture_log
  test "keep-alives and no answer: broken off towards the engine, and the line names the service",
       %{owner: owner} do
    port = serve_core!()

    for route <- [claude(owner), codex(owner)] do
      times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 100)
      give_up_after!(300)
      ScriptedGateway.start!()
      ScriptedGateway.script!([{:head, 200, @sse}, {:every, 20, ": wait\n\n"}])
      {space, message} = waiting_message!(route.agent)

      assert "HTTP/1.1 200 OK\r\n" <> rest = raw_call(port, route, message)
      assert rest =~ ": wait"
      refute rest =~ "HTTP/1.1"
      refute String.ends_with?(rest, "\r\n0\r\n\r\n")

      settle()

      assert Enum.map(notices(space), & &1.content) ==
               if(route.name == :messages, do: [@headline <> @down], else: [])
    end
  end

  @tag :capture_log
  test "two calls on one kept-alive connection to core don't see each other", %{owner: owner} do
    port = serve_core!()

    for route <- [claude(owner), codex(owner)] do
      give_up_after!(300)
      # One silent call is no reason to wait here.
      guard!(silent_ms: 60_000)
      ScriptedGateway.start!()
      ScriptedGateway.script!([:hang])
      {_space, message} = waiting_message!(route.agent)
      socket = connect!(port)

      send_call!(socket, route, message, "keep-alive")
      assert receive_until(socket, "unreachable.\"") =~ "HTTP/1.1 502"

      ScriptedGateway.script!([
        {:head, 200, @sse},
        {:chunk, @message_start},
        {:chunk, @message_stop},
        :end
      ])

      send_call!(socket, route, message, "close")
      answer = receive_all(socket, "")
      assert [_, _] = String.split(answer, "HTTP/1.1 200 OK")
      assert answer =~ "message_start"
      assert answer =~ "message_stop"
      assert String.ends_with?(answer, "\r\n0\r\n\r\n")
    end
  end

  defp receive_until(socket, text, seen \\ "") do
    if seen =~ text do
      seen
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 10_000)
      receive_until(socket, text, seen <> data)
    end
  end

  @tag :capture_log
  test "an engine that has gone: its call says nothing about the others", %{owner: owner} do
    port = serve_core!()

    for route <- [claude(owner), codex(owner)], gone? <- [true, false] do
      limit!(:ahead)
      give_up_after!(800)
      AgentGuard.clear(route.agent.id)
      ScriptedGateway.start!()
      ScriptedGateway.script!([{:head, 200, @sse}, {:every, 20, ": wait\n\n"}])
      {_space, message} = waiting_message!(route.agent)

      socket = connect!(port)
      send_call!(socket, route, message, "close")
      receive_until(socket, ": wait")
      if gone?, do: :gen_tcp.close(socket), else: receive_all(socket, "")

      assert_receive {:asked, pid, _path}
      assert_receive {:closed, ^pid}, 5_000
      assert_eventually(fn -> failed_count(route.agent) == 1 end)
      Process.sleep(50)

      # Control: the engine that stayed.
      assert match?({:error, {:waiting, _}}, AgentGuard.admit(route.agent)) == not gone?
    end
  end

  @tag :capture_log
  test "an answer that begins for an engine that has gone does not end the run", %{owner: owner} do
    port = serve_core!()

    for route <- [claude(owner), codex(owner)], gone? <- [true, false] do
      limit!(:ahead)
      give_up_after!(400)
      # The real clock: one silent call is 400 + 400, two in a row 800 + 400.
      Application.put_env(:platform, AgentGuard, silent_ms: 100, silent_line_ms: 1_100)
      AgentGuard.clear(route.agent.id)
      ScriptedGateway.start!()
      ScriptedGateway.script!([:hang])
      {_space, message} = waiting_message!(route.agent)
      assert raw_call(port, route, message) =~ "HTTP/1.1 502"

      pings = for _ <- 1..5, step <- [{:chunk, ": wait\n\n"}, {:sleep, 20}], do: step
      answer = [{:chunk, @message_start}, {:chunk, @message_stop}, :end]
      ScriptedGateway.script!([{:head, 200, @sse}] ++ pings ++ answer ++ [:hang])
      socket = connect!(port)
      send_call!(socket, route, message, "close")
      receive_until(socket, ": wait")
      if gone?, do: :gen_tcp.close(socket), else: receive_all(socket, "")
      Process.sleep(200)

      ScriptedGateway.script!([:hang])
      assert raw_call(port, route, message) =~ "HTTP/1.1 502"
      # Control: the engine that stayed got its answer.
      assert match?({:error, {:waiting, _}}, AgentGuard.admit(route.agent)) == gone?
    end
  end
end
