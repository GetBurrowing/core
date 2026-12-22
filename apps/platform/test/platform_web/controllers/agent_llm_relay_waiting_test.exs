defmodule PlatformWeb.AgentLlmRelayWaitingTest do
  @moduledoc """
  Who is told when core's LLM relay refuses a metered agent's call (task
  01a29c15): every person whose message the call belongs to, on every route.

  One table of routes (`routes/1`) runs every test on the Messages route
  (Claude Code), the Responses route (Codex) and the Gemini route. The notice window stays at its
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
      the Responses and Gemini routes;
    * drop the reaction check -> "a reaction by the agent" goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Platform.AgentUsageFixtures
  import Platform.WaitingMessageFixtures

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.ReplyFailure
  alias Platform.Chat.ReplyFailure.Dedupe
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

    on_exit(fn ->
      restore(AgentGuard, guard)
      restore(:reply_failure_notice_dedupe_s, window)
      UsageNotices.reset_throttle()
      Dedupe.reset()
    end)

    Application.delete_env(:platform, :reply_failure_notice_dedupe_s)
    assert ReplyFailure.dedupe_window_ms() == 300_000
    # No test here is about the guard's request cap.
    Application.put_env(:platform, AgentGuard, max_requests_per_min: 10_000)
    UsageNotices.reset_throttle()
    Dedupe.reset()
    link_gemini!()
    # Only so that a Gemini agent can be created; the relay never asks it.
    agent_host!()
    refuse_with("out_of_credits", 402)
    %{owner: user!("owner")}
  end

  defp restore(key, nil), do: Application.delete_env(:platform, key)
  defp restore(key, value), do: Application.put_env(:platform, key, value)

  # A fresh agent called Ada for each route.
  defp routes(owner) do
    for {name, create} <- [
          messages: &metered_agent!/2,
          responses: &metered_codex_agent!/2,
          gemini: &metered_gemini_agent!/2
        ],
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

  defp body(:gemini, texts, tool_results) do
    turns = for text <- texts, do: %{role: "user", parts: [%{text: text}]}

    results =
      for text <- tool_results do
        part = %{functionResponse: %{name: "tool", response: %{output: text}}}
        %{role: "user", parts: [part]}
      end

    {"/google/v1beta/models/x:streamGenerateContent?alt=sse",
     Jason.encode!(%{contents: turns ++ results})}
  end

  # What the route's engine must be given for a refusal: never changed here.
  defp assert_refused(%{name: :messages}, conn, status) do
    assert %{"type" => "error", "error" => %{"type" => _, "message" => _}} =
             json_response(conn, status)
  end

  defp assert_refused(%{name: :responses}, conn, _status) do
    assert conn.status == 200
    assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
    assert [created, completed] = String.split(conn.resp_body, "\n\n", trim: true)
    assert "event: response.created\n" <> _ = created
    assert "event: response.completed\ndata: " <> json = completed
    assert %{"response" => %{"output" => [], "status" => "completed"}} = Jason.decode!(json)
  end

  defp assert_refused(%{name: :gemini}, conn, _status) do
    assert conn.status == 200
    assert ["text/event-stream" <> _] = get_resp_header(conn, "content-type")
    assert "data: " <> json = conn.resp_body

    assert %{"candidates" => [%{"finishReason" => "STOP", "content" => content}]} =
             Jason.decode!(json)

    assert content["parts"] == [%{"text" => ""}]
  end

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
    # Two are enough to go back and forth, one of them on the Gemini route.
    routes = [ada, bea] = owner |> routes() |> Enum.reject(&(&1.name == :responses))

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

    for path <- [
          "/v1/messages",
          "/v1/messages/count_tokens",
          "/openai/v1/responses",
          "/google/v1beta/models/x:streamGenerateContent"
        ] do
      assert build_conn()
             |> put_req_header("content-type", "application/json")
             |> post(@root <> path, Jason.encode!(%{input: channel_tag(message)}))
             |> json_response(401)
    end

    assert build_conn() |> get(@root <> "/v1/models") |> json_response(401)
    assert gateway_calls() == 0
    assert told(space) == []
  end
end
