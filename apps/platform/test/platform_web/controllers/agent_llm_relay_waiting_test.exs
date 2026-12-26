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

  And who is told when Claude Code gave up on answers that were CUT OFF (task
  01a29e0c):

    * post after the first cut answer, or keep the timer when a newer call
      begins -> "three cut and then a good one" goes red;
    * ignore `tool_use` -> "a cut file write" goes red;
    * drop the new-turn rule -> "a message arriving in the middle" goes red;
    * let a cut answer start or keep a failure run -> "a cut answer and then one
      502" goes red;
    * report a cut answer as a success -> "four cut thinking answers" goes red;
    * claim in the agent's window -> "two people in one cut turn" goes red;
    * track the Codex route -> "a cut answer on the Codex route" goes red;
    * post the headline, or the `unknown` words -> "four cut thinking answers"
      goes red.

  And when core ends a turn of cut answers itself (task 01a29e24;
  `Platform.Hosting.CutAnswerLimit` and its own tests):

    * count every answer -> "a long job" goes red;
    * never start the row again -> "a good tool call after five" goes red;
    * leave out answers with a tool call -> "six cut file writes" goes red;
    * let any good answer start it again -> "compaction between cut answers" goes
      red;
    * end a compaction too -> "a compaction is let through at 6" goes red;
    * keep the row after the end -> "the next call with the same ids" goes red;
    * one row per agent -> "a sub-agent's row" goes red;
    * tell the request's ids -> "a lost tag" goes red;
    * count the ended call for the guard -> "the ended call is free" goes red;
    * end after broken streams -> "11 broken streams" goes red;
    * 5 instead of 6 -> "with five it goes through" goes red;
    * a new id changes nothing -> "a new message in the middle" goes red;
    * drop the total -> "a cut write and a good call in turn" goes red;
    * another cause than the silence rule's -> "six cut file writes" and "the
      silence rule and the limit meet" go red.

  And an answer that was only begun, in a turn that is then cut off (both tasks):

    * say "couldn't finish replying" -> "begun and then cut off" goes red;
    * let any post answer -> the same test goes red;
    * keep the record of a message that has its line, and its claim -> "it
      couldn't finish, and is cut off after that" goes red;
    * owe the rest to everybody in the turn -> "two people, one with the whole
      answer" goes red;
    * judge a cut turn by the next turn's request -> "begun and cut off, and then
      somebody else's turn" goes red, both ways;
    * let the logged end of a whole answer keep the failure run -> "a whole
      answer whose end is cut" goes red.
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
  alias Platform.Chat.ReplyFailure.{Dedupe, FailedCalls}
  alias Platform.Hosting.{AgentGuard, UsageNotices}
  alias Platform.Hosting.AgentUsage.{GatewayStub, RelayKey}
  alias Platform.Repo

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

  # EVERY way a call can fail on the Claude route, but two: core's own 413 (a body
  # over its limit) and its own 400 (a body it can't read), which never reach the
  # gateway. Those tell nobody yet; that comes with the change after #538.
  # Refusals are in `@codes`.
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

  # ── The answer was only begun (task 01a29e21) ─────────────────────────

  @unfinished "Ada couldn't finish replying to this message.\n"
  @could_not_finish @unfinished <> "Something went wrong before Ada could finish."

  # A main call that carries `messages`, after which the agent used `tools`, each
  # `{name, input}`, one after the other.
  defp turn_call(route, messages, tools) do
    {path, body} = body(route.name, Enum.map(messages, &channel_tag/1), [])
    key = if route.name == :messages, do: "messages", else: "input"

    body =
      body
      |> Jason.decode!()
      |> Map.put("tools", [%{name: "burrow_reply"}])
      |> Map.update!(key, &(&1 ++ Enum.flat_map(tools, fn tool -> used(route.name, tool) end)))

    send_raw(route, path, Jason.encode!(body))
  end

  defp send_raw(route, path, raw) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> route.key)
    |> put_req_header("content-type", "application/json")
    |> post(@root <> path, raw)
  end

  defp used(:messages, {name, input}) do
    [
      %{role: "assistant", content: [%{type: "tool_use", id: "t", name: name, input: input}]},
      %{role: "user", content: [%{type: "tool_result", tool_use_id: "t", content: "ok"}]}
    ]
  end

  defp used(:responses, {name, input}) do
    [
      %{type: "function_call", call_id: "c", name: name, arguments: Jason.encode!(input)},
      %{type: "function_call_output", call_id: "c", output: "ok"}
    ]
  end

  defp replied(space), do: {"mcp__burrow-channel__burrow_reply", %{space_id: space.id}}
  @reads {"Read", %{file_path: "/tmp/a.pdf"}}

  # The model was given the message, and the agent has posted a first word.
  defp first_word!(route) do
    {space, message} = waiting_message!(route.agent)
    gateway_works()
    turn_call(route, [message], [])
    post!(space, seat!(space, route.agent), "I'll read it")
    {space, message}
  end

  test "every failure after a first post and a tool: one line, that it couldn't finish", %{
    owner: owner
  } do
    route = claude(owner)

    for {name, answer, _class, line, _status} <- failures() do
      times!(retry_ms: 0, decide_ms: 50, quiet_ms: 50)
      {space, message} = first_word!(route)
      gateway_answers(answer)
      turn_call(route, [message], [replied(space), @reads])
      assert_eventually(fn -> told(space) == [message.id] end)
      assert [notice] = notices(space)

      expected = if line == @unknown, do: @could_not_finish, else: @unfinished <> line
      assert notice.content == expected, inspect(name)
      assert notice.metadata["unfinished"] == true
      turn_call(route, [message], [replied(space), @reads])
      settle()
      assert told(space) == [message.id], inspect(name)
    end
  end

  test "every gateway code after a first post and a tool, on both routes", %{owner: owner} do
    for route <- routes(owner), {code, status, extra, line} <- @codes do
      {space, message} = first_word!(route)
      refuse_with(code, status, extra)
      turn_call(route, [message], [replied(space), @reads])
      assert told(space) == [message.id], inspect({route.name, code})
      assert [%{content: @unfinished <> ^line}] = notices(space)
    end
  end

  test "a try that succeeds, or a post after the failure: no line", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 60_000, decide_ms: 200, quiet_ms: 200)
    {space, message} = first_word!(route)

    for answer <- [own_error(400), own_error(500)] do
      gateway_answers(answer)
      for _ <- 1..2, do: turn_call(route, [message], [replied(space), @reads])
      gateway_works()
      turn_call(route, [message], [replied(space), @reads])
    end

    gateway_answers(own_error(400))
    turn_call(route, [message], [replied(space), @reads])
    post!(space, seat!(space, route.agent), "here it is")
    settle()
    assert told(space) == []
  end

  test "the whole answer, then a refused end of the turn: no line, one log line", %{owner: owner} do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :info)

    for route <- routes(owner),
        {answer, kind} <- [{:code, "out_of_credits"}, {own_error(400), "unknown"}],
        # A failed Codex call is burrow-cli's to tell and to log.
        route.name == :messages or answer == :code,
        after_it <- [[], [{"mcp__burrow__react", %{}}, {"burrow_typing", %{}}]] do
      times!(retry_ms: 0, decide_ms: 50, quiet_ms: 50)
      {space, message} = first_word!(route)
      if answer == :code, do: refuse_with("out_of_credits", 402), else: gateway_answers(answer)

      log =
        capture_log(fn ->
          for _ <- 1..2, do: turn_call(route, [message], [@reads, replied(space) | after_it])
          settle()
        end)

      assert told(space) == []
      assert [_, rest] = String.split(log, "turn ended with a refusal after the last message")
      assert rest =~ "cause=#{kind}"
      refute rest =~ "I'll read it"
    end
  end

  test "two people wait, one has the answer: only the other is told", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 0, decide_ms: 50, quiet_ms: 50)
    {space_a, a} = waiting_message!(route.agent)
    {space_b, b} = waiting_message!(route.agent)
    gateway_works()
    turn_call(route, [a, b], [])
    post!(space_a, seat!(space_a, route.agent), "the answer")
    gateway_answers(own_error(400))
    turn_call(route, [a, b], [replied(space_a), @reads])
    assert_eventually(fn -> told(space_b) == [b.id] end)
    assert [%{content: @headline <> @unknown}] = notices(space_b)
    settle()
    assert told(space_a) == []
  end

  test "two people in one space, one has the answer: only the other is told", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 0, decide_ms: 50, quiet_ms: 50)
    space = space!()

    [a, b] =
      for name <- ["Alice", "Bob"], do: deliver!(route.agent, post!(space, person!(space, name)))

    gateway_works()
    turn_call(route, [a, b], [])
    post!(space, seat!(space, route.agent), "the answer for Alice")
    {tool, input} = replied(space)
    to_a = {tool, Map.put(input, :in_reply_to_message_id, a.id)}
    gateway_answers(own_error(400))
    turn_call(route, [a, b], [to_a, @reads])
    assert_eventually(fn -> told(space) == [b.id] end)
    settle()
    assert told(space) == [b.id]
  end

  test "a side request in between says nothing about the turn", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 0, decide_ms: 300, quiet_ms: 300)
    {space, message} = first_word!(route)
    gateway_answers(own_error(400))
    turn_call(route, [message], [replied(space), @reads])
    # The same message, without the turn and without tools.
    call(route, [channel_tag(message)])
    assert_eventually(fn -> told(space) == [message.id] end)
    assert [%{content: @could_not_finish}] = notices(space)
  end

  test "a waiting agent's refusal after a first post and a tool: it couldn't finish", %{
    owner: owner
  } do
    guard!(max_failed: 1)
    route = claude(owner)
    times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 60_000)
    {space, message} = first_word!(route)
    # The outage is somebody else's.
    gateway_answers(provider_error(502))
    turn_call(route, [], [])
    # This call is the first that shows the work after the post.
    turn_call(route, [message], [replied(space), @reads])
    assert [%{content: @unfinished <> @down}] = notices(space)
  end

  test "paused in the middle of a turn: told if the call before showed the work", %{owner: owner} do
    route = claude(owner)
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :info)
    {space, message} = first_word!(route)
    turn_call(route, [message], [replied(space), @reads])
    {done_space, done} = first_word!(route)
    turn_call(route, [done], [replied(done_space)])
    {:ok, _} = AgentGuard.trip(route.agent, "spend")

    log = capture_log(fn -> turn_call(route, [message], [replied(space), @reads, @reads]) end)
    assert [%{content: @unfinished <> @paused}] = notices(space)
    # Its turn ended long ago, with the whole answer.
    assert told(done_space) == []
    refute log =~ "after the last message"
  end

  test "work that a post followed is no longer owed", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 0, decide_ms: 50, quiet_ms: 50)
    {space, message} = first_word!(route)
    turn_call(route, [message], [replied(space), @reads])
    post!(space, seat!(space, route.agent), "the answer")
    gateway_answers(own_error(400))
    turn_call(route, [message], [replied(space), @reads, replied(space)])
    settle()
    assert told(space) == []
  end

  test "an earlier message with a finished answer gets nothing from a later turn", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 0, decide_ms: 50, quiet_ms: 50)
    {space, message} = first_word!(route)
    # Owed the rest once, but the turn then ended without another post.
    turn_call(route, [message], [replied(space), @reads])
    {later_space, later} = waiting_message!(route.agent)
    gateway_answers(own_error(400))
    done = %{role: "assistant", content: [%{type: "text", text: "Done."}]}

    messages =
      [%{role: "user", content: channel_tag(message)}] ++
        used(:messages, replied(space)) ++
        used(:messages, @reads) ++ [done, %{role: "user", content: channel_tag(later)}]

    send_raw(
      route,
      "/v1/messages",
      Jason.encode!(%{model: "x", tools: [%{name: "x"}], messages: messages})
    )

    assert_eventually(fn -> told(later_space) == [later.id] end)
    settle()
    assert told(space) == []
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

    for {answer, failed?} <- [
          {stream(@message_start), true},
          {stream(@message_start <> @stream_error), true},
          {stream(""), true},
          {stream(@message_start <> @message_stop), false},
          {json, false}
        ] do
      times!(retry_ms: 0, decide_ms: 60_000, quiet_ms: 100)
      gateway_answers(answer)
      {space, message} = waiting_message!(route.agent)
      conn = main_call(route, [message])
      # The 200 was out: no header, and no line before the quiet time.
      assert {conn.status, stopped?(conn)} == {200, false}
      settle()

      if failed? do
        assert [%{content: content}] = notices(space)
        assert content == @headline <> @unknown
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
    server =
      start_supervised!(
        {Bandit, plug: PlatformWeb.Endpoint, port: 0, ip: :loopback, startup_log: false}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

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

  # Everything the server sends for one main call, until it closes.
  defp raw_call(port, route, message) do
    {path, body} = body(route.name, [channel_tag(message)], [])
    body = body |> Jason.decode!() |> Map.put("tools", [%{name: "t"}]) |> Jason.encode!()
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, [
        "POST #{@root}#{path} HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n",
        "authorization: Bearer #{route.key}\r\ncontent-type: application/json\r\n",
        "content-length: #{byte_size(body)}\r\n\r\n",
        body
      ])

    receive_all(socket, "")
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

  # ── Answers that were cut off (task 01a29e0c) ─────────────────────────

  @cut_line "Ada ran out of room before finishing an answer. Try asking for one part at a time."
  @thinking %{type: "thinking", thinking: "", signature: ""}
  @text %{type: "text", text: ""}
  @file_write %{type: "tool_use", id: "toolu_1", name: "Write", input: %{}}

  # Only a cut answer's timer can fire.
  defp cut_after!(ms),
    do: times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 60_000, cut_ms: ms)

  # Long enough for a 500 ms timer to have fired, and its post. That much, so
  # that a slow moment between two calls is not taken for silence.
  defp settle_cut, do: Process.sleep(1_300)

  # A whole streamed answer: it ends properly, for `stop_reason`.
  defp sse_answer(blocks, stop_reason \\ "max_tokens") do
    events =
      for {block, index} <- Enum.with_index(blocks),
          event <- [
            %{type: "content_block_start", index: index, content_block: block},
            %{type: "content_block_stop", index: index}
          ],
          do: event

    delta = %{
      type: "message_delta",
      delta: %{stop_reason: stop_reason, stop_sequence: nil},
      usage: %{output_tokens: 16_384}
    }

    lines =
      for event <- events ++ [delta],
          do: "event: #{event.type}\ndata: #{Jason.encode!(event)}\n\n"

    IO.iodata_to_binary([@message_start, lines, @message_stop])
  end

  defp gateway_cuts(blocks \\ [@thinking]), do: gateway_answers(stream(sse_answer(blocks)))

  defp times(count, fun), do: for(_ <- 1..count, do: fun.())

  # The control: this agent, cut now, does get the line.
  defp assert_cut_told(route) do
    {space, message} = waiting_message!(route.agent)
    gateway_cuts()
    main_call(route, [message])
    assert_eventually(fn -> told(space) == [message.id] end)
  end

  test "four cut thinking answers: exactly the line, once, and nothing changed for the engine", %{
    owner: owner
  } do
    guard!(max_requests_per_min: 10_000)
    route = claude(owner)
    cut_after!(500)
    gateway_cuts()
    {space, message} = waiting_message!(route.agent)

    for conn <- times(4, fn -> main_call(route, [message]) end) do
      assert {conn.status, stopped?(conn)} == {200, false}
      assert conn.resp_body == sse_answer([@thinking])
    end

    # Each was charged, so each counts.
    assert guard_count(route.agent) == 4
    assert told(space) == []
    assert_eventually(fn -> told(space) == [message.id] end)
    settle_cut()

    assert [notice] = notices(space)
    assert notice.content == @cut_line
    assert notice.content_type == "system"

    assert notice.metadata == %{
             "kind" => "reply_failure",
             "agent_id" => route.agent.id,
             "message_id" => message.id,
             "cause" => "answer_cut_off",
             "detail" => "llm_relay"
           }
  end

  test "three cut and then a good one, which takes long: no line, also later", %{owner: owner} do
    route = claude(owner)
    cut_after!(500)
    gateway_cuts()
    {space, message} = waiting_message!(route.agent)
    times(3, fn -> main_call(route, [message]) end)

    gateway_answers(fn conn ->
      settle_cut()
      stream(sse_answer([@thinking, @text], "end_turn")).(conn)
    end)

    assert main_call(route, [message]).status == 200
    assert told(space) == []
    settle_cut()
    assert told(space) == []
    assert_cut_told(route)
  end

  test "cut text, a mix, a lack of context and a JSON answer read the same", %{owner: owner} do
    route = claude(owner)
    cut_after!(500)
    json = %{type: "message", content: [%{type: "text", text: "half"}], stop_reason: "max_tokens"}

    for answer <- [
          stream(sse_answer([@text])),
          stream(sse_answer([@thinking, @text])),
          stream(sse_answer([@text], "model_context_window_exceeded")),
          answer_json(200, json)
        ] do
      gateway_answers(answer)
      {space, message} = waiting_message!(route.agent)
      main_call(route, [message])
      assert_eventually(fn -> told(space) == [message.id] end)
      assert [%{content: @cut_line}] = notices(space)
    end
  end

  test "a cut file write, or a whole tool call in a cut answer: the engine goes on, no line", %{
    owner: owner
  } do
    route = claude(owner)
    cut_after!(500)
    json = %{type: "message", content: [@file_write], stop_reason: "max_tokens"}

    for answer <- [
          stream(sse_answer([@file_write])),
          stream(sse_answer([@thinking, @file_write])),
          stream(sse_answer([@file_write, @text])),
          answer_json(200, json)
        ] do
      # A message each, so that `CutAnswerLimit` has nothing to end.
      {space, message} = waiting_message!(route.agent)
      # Cut answers before it are over with it, too.
      gateway_cuts()
      main_call(route, [message])
      gateway_answers(answer)
      times(3, fn -> main_call(route, [message]) end)
      settle_cut()
      assert told(space) == []
    end

    assert_cut_told(route)
  end

  # Accepted by the architect: a post that no work followed is a reply, also a
  # short one.
  test "an agent that posts \"On it\" and then runs out of room has replied: no line", %{
    owner: owner
  } do
    route = claude(owner)
    cut_after!(500)

    for reply <- ["On it", "Here is the whole answer."] do
      {space, message} = waiting_message!(route.agent)
      gateway_answers(stream(sse_answer([@file_write], "tool_use")))
      main_call(route, [message])
      post!(space, seat!(space, route.agent), reply)
      gateway_cuts()
      times(4, fn -> main_call(route, [message]) end)
      settle_cut()
      assert told(space) == [], reply
    end

    assert_cut_told(route)
  end

  # The new turn's request says nothing more of the one before it, and it is noted
  # before that turn's people are told.
  test "begun and cut off, and then somebody else's turn: the first still gets the line", %{
    owner: owner
  } do
    route = claude(owner)

    for verdict <- [:before_the_new_turn, :after_it_began] do
      cut_after!(60_000)
      {space, first} = first_word!(route)

      body =
        [user(channel_tag(first))] ++ used(:messages, replied(space)) ++ used(:messages, @reads)

      turn_call(route, [first], [replied(space), @reads])
      {other_space, second} = waiting_message!(route.agent, :mention)
      over = %{role: "assistant", content: [%{type: "text", text: "Half a sen"}]}
      new = %{"messages" => decoded(body ++ [over, user(channel_tag(second))])}
      ids = [first.id, second.id]

      if verdict == :before_the_new_turn do
        gateway_cuts()
        turn_call(route, [first], [replied(space), @reads])
        gateway_works()

        send_raw(
          route,
          "/v1/messages",
          Jason.encode!(Map.merge(new, %{model: "x", tools: [%{name: "x"}]}))
        )
      else
        cut = FailedCalls.started(route.agent.id, [first.id])
        ReplyFailure.note_turn(route.agent.id, ids, new)
        FailedCalls.started(route.agent.id, ids)
        FailedCalls.failed(cut, :cut_off, :answer_cut_off, %{detail: "llm_relay"})
      end

      assert_eventually(fn -> told(space) == [first.id] end)
      settle_cut()
      assert [%{content: @cut_line}] = notices(space)
      assert told(other_space) == []
    end
  end

  defp user(content), do: %{role: "user", content: content}
  defp decoded(term), do: term |> Jason.encode!() |> Jason.decode!()

  test "a whole answer whose end is cut: no line, one log line, and no outage", %{owner: owner} do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :info)
    route = claude(owner)
    times!(retry_ms: 300, decide_ms: 60_000, quiet_ms: 60_000, cut_ms: 60_000)
    {space, message} = first_word!(route)
    {other_space, other} = waiting_message!(route.agent)
    gateway_answers(provider_error(502))
    refute stopped?(main_call(route, [other]))
    Process.sleep(400)
    gateway_cuts()
    turn_call(route, [message], [replied(space)])

    # The service worked in between, so this is an outage's first failed try. It
    # is a new turn too, so the cut one is over: no timer can be what logs it.
    gateway_answers(provider_error(502))

    log =
      capture_log(fn ->
        refute stopped?(main_call(route, [message, other]))
        settle_cut()
      end)

    assert [_, _] = String.split(log, "after the last message")
    assert log =~ "cause=answer_cut_off"
    assert {told(space), told(other_space)} == {[], []}
  end

  test "two people in one cut turn: a line under each message", %{owner: owner} do
    route = claude(owner)
    cut_after!(500)
    gateway_cuts()
    space = space!()
    first = deliver!(route.agent, post!(space, person!(space, "Alice")), :mention)
    second = deliver!(route.agent, post!(space, person!(space, "Bob")), :mention)
    times(4, fn -> main_call(route, [first, second]) end)
    assert_eventually(fn -> told(space) == Enum.sort([first.id, second.id]) end)
    settle_cut()
    assert [%{content: @cut_line}, %{content: @cut_line}] = notices(space)
  end

  test "a message arriving in the middle: the first is told when the second's turn starts", %{
    owner: owner
  } do
    route = claude(owner)

    for second_turn <- [:good, :cut] do
      # No timer can be what tells the first.
      cut_after!(60_000)
      gateway_cuts()
      {space, first} = waiting_message!(route.agent)
      main_call(route, [first])
      {other_space, second} = waiting_message!(route.agent, :mention)
      times(3, fn -> main_call(route, [first]) end)
      settle_cut()
      assert told(space) == []

      if second_turn == :good, do: gateway_works()
      main_call(route, [first, second])
      assert_eventually(fn -> told(space) == [first.id] end)
      assert told(other_space) == []

      if second_turn == :cut do
        Application.put_env(:platform, :reply_failure_engine_retry, cut_ms: 100)
        times(3, fn -> main_call(route, [first, second]) end)
        assert_eventually(fn -> told(other_space) == [second.id] end)
      end

      settle_cut()
      assert [%{content: @cut_line}] = notices(space)
      assert told(other_space) == if(second_turn == :cut, do: [second.id], else: [])
    end
  end

  test "a cut answer and then one 502: the outage's own rules decide", %{owner: owner} do
    route = claude(owner)
    times!(retry_ms: 50, decide_ms: 60_000, quiet_ms: 60_000, cut_ms: 500)
    {space, message} = waiting_message!(route.agent)
    gateway_cuts()
    main_call(route, [message])
    Process.sleep(80)

    # The first failed try of the outage: not given up on, and no line, neither
    # now nor when the cut answer's time is over.
    gateway_answers(provider_error(502))
    refute stopped?(main_call(route, [message]))
    settle_cut()
    assert told(space) == []

    assert stopped?(main_call(route, [message]))
    assert [%{content: content}] = notices(space)
    assert content == @headline <> @down
  end

  test "compaction's own cut calls between cut answers, then an answer: no line", %{owner: owner} do
    route = claude(owner)
    cut_after!(500)
    gateway_cuts()
    {space, message} = waiting_message!(route.agent)
    times(7, fn -> main_call(route, [message]) end)
    gateway_works()
    main_call(route, [message])
    settle_cut()
    assert told(space) == []
    assert_cut_told(route)
  end

  test "own work and a side request that are cut tell nobody", %{owner: owner} do
    route = claude(owner)
    cut_after!(500)
    gateway_cuts()
    {space, message} = waiting_message!(route.agent)
    times(4, fn -> main_call(route, []) end)
    times(4, fn -> call(route, [channel_tag(message)]) end)
    settle_cut()
    assert told(space) == []
    assert_cut_told(route)
  end

  test "the watchdog and a cut turn post one line between them", %{owner: owner} do
    route = claude(owner)
    cut_after!(500)
    gateway_cuts()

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
    main_call(route, [message])
    # The line is there a moment before its mark is.
    assert_eventually(fn -> Dedupe.told?(route.agent.id, message.id) end)
    assert watchdog.(message) == :none
    assert [%{content: @cut_line}] = notices(space)

    # The reverse: four full answers can take longer than the watchdog waits.
    {space, message} = waiting_message!(route.agent)
    assert {:ok, _} = watchdog.(message)
    main_call(route, [message])
    settle_cut()
    assert [%{metadata: %{"cause" => "unknown"}}] = notices(space)
  end

  test "a refusal by the guard after a cut answer is the only line", %{owner: owner} do
    route = claude(owner)
    cut_after!(500)
    gateway_cuts()
    {space, message} = waiting_message!(route.agent)
    main_call(route, [message])
    {:ok, _} = AgentGuard.trip(route.agent, "spend")
    assert_refused(route, main_call(route, [message]), 403)
    settle_cut()
    assert [%{content: content}] = notices(space)
    assert content == @headline <> @paused
  end

  test "a cut answer on the Codex route that is no turn's: unchanged, and no line from core", %{
    owner: owner
  } do
    cut_after!(500)
    route = codex(owner)

    incomplete = %{
      type: "response.incomplete",
      response: %{
        status: "incomplete",
        incomplete_details: %{reason: "max_output_tokens"},
        usage: %{input_tokens: 10, output_tokens: 16_384}
      }
    }

    body = "event: response.incomplete\ndata: #{Jason.encode!(incomplete)}\n\n"

    # The second is nothing this route sends: only the route keeps it quiet.
    for body <- [body, sse_answer([@thinking])] do
      gateway_answers(stream(body))
      {space, message} = waiting_message!(route.agent)

      for conn <- times(4, fn -> main_call(route, [message]) end),
          do: assert({conn.status, conn.resp_body} == {200, body})

      settle_cut()
      assert told(space) == []
    end

    assert_cut_told(claude(owner))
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

  # ── Turns of cut answers that core ends (task 01a29e24) ───────────────

  @stopped "My last answers were each cut off at the output limit, so I stopped here. " <>
             "I will not send the same long call again. " <>
             "Long content goes in several smaller parts, one call each."

  # Neither a timer of `FailedCalls` nor the guard ends anything here.
  defp only_the_limit! do
    cut_after!(60_000)
    guard!(max_requests_per_min: 10_000, max_millicredits: 1_000_000_000)
  end

  # What the gateway does, by letter.
  defp gateway(?U), do: stream(sse_answer([@file_write]))
  defp gateway(?M), do: stream(sse_answer([@file_write, @text]))
  defp gateway(?T), do: stream(sse_answer([@thinking]))
  defp gateway(?B), do: stream(sse_answer([@file_write], "tool_use"))
  defp gateway(?G), do: stream(sse_answer([@text], "end_turn"))
  defp gateway(?V), do: stream(@message_start)
  defp gateway(?F), do: provider_error(502)

  # One main call per letter, all reaching the gateway. `opts` as in `loop_call/3`.
  defp answers(route, messages, letters, opts \\ []) do
    assert gateway_calls() == 0

    for letter <- String.to_charlist(letters) do
      gateway_answers(gateway(letter))
      conn = loop_call(route, messages, opts)
      assert gateway_calls() == 1, "ended at #{<<letter>>} of #{letters}"
      conn
    end
  end

  # A main call of Claude Code. `last` is how its messages end: in the tool loop
  # with a result (`:result`), or that and a hook's system message (`:hook`), or
  # with a text, as a compaction or a note of the engine does (`:text`).
  defp loop_call(route, messages, opts \\ []) do
    result = %{role: "user", content: [%{type: "tool_result", tool_use_id: "t", content: "x"}]}
    text = %{role: "user", content: [%{type: "text", text: "Write a <summary>."}]}
    hook = %{role: "system", content: [%{type: "text", text: "a hook's note"}]}

    last =
      case opts[:last] || :result do
        :result -> [result]
        :hook -> [result, hook, %{role: "system", content: "and another"}]
        :text -> [result, text]
        :result_then_text -> [%{result | content: result.content ++ text.content}]
      end

    turns = for m <- messages, do: %{role: "user", content: channel_tag(m)}

    body = %{
      model: "x",
      stream: Keyword.get(opts, :stream, true),
      tools: [%{name: "Write"}],
      messages: turns ++ last
    }

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> route.key)
      |> put_req_header("content-type", "application/json")

    conn =
      if id = opts[:sub_agent],
        do: put_req_header(conn, "x-claude-code-agent-id", id),
        else: conn

    conn = post(conn, @root <> (opts[:path] || "/v1/messages"), Jason.encode!(body))
    assert :sys.get_state(FailedCalls).calls == %{}
    conn
  end

  # The turn is ended by core: no gateway call, the text as a normal answer.
  defp assert_ended(conn) do
    assert gateway_calls() == 0
    assert {conn.status, stopped?(conn)} == {200, false}
    assert conn.resp_body =~ @stopped
    assert conn.resp_body =~ ~s("end_turn")
  end

  test "six cut file writes: the next call in the tool loop is ended, with exactly the line", %{
    owner: owner
  } do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)

    for conn <- answers(route, [message], "UUUUUU"),
        do: assert(conn.resp_body == sse_answer([@file_write]))

    assert told(space) == []

    log = capture_log(fn -> assert_ended(loop_call(route, [message])) end)

    assert [notice] = notices(space)
    assert notice.content == @cut_line
    assert notice.content_type == "system"

    assert notice.metadata == %{
             "kind" => "reply_failure",
             "agent_id" => route.agent.id,
             "message_id" => message.id,
             "cause" => "answer_cut_off",
             "detail" => "llm_relay"
           }

    if Logger.level() in [:debug, :info], do: assert(log =~ "row=6 total=6 lines=1")
    refute log =~ message.id
    # Core's sentence is for the engine alone.
    texts = for %{content: content} <- Chat.list_messages(space.id, limit: 100), do: content
    refute Enum.any?(texts, &(&1 =~ "smaller parts"))
  end

  test "with five it goes through: the answer arrives and there is no line", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    assert %{resp_body: body} = List.last(answers(route, [message], "UUUUUG"))
    assert body == sse_answer([@text], "end_turn")
    assert told(space) == []

    # Control: the good answer without a tool call left the five as they were.
    answers(route, [message], "U")
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]
  end

  test "a good tool call after five starts the row again", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UUUUUBUUUUUBUUUUUU")
    assert told(space) == []
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]
  end

  test "a long job of 300 good tool calls with 12 cut ones is never ended", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], String.duplicate(String.duplicate("B", 25) <> "U", 12) <> "G")
    assert told(space) == []
  end

  test "a cut write and a good call in turn: ended at the 20th cut answer, with one line", %{
    owner: owner
  } do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)

    # 19 of them, and a new message: its own 20.
    answers(route, [message], String.duplicate("UB", 19))
    {other_space, second} = waiting_message!(route.agent, :mention)
    answers(route, [message, second], String.duplicate("UB", 19) <> "U")
    assert told(space) ++ told(other_space) == []

    assert_ended(loop_call(route, [message, second]))
    assert [%{content: @cut_line}] = notices(space)
    assert [%{content: @cut_line}] = notices(other_space)

    # The total starts again too.
    answers(route, [message, second], "UBUB")
    assert [_one] = notices(space)
  end

  test "two cut writes, three cut thinking answers, then a good one: it arrives", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UU")
    answers(route, [message], "T")
    # After an answer without a tool call the engine's own note comes last.
    answers(route, [message], "TTG", last: :text)
    assert told(space) == []
  end

  test "a cut answer with a whole tool call counts", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "MMMMMM")
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]
  end

  test "a new message in the middle starts the row again, and both people are told", %{
    owner: owner
  } do
    route = claude(owner)
    only_the_limit!()
    space = space!()
    first = deliver!(route.agent, post!(space, person!(space, "Alice")), :mention)
    second = deliver!(route.agent, post!(space, person!(space, "Bob")), :mention)

    answers(route, [first], "UUUUU")
    answers(route, [first, second], "UUUUUU")
    assert told(space) == []
    # The same ids again are not new.
    assert_ended(loop_call(route, [first, second]))
    assert told(space) == Enum.sort([first.id, second.id])
    assert [%{content: @cut_line}, %{content: @cut_line}] = notices(space)
  end

  test "compaction between cut answers: its good answer does not start the row again", %{
    owner: owner
  } do
    route = claude(owner)
    only_the_limit!()

    # A good summary, and a cut one, which counts.
    for {summary, more} <- [{"G", "UUU"}, {"T", "UU"}] do
      {space, message} = waiting_message!(route.agent)
      answers(route, [message], "UUU")
      answers(route, [message], summary, last: :text)
      answers(route, [message], more)
      assert_ended(loop_call(route, [message]))
      assert told(space) == [message.id]
    end
  end

  test "a lost tag: the person is told all the same", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UUU")
    answers(route, [message], "G", last: :text)
    answers(route, [], "UUU")
    assert told(space) == []
    assert_ended(loop_call(route, []))
    assert told(space) == [message.id]
  end

  test "two people, and a compaction that keeps only the newer tag: a line under each", %{
    owner: owner
  } do
    only_the_limit!()

    # The second message comes before the compaction, or is first seen after it.
    for before <- [:both, :first_only] do
      route = claude(owner)
      {first_space, first} = waiting_message!(route.agent, :mention)
      {second_space, second} = waiting_message!(route.agent, :mention)
      carried = if before == :both, do: [first, second], else: [first]
      answers(route, carried, "UUU")
      answers(route, carried, "G", last: :text)
      answers(route, [second], if(before == :both, do: "UUU", else: "UUUUUU"))
      assert told(first_space) == []
      assert_ended(loop_call(route, [second]))
      assert {told(first_space), told(second_space)} == {[first.id], [second.id]}
      assert [%{content: @cut_line}] = notices(first_space)
      assert [%{content: @cut_line}] = notices(second_space)
    end
  end

  test "an answered message whose id is still remembered gets no line", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {answered_space, answered} = waiting_message!(route.agent, :mention)
    answers(route, [answered], "UU")
    post!(answered_space, seat!(answered_space, route.agent), "Here it is.")
    answers(route, [answered], "G")

    {space, message} = waiting_message!(route.agent, :mention)
    answers(route, [message], "UUUUUU")
    key = {route.agent.id, :main}
    assert [row] = :ets.lookup(Platform.Hosting.CutAnswerLimit, key)
    assert elem(row, 4) == [answered.id, message.id]
    assert_ended(loop_call(route, [message]))
    assert {told(answered_space), told(space)} == {[], [message.id]}
  end

  test "a compaction is let through at 6, also as the first request of the next message", %{
    owner: owner
  } do
    route = claude(owner)
    only_the_limit!()
    {space, first} = waiting_message!(route.agent)
    answers(route, [first], "UUUUUU")
    [summary] = answers(route, [first], "G", last: :text)
    refute summary.resp_body =~ @stopped
    assert told(space) == []
    assert_ended(loop_call(route, [first]))
    assert told(space) == [first.id]

    # The next message's turn begins with a compaction that carries the old id only.
    {other_space, second} = waiting_message!(route.agent, :mention)
    answers(route, [first], "G", last: :text)
    answers(route, [second], "G", last: :text)
    assert told(other_space) == []
    assert [_one] = notices(space)
  end

  test "a hook's system message after the result is in the tool loop, a text is not", %{
    owner: owner
  } do
    route = claude(owner)
    only_the_limit!()

    for last <- [:text, :result_then_text] do
      {space, message} = waiting_message!(route.agent)
      answers(route, [message], "UUUUUU")
      answers(route, [message], "G", last: last)
      assert told(space) == []
      assert_ended(loop_call(route, [message], last: :hook))
      assert told(space) == [message.id]
    end
  end

  test "the hard limit: after 12 in a row any request is ended, with an error", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], String.duplicate("T", 12), last: :text)
    assert told(space) == []

    conn = loop_call(route, [message], last: :text)
    assert gateway_calls() == 0
    assert stopped?(conn)
    assert %{"type" => "error", "error" => %{"type" => "api_error"}} = json_response(conn, 503)
    assert [%{content: @cut_line}] = notices(space)

    # It starts again after that end, too.
    answers(route, [message], "G", last: :text)
  end

  test "11 broken streams, then a good answer: it arrives", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], String.duplicate("V", 11) <> "G")
    assert told(space) == []

    # Control, and that they count in the row: with one cut answer more it is over.
    answers(route, [message], "U")
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]
  end

  test "five cut and one broken: let through; one more cut: ended", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UUUUUVU")
    assert told(space) == []
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]
  end

  # Nothing was written to a conn whose answer broke at once.
  defp by_core?(conn), do: (conn.resp_body || "") =~ @stopped

  # Over a real socket: `Req.Test` cannot break an answer off.
  test "a connection that breaks: before the answer's end it is broken, after it no more", %{
    owner: owner
  } do
    route = claude(owner)
    only_the_limit!()

    # Cut answers that came whole, and then the connection broke.
    {space, message} = waiting_message!(route.agent)
    socket_gateway!("text/event-stream", sse_answer([@file_write]), :cut)
    for _ <- 1..6, do: refute(by_core?(loop_call(route, [message])))
    assert by_core?(loop_call(route, [message]))
    assert told(space) == [message.id]

    # Broken ones count, but end nothing before a cut one.
    {space, message} = waiting_message!(route.agent)
    socket_gateway!("text/event-stream", @message_start, :cut)
    for _ <- 1..7, do: refute(by_core?(loop_call(route, [message])))
    socket_gateway!("text/event-stream", sse_answer([@file_write]), :complete)
    refute by_core?(loop_call(route, [message]))
    assert by_core?(loop_call(route, [message]))
    assert told(space) == [message.id]
  end

  test "a 502 in between changes nothing", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    # Neither one more, nor a new start.
    answers(route, [message], "UUUUUFFU")
    assert told(space) == []
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]
  end

  test "own work and a sub-agent are ended without a line", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)

    answers(route, [], "UUUUUU")
    assert_ended(loop_call(route, []))

    # A sub-agent tells nobody, even with the tag in its prompt: the main agent
    # goes on.
    for messages <- [[], [message]] do
      answers(route, messages, "UUUUUU", sub_agent: "a1")
      assert_ended(loop_call(route, messages, sub_agent: "a1"))
    end

    assert told(space) == []

    # Control: the main agent's own turn.
    answers(route, [message], "UUUUUU")
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]
  end

  test "a sub-agent's row does not touch the main one's, nor another's", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UUUUU")
    answers(route, [], "UUUUU", sub_agent: "a1")
    answers(route, [], "BUUUUU", sub_agent: "a2")
    answers(route, [message], "U")
    assert told(space) == []
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]
    # Five each, still.
    answers(route, [], "U", sub_agent: "a1")
    assert_ended(loop_call(route, [], sub_agent: "a1"))
  end

  test "the ended call is free for the guard, whose own refusals come first", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UUUUUU")
    assert_ended(loop_call(route, [message]))
    # Six were charged.
    assert guard_count(route.agent) == 6
    assert told(space) == [message.id]

    # A waiting agent at 6 gets the wait's refusal and line.
    guard!(max_requests_per_min: 10_000, max_millicredits: 1_000_000_000, max_failed: 1)
    route = claude(owner)
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UUUUUUF", last: :text)
    assert_refused(route, loop_call(route, [message]), 503)
    assert [%{metadata: %{"cause" => "gateway_provider_unavailable"}}] = notices(space)

    # So does a paused one.
    route = claude(owner)
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UUUUUU")
    {:ok, _} = AgentGuard.trip(route.agent, "spend")
    assert_refused(route, loop_call(route, [message]), 403)
    assert [%{metadata: %{"cause" => "agent_paused"}}] = notices(space)
  end

  test "after the end the next call with the same ids goes through", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UUUUUU")
    assert_ended(loop_call(route, [message]))

    # Six more, and no second line.
    answers(route, [message], "UUUUUU")
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]
  end

  # One line for each message, in the words with the most precise reason: of a begun
  # answer that is then cut off, "ran out of room" and not "couldn't finish".
  # Both ways a cut turn ends: core ends it (`:limit`), or the engine gives up (`:silence`).
  defp cut_turn_ends(route, messages, tools, how) do
    case how do
      :limit ->
        only_the_limit!()
        gateway_answers(gateway(?U))
        for _ <- 1..6, do: turn_call(route, messages, tools)
        assert turn_call(route, messages, tools).resp_body =~ @stopped

      :silence ->
        cut_after!(300)
        gateway_cuts()
        for _ <- 1..4, do: turn_call(route, messages, tools)
        Process.sleep(1_000)
    end

    _ = gateway_calls()
  end

  test "begun and then cut off: only the line that it ran out of room", %{owner: owner} do
    route = claude(owner)

    for how <- [:limit, :silence] do
      {space, message} = first_word!(route)
      cut_turn_ends(route, [message], [replied(space), @reads], how)
      assert [notice] = notices(space)
      assert notice.content == @cut_line, inspect(how)
      assert notice.metadata["cause"] == "answer_cut_off"
      refute Map.has_key?(notice.metadata, "unfinished")

      # Nor does any later end of that turn bring a second one.
      refuse_with("out_of_credits", 402)
      turn_call(route, [message], [replied(space), @reads])
      cut_turn_ends(route, [message], [replied(space), @reads], how)
      assert told(space) == [message.id]
    end

    # Control: the same turn, ended for another reason.
    {space, message} = first_word!(route)
    refuse_with("out_of_credits", 402)
    turn_call(route, [message], [replied(space), @reads])
    assert [%{content: @unfinished <> _}] = notices(space)
  end

  test "it couldn't finish, and is cut off after that: no second line", %{owner: owner} do
    route = claude(owner)

    for how <- [:limit, :silence], first <- [:refused, :failed] do
      {space, message} = first_word!(route)
      times!(retry_ms: 0, decide_ms: 50, quiet_ms: 50)

      if first == :refused,
        do: refuse_with("out_of_credits", 402),
        else: gateway_answers(own_error(400))

      turn_call(route, [message], [replied(space), @reads])
      assert_eventually(fn -> told(space) == [message.id] end)
      cut_turn_ends(route, [message], [replied(space), @reads], how)
      assert [%{content: @unfinished <> _}] = notices(space), inspect({how, first})
    end

    assert_cut_told(route)
  end

  test "two people, one with the whole answer, then cut off: only the other reads the line", %{
    owner: owner
  } do
    route = claude(owner)

    for how <- [:limit, :silence] do
      # Each in a space of their own.
      {space_a, a} = waiting_message!(route.agent)
      {space_b, b} = waiting_message!(route.agent)
      gateway_works()
      turn_call(route, [a, b], [])
      post!(space_a, seat!(space_a, route.agent), "the answer")
      cut_turn_ends(route, [a, b], [replied(space_a), @reads], how)
      assert told(space_a) == [], inspect(how)
      assert [%{content: @cut_line}] = notices(space_b)
      assert told(space_b) == [b.id]

      # Both in one space, where the post names its message.
      space = space!()

      [a, b] =
        for name <- ["Alice", "Bob"],
            do: deliver!(route.agent, post!(space, person!(space, name)))

      gateway_works()
      turn_call(route, [a, b], [])
      post!(space, seat!(space, route.agent), "the answer for Alice")
      {tool, input} = replied(space)
      to_a = {tool, Map.put(input, :in_reply_to_message_id, a.id)}
      cut_turn_ends(route, [a, b], [to_a, @reads], how)
      assert told(space) == [b.id], inspect(how)
      assert [%{content: @cut_line}] = notices(space)
    end
  end

  test "the silence rule and the limit meet: one line between them, in the same words", %{
    owner: owner
  } do
    route = claude(owner)
    only_the_limit!()

    # The sixth cut answer has no tool call, so the silence rule's time runs.
    six = fn ->
      cut_after!(500)
      {space, message} = waiting_message!(route.agent)
      answers(route, [message], "UUUUUT")
      {space, message}
    end

    # The limit comes first, for a request with the tag and for one that lost it:
    # `FailedCalls` cannot know the latter, and its timer goes on.
    for tag? <- [true, false] do
      {space, message} = six.()
      assert told(space) == []
      assert_ended(loop_call(route, if(tag?, do: [message], else: [])))
      assert told(space) == [message.id]
      settle_cut()
      assert [%{content: @cut_line}] = notices(space)
    end

    # The silence comes first, and then the engine goes on after all.
    {space, message} = six.()
    assert_eventually(fn -> told(space) == [message.id] end)
    assert_ended(loop_call(route, [message]))
    settle_cut()
    assert [%{content: @cut_line}] = notices(space)
  end

  test "the answer that ends a turn, streamed and as JSON", %{owner: owner} do
    route = claude(owner)
    only_the_limit!()
    model = get_in(route.agent.metadata, ["usage", "model"])

    answers(route, [], "UUUUUU")
    conn = loop_call(route, [])
    assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")

    events =
      for part <- String.split(conn.resp_body, "\n\n", trim: true) do
        ["event: " <> name, "data: " <> json] = String.split(part, "\n")
        assert %{"type" => ^name} = event = Jason.decode!(json)
        event
      end

    assert [
             %{"type" => "message_start", "message" => started},
             %{"index" => 0, "content_block" => %{"type" => "text", "text" => ""}},
             %{"index" => 0, "delta" => %{"type" => "text_delta", "text" => @stopped}},
             %{"type" => "content_block_stop", "index" => 0},
             %{"delta" => %{"stop_reason" => "end_turn"}, "usage" => %{"output_tokens" => 0}},
             %{"type" => "message_stop"}
           ] = events

    assert %{"model" => ^model, "role" => "assistant", "content" => []} = started
    assert %{"stop_reason" => nil, "usage" => usage} = started
    assert usage == %{"input_tokens" => 0, "output_tokens" => 0}

    # The same, not streamed, after answers that were not either.
    json = %{type: "message", content: [@file_write], stop_reason: "max_tokens"}
    gateway_answers(answer_json(200, json))
    times(6, fn -> loop_call(route, [], stream: false) end)
    assert gateway_calls() == 6
    answer = json_response(loop_call(route, [], stream: false), 200)
    assert gateway_calls() == 0

    assert %{"type" => "message", "role" => "assistant", "model" => ^model} = answer
    assert %{"stop_reason" => "end_turn", "usage" => ^usage} = answer
    assert answer["content"] == [%{"type" => "text", "text" => @stopped}]
  end

  test "count_tokens, side requests and the Codex route are neither counted nor ended", %{
    owner: owner
  } do
    route = claude(owner)
    only_the_limit!()
    {space, message} = waiting_message!(route.agent)
    answers(route, [message], "UUUUU")
    # None of these is the sixth.
    answers(route, [message], "UU", path: "/v1/messages/count_tokens")
    gateway_answers(gateway(?U))
    times(2, fn -> call(route, [channel_tag(message)], ["x"]) end)
    assert gateway_calls() == 2
    answers(route, [message], "U")

    # At six they still go through.
    answers(route, [message], "U", path: "/v1/messages/count_tokens")
    refute call(route, [channel_tag(message)], ["x"]).resp_body =~ @stopped
    assert gateway_calls() == 1
    assert told(space) == []
    assert_ended(loop_call(route, [message]))
    assert told(space) == [message.id]

    codex = codex(owner)
    {space, message} = waiting_message!(codex.agent)
    gateway_answers(gateway(?U))
    times(14, fn -> main_call(codex, [message]) end)
    assert gateway_calls() == 14
    assert told(space) == []
  end
end
