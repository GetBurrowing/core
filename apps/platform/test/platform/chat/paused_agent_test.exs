defmodule Platform.Chat.PausedAgentTest do
  @moduledoc """
  What people see of a pause, and how the agent goes on by itself (task 01a2ad97), for
  Claude Code and Codex. The model calls go through the real relay, and what the agent is
  given is read off its runtime's topic.

  Mutants these name: deliver during the pause -> "messages during the pause"; one line
  for each message -> the same; nothing after the pause for work nobody wrote about ->
  "work of its own"; keep the messages in memory -> "a restart".
  """
  use PlatformWeb.ConnCase, async: false

  import Platform.AgentGuardFixtures
  import Platform.AgentUsageFixtures
  import Platform.WaitingMessageFixtures

  alias Platform.Chat
  alias Platform.Chat.{AgentResponder, PausedAgent, ReplyFailure}
  alias Platform.Chat.ReplyFailure.{Dedupe, Watchdog}
  alias Platform.Federation.{AttentionDispatch, RuntimePresence}
  alias Platform.Hosting.{AgentGuard, AgentPause, UsageNotices}
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Repo

  @root "/api/agents/llm"
  @break " did a lot in a short time and is taking a break; it goes on by itself in about "

  setup do
    presence = Process.whereis(RuntimePresence) || start_supervised!(RuntimePresence)
    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), presence)
    UsageNotices.reset_throttle()
    Dedupe.reset()
    link_codex!()
    guard!()

    on_exit(fn ->
      UsageNotices.reset_throttle()
      Dedupe.reset()
    end)

    %{owner: user!("owner")}
  end

  # A fresh agent on each engine, connected, with what it is given sent to the test.
  defp engines(owner) do
    for {name, create} <- [claude: &metered_agent!/2, codex: &metered_codex_agent!/2] do
      {agent, runtime} = create.(owner, "Ada #{System.unique_integer([:positive])}")
      {:ok, key, agent} = RelayKey.mint(agent)
      :ok = PlatformWeb.Endpoint.subscribe(AttentionDispatch.topic(runtime.runtime_id))
      connect!(runtime)

      on_exit(fn ->
        RuntimePresence.untrack(runtime.runtime_id)
        forget!(agent)
      end)

      %{name: name, agent: agent, runtime: runtime, key: key}
    end
  end

  defp connect!(runtime), do: RuntimePresence.track(runtime.runtime_id)

  # What the agent was given since the last look, in order.
  defp given(engine, seen \\ []) do
    topic = AttentionDispatch.topic(engine.runtime.runtime_id)

    receive do
      %{topic: ^topic, event: "attention", payload: payload} -> given(engine, [payload | seen])
    after
      0 -> Enum.reverse(seen)
    end
  end

  defp message_ids(payloads), do: Enum.map(payloads, &get_in(&1, [:signal, :message_id]))

  defp chat!(engine) do
    space = space!()
    seat = seat!(space, engine.agent)
    %{space: space, seat: seat, person: person!(space)}
  end

  # A person writes to the agent, and it is routed for `reason`.
  defp write!(chat, text, reason \\ :mention) do
    message = post!(chat.space, chat.person, text)

    :ok =
      AgentResponder.respond(%{
        reason: reason,
        participant_id: chat.seat.id,
        message_id: message.id,
        space_id: chat.space.id
      })

    message
  end

  # A model call of a turn about `text`.
  defp call(engine, text) do
    {path, body} =
      case engine.name do
        :claude ->
          {"/v1/messages", %{messages: [%{role: "user", content: text}]}}

        :codex ->
          {"/openai/v1/responses", %{input: [%{type: "message", role: "user", content: text}]}}
      end

    build_conn()
    |> put_req_header("authorization", "Bearer " <> engine.key)
    |> put_req_header("content-type", "application/json")
    |> post(@root <> path, Jason.encode!(body))
  end

  defp refused!(engine, text) do
    assert call(engine, text).status == if(engine.name == :claude, do: 403, else: 200)
  end

  defp trip!(engine), do: {:ok, _} = AgentGuard.trip(engine.agent, "requests")
  defp pickup(engine), do: Repo.reload!(engine.agent).metadata["usage"]["pickup"]
  # Oldest first.
  defp lines(space), do: space |> notices() |> Enum.sort_by(& &1.id) |> Enum.map(& &1.content)

  defp line(engine, minutes), do: engine.agent.name <> @break <> "#{minutes} minutes."

  test "messages during the pause: one line in each chat, each answered once, oldest first",
       %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      [one, two] = [chat!(engine), chat!(engine)]
      trip!(engine)

      first = write!(one, "first")
      second = write!(one, "second")
      move_clock!(3 * 60)
      third = write!(two, "third")
      fourth = write!(one, "fourth")

      assert given(engine) == []
      assert lines(one.space) == [line(engine, 10)]
      assert lines(two.space) == [line(engine, 7)]

      # Not yet.
      move_clock!(10 * 60 - 1)
      AgentPause.sweep()
      assert given(engine) == []

      move_clock!(10 * 60)
      AgentPause.sweep()

      payloads = given(engine)
      assert message_ids(payloads) == Enum.map([first, second, third, fourth], & &1.id)
      assert Enum.map(payloads, & &1.message.content) == ~w(first second third fourth)
      assert Enum.all?(payloads, &(&1.signal.reason == :mention))

      # Once.
      AgentPause.sweep()
      assert given(engine) == []
      assert pickup(engine) == nil

      # And as usual again.
      fifth = write!(one, "fifth")
      assert message_ids(given(engine)) == [fifth.id]
      assert length(lines(one.space)) == 1
    end
  end

  test "a turn that was cut short: the agent is told to go on, with who still waits",
       %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      chat = chat!(engine)
      message = write!(chat, "the big job")
      assert message_ids(given(engine)) == [message.id]

      trip!(engine)
      # Its next call, tried a few times, and a helper's, which carries no message.
      for _ <- 1..3, do: refused!(engine, channel_tag(message))
      refused!(engine, "a helper's work")
      assert lines(chat.space) == [line(engine, 10)]

      later = write!(chat, "and this")
      assert length(lines(chat.space)) == 1

      move_clock!(10 * 60)
      AgentPause.sweep()

      {prompts, messages} = engine |> given() |> Enum.split_with(&is_binary(&1.signal[:prompt]))
      assert message_ids(messages) == [later.id]

      assert [prompt] = Enum.filter(prompts, &(&1.signal.metadata[:space_id] == chat.space.id))
      assert prompt.signal.prompt =~ "Go on with the work that was cut off"
      assert prompt.signal.prompt =~ message.id
      assert prompt.signal.prompt =~ "the big job"
      # Claude Code has one conversation. Codex has one more, without a space, for the helper.
      assert length(prompts) == if(engine.name == :claude, do: 1, else: 2)

      # It goes on, and can be cut short once more: the person is told again.
      trip!(engine)
      refused!(engine, channel_tag(message))
      assert lines(chat.space) == [line(engine, 10), line(engine, 60)]
    end
  end

  test "work of its own goes on by itself, without anybody writing", %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      chat = chat!(engine)
      trip!(engine)
      task = ~s(<channel source="burrow" space_id="#{chat.space.id}" task_id="t">do it</channel>)
      refused!(engine, task)

      assert lines(chat.space) == [line(engine, 10)]
      move_clock!(10 * 60)
      AgentPause.sweep()

      assert [%{signal: signal}] = given(engine)
      assert signal.reason == :system_event
      assert signal.metadata.space_id == chat.space.id
      assert signal.prompt =~ "Go on with the work"
      refute signal.prompt =~ "still wait for your answer"
    end
  end

  test "a job with helpers goes on after the first pause and finishes", %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      Req.Test.stub(PlatformWeb.AgentLlmRelayController, &Req.Test.json(&1, %{"usage" => %{}}))
      chat = chat!(engine)
      message = write!(chat, "the big job")
      given(engine)
      text = channel_tag(message)

      # 90 calls, by helpers at once: 60 go through, and the job stops.
      work = fn calls ->
        1..calls
        |> Enum.chunk_every(6)
        |> Enum.flat_map(fn some ->
          some
          |> Enum.map(fn _ -> Task.async(fn -> call(engine, text) end) end)
          |> Task.await_many()
        end)
        |> Enum.count(&(&1.resp_body =~ "usage" and not (&1.resp_body =~ "agent_paused")))
      end

      done = work.(90)
      assert done == 60
      move_clock!(10 * 60)
      AgentPause.sweep()
      assert [%{signal: %{prompt: prompt}} | _] = given(engine)
      assert prompt =~ message.id
      assert work.(90 - done) == 30
      assert lines(chat.space) == [line(engine, 10)]
    end
  end

  test "a restart keeps what is open, and an agent that isn't connected gets it later",
       %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      chat = chat!(engine)
      cut = write!(chat, "cut short")
      trip!(engine)
      refused!(engine, channel_tag(cut))
      held = write!(chat, "held")
      given(engine)

      forget!(engine.agent)
      Dedupe.reset()
      RuntimePresence.untrack(engine.runtime.runtime_id)
      move_clock!(3600)
      AgentPause.sweep()
      AgentPause.sweep()
      assert given(engine) == []
      refute AgentGuard.paused?(Repo.reload!(engine.agent))

      connect!(engine.runtime)
      AgentPause.sweep()
      assert [prompt, message] = given(engine)
      assert prompt.signal.prompt =~ cut.id
      assert message.signal.message_id == held.id
      # Told before the restart.
      assert lines(chat.space) == [line(engine, 10)]
    end
  end

  test "an admin who resumes the agent has it pick up at once", %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      chat = chat!(engine)

      two_pauses!(engine.agent)
      trip!(engine)
      message = write!(chat, "hello")

      assert lines(chat.space) == [
               "#{engine.agent.name} has done a lot in a short time again and is paused " <>
                 "until an admin resumes it."
             ]

      admin = Platform.TenancyFixtures.root_admin!()
      {:ok, _} = AgentGuard.resume(admin, Repo.reload!(engine.agent))
      AgentPause.sweep()
      assert message_ids(given(engine)) == [message.id]
    end
  end

  test "what nobody addressed to it posts no line, and only the newest is kept", %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      [chat, other] = [chat!(engine), chat!(engine)]
      trip!(engine)
      for text <- ~w(a b), do: write!(chat, text, :active_agent)
      last = write!(chat, "c", :watch)
      elsewhere = write!(other, "d", :active_agent)
      assert lines(chat.space) == []

      asked = write!(chat, "asked")
      assert lines(chat.space) == [line(engine, 10)]

      move_clock!(10 * 60)
      AgentPause.sweep()
      assert message_ids(given(engine)) == Enum.map([last, elsewhere, asked], & &1.id)
    end
  end

  test "a message that was answered before the pause is not named again", %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      chat = chat!(engine)
      message = write!(chat, "quick one")
      given(engine)
      ReplyFailure.note_carried(engine.agent.id, [message.id])
      post!(chat.space, chat.seat, "done")

      trip!(engine)
      refused!(engine, channel_tag(message))
      move_clock!(10 * 60)
      AgentPause.sweep()
      assert [%{signal: %{prompt: prompt}}] = given(engine)
      refute prompt =~ message.id
    end
  end

  test "nor is one whose answer was still on its way when the pause began", %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      chat = chat!(engine)
      message = write!(chat, "quick one")
      given(engine)
      trip!(engine)
      refused!(engine, channel_tag(message))
      post!(chat.space, chat.seat, "done")

      move_clock!(10 * 60)
      AgentPause.sweep()
      assert [%{signal: %{prompt: prompt}}] = given(engine)
      refute prompt =~ message.id
    end
  end

  test "who waited for a cut-short turn is told when it fails afterwards", %{owner: owner} do
    for engine <- engines(owner) do
      guard!()
      chat = chat!(engine)
      message = write!(chat, "the big job")
      trip!(engine)
      refused!(engine, channel_tag(message))
      move_clock!(10 * 60)
      AgentPause.sweep()

      Req.Test.stub(PlatformWeb.AgentLlmRelayController, fn conn ->
        conn |> Plug.Conn.put_status(402) |> Req.Test.json(%{error: %{code: "out_of_credits"}})
      end)

      call(engine, channel_tag(message))
      assert List.last(lines(chat.space)) =~ "credits left"
      # The break, and then this.
      assert told(chat.space) == [message.id, message.id]
    end
  end

  test "the no-reply watchdog says nothing during a pause", %{owner: owner} do
    [engine | _] = engines(owner)
    chat = chat!(engine)
    message = write!(chat, "hello")
    trip!(engine)

    watch = %{agent_id: engine.agent.id, message_id: message.id, reason: :mention, final: true}
    assert ReplyFailure.no_response(watch) == :none
    assert lines(chat.space) == []

    # Positive control.
    {:ok, _} = AgentPause.resume(engine.agent)
    assert {:ok, _} = ReplyFailure.no_response(watch)
    Watchdog.disarm(engine.agent.id)
  end

  test "a Voice turn always gets its line, as it ends with nothing else", %{owner: owner} do
    [engine | _] = engines(owner)
    chat = chat!(engine)
    trip!(engine)
    write!(chat, "typed")

    {:ok, spoken} =
      Chat.post_message(%{
        space_id: chat.space.id,
        participant_id: chat.person.id,
        content_type: "text",
        content: "spoken",
        metadata: %{"input" => "on_device"}
      })

    signal = %{
      reason: :directed,
      participant_id: chat.seat.id,
      message_id: spoken.id,
      space_id: chat.space.id
    }

    :ok = AgentResponder.respond(signal)
    assert length(lines(chat.space)) == 2
  end

  test "the turn is about the last message in the conversation, not an older one", %{
    owner: owner
  } do
    for engine <- engines(owner) do
      guard!()
      [older, current] = [chat!(engine), chat!(engine)]
      tag = fn chat -> ~s(<channel space_id="#{chat.space.id}" task_id="t">do it</channel>) end
      trip!(engine)
      refused!(engine, tag.(older) <> tag.(current))
      assert lines(older.space) == []
      assert lines(current.space) == [line(engine, 10)]
      move_clock!(10 * 60)
      AgentPause.sweep()
      assert [%{signal: signal}] = given(engine)
      assert signal.metadata.space_id == current.space.id
    end
  end

  test "a space the agent isn't in is neither told nor gone back to", %{owner: owner} do
    [engine | _] = engines(owner)
    foreign = space!()
    trip!(engine)
    refused!(engine, ~s(<channel space_id="#{foreign.id}">x</channel>))
    assert lines(foreign) == []
    move_clock!(10 * 60)
    AgentPause.sweep()
    assert [%{signal: signal}] = given(engine)
    assert signal.metadata[:space_id] == nil
  end

  test "an agent that isn't paused holds nothing", %{owner: owner} do
    [engine | _] = engines(owner)
    chat = chat!(engine)
    message = post!(chat.space, chat.person)
    signal = %{reason: :mention, participant_id: chat.seat.id, message_id: message.id}
    context = %{agent: engine.agent, message: message, agent_participant: chat.seat}
    assert PausedAgent.hold(signal, context) == :not_paused
  end
end
