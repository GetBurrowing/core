defmodule Platform.Chat.ReplyFailureTest do
  @moduledoc """
  The visible reply-failure notice (task 01a10322 stage 1).

  Driven end to end: a user message mentions an agent, `AttentionRouter`
  routes it, `AgentResponder` fails, and `ReplyFailure` posts the notice. The
  notice must then route NOWHERE, which is pinned against the case that would
  otherwise catch it: the mention just armed the failed agent as the space's
  active agent, so an ordinary un-addressed system message IS routed back to
  it (the positive control below).
  """
  use Platform.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.Agents.{Agent, AgentRuntime, NativeAgents}
  alias Platform.Chat
  alias Platform.Chat.{AttentionRouter, Message, ReplyFailure}
  alias Platform.Federation.RuntimePresence
  alias Platform.Orchestration.ExecutionSpace
  alias Platform.Repo

  defmodule CodexAuthMissingChat do
    def chat(_message, _opts), do: {:error, {:codex_auth_missing, "no codex auth on this host"}}
  end

  setup do
    previous_module = Application.get_env(:platform, :chat_agent_module)
    previous_mode = Application.get_env(:platform, :chat_agent_dispatch_mode)
    previous_window = Application.get_env(:platform, :reply_failure_notice_dedupe_s)

    Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)

    on_exit(fn ->
      restore(:chat_agent_module, previous_module)
      restore(:chat_agent_dispatch_mode, previous_mode)
      restore(:reply_failure_notice_dedupe_s, previous_window)
    end)

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)

    presence = Process.whereis(RuntimePresence) || start_supervised!(RuntimePresence)
    Sandbox.allow(Repo, self(), presence)

    test_pid = self()
    handler_id = "reply-failure-test-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:platform, :chat, :attention_routed],
        fn _event, _measurements, meta, _ -> send(test_pid, {:routed, meta}) end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:platform, key)
  defp restore(key, value), do: Application.put_env(:platform, key, value)

  defp create_user do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "reply-failure-#{n}@example.com",
      name: "Reply Failure #{n}",
      oidc_sub: "oidc-reply-failure-#{n}"
    })
  end

  defp channel_with_user do
    {:ok, space} =
      Chat.create_space(%{
        name: "Reply failure",
        slug: "reply-failure-#{System.unique_integer([:positive])}",
        kind: "channel"
      })

    {:ok, user} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: "Alice",
        joined_at: DateTime.utc_now()
      })

    {space, user}
  end

  defp seat_agent(space, %Agent{} = agent) do
    {:ok, _} = Chat.ensure_space_agent(space.id, agent.id, role: "member")
    {:ok, participant} = Chat.add_agent_participant(space.id, agent, display_name: agent.name)
    participant
  end

  defp say(space, user, content) do
    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: user.id,
        content_type: "text",
        content: content
      })

    # Flush the router's own telemetry-driven routing of this message.
    :ok = GenServer.call(AttentionRouter, :__drain__)
    message
  end

  defp notices(space) do
    space.id
    |> Chat.list_messages(limit: 100)
    |> Enum.filter(&ReplyFailure.notice?/1)
  end

  describe "an offline native agent" do
    test "gets exactly one 'stopped' notice, and the notice routes nowhere" do
      {space, user} = channel_with_user()

      {:ok, ada, _rt} =
        NativeAgents.create(create_user().id, %{name: "Ada", harness: "claude_code"})

      ada_participant = seat_agent(space, ada)

      message = say(space, user, "@ada are you there?")

      # The explicit route repeats what the router's telemetry path already
      # did; the notice is still posted once.
      assert {:ok, [%{reason: :mention}]} = AttentionRouter.route(message)
      :ok = GenServer.call(AttentionRouter, :__drain__)

      assert [%Message{} = notice] = notices(space)
      assert notice.content_type == "system"

      assert notice.content ==
               "Ada couldn't reply to this message.\nAda is stopped."

      assert notice.metadata == %{
               "kind" => "reply_failure",
               "agent_id" => ada.id,
               "message_id" => message.id,
               "cause" => "stopped"
             }

      # Not routed: neither by the router's telemetry path nor on demand.
      notice_id = notice.id
      refute_received {:routed, %{message_id: ^notice_id}}
      assert {:ok, []} = AttentionRouter.route(notice)
      refute_received {:routed, %{message_id: ^notice_id}}

      # POSITIVE CONTROL: the mention armed Ada as the active agent, so an
      # ordinary un-addressed system message in the same space IS routed to
      # her. That is exactly what the notice would get without the exit.
      {:ok, system} = ExecutionSpace.ensure_system_participant(space.id)

      {:ok, plain} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: system.id,
          content_type: "system",
          content: "an ordinary system line"
        })

      ada_pid = ada_participant.id

      assert {:ok, [%{participant_id: ^ada_pid, reason: :active_agent}]} =
               AttentionRouter.route(plain)
    end

    test "a repeat inside the window still gives one notice" do
      {space, user} = channel_with_user()

      {:ok, ada, _rt} =
        NativeAgents.create(create_user().id, %{name: "Ada", harness: "claude_code"})

      seat_agent(space, ada)

      first = say(space, user, "@ada one")
      _second = say(space, user, "@ada two")
      # The same message dispatched again is also one notice.
      AttentionRouter.route(first)
      :ok = GenServer.call(AttentionRouter, :__drain__)

      assert [_one] = notices(space)
    end

    test "POSITIVE CONTROL: with a zero window, a second message gets its own notice" do
      Application.put_env(:platform, :reply_failure_notice_dedupe_s, 0)

      {space, user} = channel_with_user()

      {:ok, ada, _rt} =
        NativeAgents.create(create_user().id, %{name: "Ada", harness: "claude_code"})

      seat_agent(space, ada)

      first = say(space, user, "@ada one")
      _second = say(space, user, "@ada two")
      # Per (agent, message) still holds with no window.
      AttentionRouter.route(first)
      :ok = GenServer.call(AttentionRouter, :__drain__)

      assert length(notices(space)) == 2
    end

    test "an install-managed agent that should be running reads as unknown, not stopped" do
      {space, user} = channel_with_user()

      {:ok, ada, _rt} =
        NativeAgents.create(create_user().id, %{name: "Ada", harness: "claude_code"})

      {:ok, _} = NativeAgents.set_desired_state(ada, "running")
      seat_agent(space, ada)

      _ = say(space, user, "@ada hello")

      assert [%Message{metadata: %{"cause" => "unknown"}} = notice] = notices(space)
      assert notice.content =~ "Something went wrong before Ada could reply."
    end
  end

  describe "a system-event space" do
    test "gets no notice: nobody there is waiting for the reply" do
      Application.put_env(:platform, :chat_agent_module, CodexAuthMissingChat)

      {:ok, space} =
        Chat.create_space(%{
          name: "Quick — System Events",
          slug: "system-quick-#{System.unique_integer([:positive])}",
          kind: "system"
        })

      {:ok, quick} =
        %Agent{}
        |> Agent.changeset(%{
          slug: "quick-#{System.unique_integer([:positive])}",
          name: "Quick",
          status: "active"
        })
        |> Repo.insert()

      {:ok, _} = Chat.add_agent_participant(space.id, quick, display_name: "Quick")
      {:ok, system} = ExecutionSpace.ensure_system_participant(space.id)

      {:ok, dispatch} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: system.id,
          content_type: "text",
          content: "curate this"
        })

      context = %{agent: quick, message: dispatch}
      assert ReplyFailure.notify(context, {:codex_auth_missing, "x"}) == :skipped
      assert notices(space) == []
    end
  end

  describe "a built_in agent" do
    test "{:codex_auth_missing, _} gives the unknown cause and no further respond" do
      Application.put_env(:platform, :chat_agent_module, CodexAuthMissingChat)

      {space, user} = channel_with_user()

      {:ok, quick} =
        %Agent{}
        |> Agent.changeset(%{
          slug: "quick-#{System.unique_integer([:positive])}",
          name: "Quick",
          status: "active"
        })
        |> Repo.insert()

      assert quick.runtime_type == "built_in"
      seat_agent(space, quick)

      message = say(space, user, "@quick help")

      assert [notice] = notices(space)
      assert notice.metadata["cause"] == "unknown"
      assert notice.metadata["message_id"] == message.id

      assert notice.content ==
               "Quick couldn't reply to this message.\nSomething went wrong before Quick could reply."

      notice_id = notice.id
      refute_received {:routed, %{message_id: ^notice_id}}
    end
  end

  # Task 01a2239d stage 6 (review finding 2): a Voice turn ends only on its
  # notice, so it is claimed per message; other chat keeps the agent window.
  describe "voice turns" do
    setup do
      # The dispatch runs inside the router's drain, so the notice (or its
      # absence) is settled when the drain returns.
      previous_mode = Application.get_env(:platform, :chat_agent_dispatch_mode)
      Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)

      # Pin the failing chat module rather than inheriting it: a key another
      # suite left set to nil beats the QuickAgent default, and the dispatch
      # then raises `nil.chat/2` before any notice (CI run 46219301686, the
      # typed-DM case failed [0, 0] on the first pass). The file's setup
      # restores it.
      Application.put_env(:platform, :chat_agent_module, CodexAuthMissingChat)

      on_exit(fn ->
        if previous_mode,
          do: Application.put_env(:platform, :chat_agent_dispatch_mode, previous_mode),
          else: Application.delete_env(:platform, :chat_agent_dispatch_mode)
      end)

      agent =
        %Agent{}
        |> Agent.changeset(%{
          slug: "rf-voice-#{System.unique_integer([:positive])}",
          name: "Ada",
          status: "active"
        })
        |> Repo.insert!()

      {:ok, agent: agent}
    end

    # Through the real dispatch: AttentionRouter -> AgentResponder -> the
    # built-in path fails (no provider credentials) -> notify/2.
    test "two people's Voice turns to one agent inside the window each get a notice",
         %{agent: agent} do
      spaces =
        for n <- 1..2 do
          {:ok, conn} = Platform.Meetings.OnDeviceVoice.open(create_user(), agent)
          {:ok, _conn, turn} = Platform.Meetings.OnDeviceVoice.send_turn(conn, "hello", "rf-#{n}")
          assert ReplyFailure.voice_turn?(turn)
          :ok = GenServer.call(AttentionRouter, :__drain__)
          conn.space_id
        end

      for space_id <- spaces do
        assert [notice] = dm_notices(space_id)
        assert notice.metadata["agent_id"] == agent.id
      end
    end

    test "typed DMs keep the agent window: the second person's failure posts no notice",
         %{agent: agent} do
      spaces =
        for _ <- 1..2 do
          {:ok, space, message} = Chat.post_to_agent_dm(create_user().id, agent.id, "typed")
          refute ReplyFailure.voice_turn?(message)
          :ok = GenServer.call(AttentionRouter, :__drain__)
          space.id
        end

      assert spaces |> Enum.map(&length(dm_notices(&1))) == [1, 0]
    end
  end

  defp dm_notices(space_id) do
    space_id
    |> Chat.list_messages(limit: 100)
    |> Enum.filter(&ReplyFailure.notice?/1)
  end

  describe "copy" do
    test "line 2 matches the design canvas for every cause" do
      assert ReplyFailure.headline("Ada") == "Ada couldn't reply to this message."
      assert ReplyFailure.cause_line(:needs_login, "Ada") == "Ada's Claude login has expired."
      assert ReplyFailure.cause_line(:stopped, "Ada") == "Ada is stopped."

      assert ReplyFailure.cause_line(:crashed, "Ada") ==
               "Ada stopped unexpectedly while replying."

      assert ReplyFailure.cause_line(:unknown, "Ada") ==
               "Something went wrong before Ada could reply."
    end

    # Task 01a29f4c. Mutant M12: `agent_cause_line/3` without its Codex clause.
    test "T10 the line names ChatGPT for a Codex agent and Claude for a Claude Code agent" do
      for {harness, name, line} <- [
            {"codex", "Cody", "Cody isn't signed in to ChatGPT."},
            {"claude_code", "Ada", "Ada's Claude login has expired."}
          ] do
        {space, user} = channel_with_user()
        {:ok, agent, _rt} = NativeAgents.create(create_user().id, %{name: name, harness: harness})
        _ = seat_agent(space, agent)
        message = say(space, user, "hello")

        assert {:ok, notice} =
                 ReplyFailure.notify(%{agent: agent, message: message}, :auth_rejected)

        assert notice.metadata["cause"] == "needs_login"
        assert notice.content == "#{name} couldn't reply to this message.\n" <> line
        assert ReplyFailure.agent_cause_line(:stopped, agent) == "#{name} is stopped."
      end
    end
  end

  describe "metered usage causes (task 01a22e24 stage 3)" do
    alias Platform.Chat.ReplyFailure.Dedupe

    test "each usage cause has a line; none names an amount" do
      for cause <- ReplyFailure.usage_causes() do
        assert cause in ReplyFailure.causes()
        line = ReplyFailure.cause_line(cause, "Ada")
        assert line != ""
        refute line =~ "$"
        refute line == ReplyFailure.cause_line(:unknown, "Ada"), inspect(cause)
      end

      assert Enum.sort(ReplyFailure.usage_causes()) ==
               Enum.sort(~w(monthly_cap_reached out_of_credits price_not_configured
                            gateway_provider_unavailable agent_paused agent_usage_off)a)
    end

    test "notify_refused/4 posts ONE line for a native agent's waiting message, whatever the host observes" do
      {space, user} = channel_with_user()

      {:ok, ada, _rt} =
        NativeAgents.create(create_user().id, %{name: "Ada", harness: "claude_code"})

      _ = seat_agent(space, ada)
      message = say(space, user, "hello")
      Dedupe.reset()

      refuse = &ReplyFailure.notify_refused(ada.id, &1, %{}, :all)

      deliver = fn ->
        :ok = ReplyFailure.remember_delivery(%{agent: ada, message: message, reason: :mention})
      end

      assert refuse.(:monthly_cap_reached) == []

      deliver.()
      assert [{:ok, notice}] = refuse.(:monthly_cap_reached)
      assert notice.metadata["cause"] == "monthly_cap_reached"
      assert notice.metadata["detail"] == "llm_relay"
      assert notice.metadata["message_id"] == message.id

      assert notice.content ==
               "Ada couldn't reply to this message.\n" <>
                 ReplyFailure.cause_line(:monthly_cap_reached, "Ada")

      # The record was consumed: the harness's retries post nothing more.
      assert refuse.(:monthly_cap_reached) == []
      assert [_] = notices(space)

      # An unknown cause is never posted.
      deliver.()
      assert refuse.(:something_else) == []
    end
  end

  # An agent whose runtime is connected, so the router really delivers to it
  # and `AgentResponder` records the delivery with the reason it routed.
  defp online_agent(name) do
    n = System.unique_integer([:positive])

    runtime =
      Repo.insert!(%AgentRuntime{
        owner_user_id: create_user().id,
        status: "active",
        runtime_id: "rt-refused-#{n}",
        display_name: "refused-#{n}"
      })

    RuntimePresence.track(runtime.runtime_id)
    on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)

    %Agent{}
    |> Agent.changeset(%{
      slug: "#{String.downcase(name)}-#{n}",
      name: name,
      status: "active",
      runtime_type: "external",
      runtime_id: runtime.id
    })
    |> Repo.insert!()
  end

  defp dm(user, agent, content) do
    {:ok, space, message} = Chat.post_to_agent_dm(user.id, agent.id, content)
    :ok = GenServer.call(AttentionRouter, :__drain__)
    {space, message}
  end

  defp told(space),
    do: space |> notices() |> Enum.map(& &1.metadata["message_id"]) |> Enum.sort()

  defp refuse(agent, scope \\ :all, cause \\ :out_of_credits),
    do: ReplyFailure.notify_refused(agent.id, cause, %{}, scope)

  # What `AgentResponder` records after a delivery, for a reason a test picks.
  defp deliver(agent, message, reason) do
    :ok = ReplyFailure.remember_delivery(%{agent: agent, message: message, reason: reason})
    message
  end

  # The live waiting record, read without consuming it.
  defp waiting(agent, message) do
    case :ets.lookup(:chat_reply_failure_notices, {:waiting, agent.id, message.id}) do
      [{_key, _expires_at, info}] -> info
      [] -> nil
    end
  end

  defp post_as(space, participant, content, attrs \\ %{}) do
    {:ok, message} =
      Chat.post_message(
        Map.merge(
          %{
            space_id: space.id,
            participant_id: participant.id,
            content_type: "text",
            content: content
          },
          attrs
        )
      )

    :ok = GenServer.call(AttentionRouter, :__drain__)
    message
  end

  defp agent_seat(space, agent), do: Chat.get_agent_participant(space.id, agent.id)

  describe "refused model calls (task 01a29c15)" do
    alias Platform.Chat.ReplyFailure.Dedupe

    # Typed out, not built by calling the functions under test.
    @headline "Ada couldn't reply to this message."
    @lines [
      {:monthly_cap_reached, %{},
       "Ada can't reply: this install reached its monthly limit. Ask an admin to raise it."},
      {:out_of_credits, %{},
       "Ada can't reply: this install has no agent credits left. Ask an admin."},
      {:price_not_configured, %{}, "Ada can't reply: its model isn't available right now."},
      {:gateway_provider_unavailable, %{},
       "Ada can't reply right now: the model service is down."},
      {:gateway_provider_unavailable, %{"provider_label" => "OpenAI"},
       "Ada can't reply right now: OpenAI's model service is down."},
      {:agent_paused, %{}, "Ada is paused for spending too fast. Ask an admin to resume it."},
      {:agent_usage_off, %{}, "Agent usage is off for this install. Ask an admin."}
    ]

    setup do
      # The window at its default, 300 s: every test sends back to back.
      Application.delete_env(:platform, :reply_failure_notice_dedupe_s)
      assert ReplyFailure.dedupe_window_ms() == 300_000
      Dedupe.reset()
    end

    test "every cause: two addressed messages from one person get a line each" do
      assert @lines |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort() ==
               Enum.sort(ReplyFailure.usage_causes())

      for {cause, details, line} <- @lines do
        ada = online_agent("Ada")
        person = create_user()

        {space, first} = dm(person, ada, "one")
        assert [{:ok, _}] = ReplyFailure.notify_refused(ada.id, cause, details, :all)
        {^space, second} = dm(person, ada, "two")
        assert [{:ok, _}] = ReplyFailure.notify_refused(ada.id, cause, details, :all)

        assert told(space) == [first.id, second.id], inspect(cause)

        for notice <- notices(space) do
          assert notice.content == @headline <> "\n" <> line
          assert notice.metadata["cause"] == Atom.to_string(cause)
          assert notice.metadata["detail"] == "llm_relay"
        end
      end
    end

    test "every cause: two people in two DMs get a line each" do
      for {cause, details, line} <- @lines do
        ada = online_agent("Ada")

        for _ <- 1..2 do
          {space, message} = dm(create_user(), ada, "hello")
          assert [{:ok, _}] = ReplyFailure.notify_refused(ada.id, cause, details, :all)
          assert told(space) == [message.id], inspect(cause)
          assert [%{content: content}] = notices(space)
          assert content == @headline <> "\n" <> line
        end
      end
    end

    test "each addressed reason, a thread post included, gives a line per message" do
      ada = online_agent("Ada")
      bea = online_agent("Bea")
      {space, person} = channel_with_user()
      seat_agent(space, ada)
      seat_agent(space, bea)

      question = post_as(space, agent_seat(space, ada), "which one?")
      {:ok, thread} = Chat.create_thread_for_message(space.id, question.id)
      reply_to = %{metadata: %{"reply_to_message_id" => question.id}}

      posts = [
        {:mention, "@#{ada.slug} look", %{}},
        {:multi_mention, "@#{ada.slug} and @#{bea.slug} look", %{}},
        {:reply, "the blue one", reply_to},
        {:reply, "in the thread", %{thread_id: thread.id}}
      ]

      expected =
        for {reason, content, attrs} <- posts, _ <- 1..2 do
          message = post_as(space, person, content, attrs)
          assert %{reason: ^reason} = waiting(ada, message)
          assert [{:ok, notice}] = refuse(ada)
          assert notice.metadata["message_id"] == message.id
          assert notice.thread_id == message.thread_id
          message.id
        end

      assert length(expected) == 8
      assert told(space) == expected

      # The message naming both agents: one line per agent.
      assert [{:ok, _}, {:ok, _}] = refuse(bea)

      dm_person = create_user()
      {_space, message} = dm(dm_person, ada, "hello")
      assert %{reason: :directed} = waiting(ada, message)
      assert [{:ok, _}] = refuse(ada)
    end

    test "ambient messages share one line per window, and the next window has its own" do
      ada = online_agent("Ada")
      {space, person} = channel_with_user()
      seat_agent(space, ada)

      {:ok, other} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: Ecto.UUID.generate(),
          display_name: "Bob",
          joined_at: DateTime.utc_now()
        })

      # The mention arms Ada, so what follows reaches her unaddressed.
      mention = post_as(space, person, "@#{ada.slug} hello")
      refuse(ada)

      [first | _] =
        for n <- 1..10, author <- [person, other] do
          message = post_as(space, author, "chatter #{n}")
          assert %{reason: :active_agent} = waiting(ada, message)
          refuse(ada)
          message
        end

      assert told(space) == [mention.id, first.id]

      # Addressed inside the open window: its own line.
      again = post_as(space, other, "@#{ada.slug} hello?")
      refuse(ada)
      assert told(space) == [mention.id, first.id, again.id]

      # Past the window, the limit has expired.
      Dedupe.sweep(System.monotonic_time(:millisecond) + ReplyFailure.dedupe_window_ms() + 1)
      later = post_as(space, person, "more chatter")
      refuse(ada)
      assert told(space) == [mention.id, first.id, again.id, later.id]
    end

    test "two agents messaging each other: one line per agent, and a person still gets theirs" do
      ada = online_agent("Ada")
      bea = online_agent("Bea")
      {space, person} = channel_with_user()
      ada_seat = seat_agent(space, ada)
      bea_seat = seat_agent(space, bea)

      for n <- 1..10, {author, to} <- [{ada_seat, bea}, {bea_seat, ada}] do
        # The author snapshot is the caller's to set; it makes nobody a person.
        message = post_as(space, author, "ping #{n}", %{author_participant_type: "user"})
        assert message.author_participant_type == "user"
        deliver(to, message, :mention)
        refuse(to)
      end

      assert notices(space) |> Enum.map(& &1.metadata["agent_id"]) |> Enum.sort() ==
               Enum.sort([ada.id, bea.id])

      message = post_as(space, person, "@#{ada.slug} are you there?")
      assert [{:ok, notice}] = refuse(ada)
      assert notice.metadata["message_id"] == message.id
      assert length(notices(space)) == 3
    end

    test "a system author, or a participant that is gone, is not a person" do
      ada = online_agent("Ada")
      {space, person} = channel_with_user()
      {:ok, system} = ExecutionSpace.ensure_system_participant(space.id)

      mail = for n <- 1..2, do: post_as(space, system, "mail #{n}")
      for message <- mail, do: deliver(ada, message, :mention)
      assert [{:ok, _}, :deduped] = refuse(ada)

      orphan = %{post_as(space, person, "hi") | participant_id: Ecto.UUID.generate()}
      context = %{agent: ada, message: orphan, reason: :mention}
      assert ReplyFailure.notify(context, {:usage, :out_of_credits, %{}}) == :deduped
    end

    test "30 calls for one message, five at a time: one line" do
      ada = online_agent("Ada")
      {space, message} = dm(create_user(), ada, "hello")

      results =
        for _ <- 1..6 do
          1..5
          |> Enum.map(fn _ -> Task.async(fn -> refuse(ada, {:carried, [message.id]}) end) end)
          |> Task.await_many(10_000)
        end

      assert told(space) == [message.id]
      # And only one call got the message to tell at all.
      assert [{:ok, _}] = List.flatten(results)
    end

    test "two waiting messages in one call: a line under each, newest told first" do
      ada = online_agent("Ada")
      {space_a, first} = dm(create_user(), ada, "one")
      {space_b, second} = dm(create_user(), ada, "two")
      test_pid = self()

      details = fn ->
        send(test_pid, :details_read)
        %{"code" => "out_of_credits"}
      end

      assert [{:ok, newest}, {:ok, oldest}] =
               ReplyFailure.notify_refused(
                 ada.id,
                 :out_of_credits,
                 details,
                 {:carried, [first.id, second.id]}
               )

      assert newest.metadata["message_id"] == second.id
      assert oldest.metadata["message_id"] == first.id
      assert newest.metadata["usage"] == %{"code" => "out_of_credits"}
      assert told(space_a) == [first.id]
      assert told(space_b) == [second.id]

      # Read once for the call, and not at all when nobody is left to tell.
      assert_received :details_read
      refute_received :details_read
      assert ReplyFailure.notify_refused(ada.id, :out_of_credits, details, :all) == []
      refute_received :details_read
    end

    test "only the carried messages are told; an empty set tells nobody" do
      ada = online_agent("Ada")
      {space_a, first} = dm(create_user(), ada, "one")
      {space_b, second} = dm(create_user(), ada, "two")

      assert refuse(ada, {:carried, []}) == []
      assert [{:ok, _}] = refuse(ada, {:carried, [second.id, Ecto.UUID.generate()]})
      assert told(space_a) == []
      assert told(space_b) == [second.id]

      # Another agent's call takes nothing of Ada's.
      assert refuse(online_agent("Bea"), {:carried, [first.id]}) == []
      assert ReplyFailure.notify_refused(ada.id, :something_else, %{}, :all) == []
      assert [{:ok, _}] = refuse(ada)
      assert told(space_a) == [first.id]
    end

    test "a message that cannot be read, or details that raise, cost nobody else a line" do
      ada = online_agent("Ada")
      {space, message} = dm(create_user(), ada, "one")
      :ok = Dedupe.put_waiting(ada.id, %{message_id: "not-a-uuid", reason: :mention})

      raising = fn -> raise "no details" end
      results = ReplyFailure.notify_refused(ada.id, :monthly_cap_reached, raising, :all)

      assert [{:ok, _}] = results
      assert told(space) == [message.id]
    end

    test "answered: the agent posted after a call carried the message" do
      ada = online_agent("Ada")
      {space, message} = dm(create_user(), ada, "one")

      :ok = ReplyFailure.note_carried(ada.id, [message.id])
      post_as(space, agent_seat(space, ada), "done")

      assert refuse(ada) == []
      assert told(space) == []
    end

    test "a reply to message 1 does not answer message 2, which no call had carried" do
      ada = online_agent("Ada")
      person = create_user()
      {space, first} = dm(person, ada, "one")
      :ok = ReplyFailure.note_carried(ada.id, [first.id])
      {^space, second} = dm(person, ada, "two")
      post_as(space, agent_seat(space, ada), "the answer to one")

      # The next call carries both, and is refused.
      :ok = ReplyFailure.note_carried(ada.id, [first.id, second.id])
      assert [{:ok, _}] = refuse(ada, {:carried, [first.id, second.id]})
      assert told(space) == [second.id]
    end

    test "a message no call ever carried is unanswered, whatever the agent posted" do
      ada = online_agent("Ada")
      {space, message} = dm(create_user(), ada, "one")
      post_as(space, agent_seat(space, ada), "about something else")

      assert [{:ok, _}] = refuse(ada)
      assert told(space) == [message.id]
    end

    test "a redelivery keeps when the message was first carried" do
      ada = online_agent("Ada")
      {space, message} = dm(create_user(), ada, "one")
      :ok = ReplyFailure.note_carried(ada.id, [message.id])
      assert %{seen_at: %DateTime{} = seen_at} = waiting(ada, message)

      deliver(ada, message, :directed)
      :ok = ReplyFailure.note_carried(ada.id, [message.id])
      assert %{seen_at: ^seen_at} = waiting(ada, message)

      post_as(space, agent_seat(space, ada), "done")
      assert refuse(ada) == []
    end

    test "a missing table fails no model call" do
      ada = online_agent("Ada")
      {space, message} = dm(create_user(), ada, "one")
      :ets.rename(:chat_reply_failure_notices, :chat_reply_failure_notices_gone)

      try do
        assert ReplyFailure.note_carried(ada.id, [message.id]) == :ok
        assert refuse(ada) == []
      after
        :ets.rename(:chat_reply_failure_notices_gone, :chat_reply_failure_notices)
      end

      # Positive control: the record is still there once the table is.
      assert [{:ok, _}] = refuse(ada)
      assert told(space) == [message.id]
    end

    test "a call refused more than ten minutes after the message still gives its line" do
      ada = online_agent("Ada")
      {space, message} = dm(create_user(), ada, "a long one")

      # The same delivery, made eleven minutes ago.
      [info] = Dedupe.take_waiting(ada.id, :all)
      then_ms = System.monotonic_time(:millisecond) - 11 * 60_000
      :ok = Dedupe.put_pending(ada.id, info, then_ms)
      :ok = Dedupe.put_waiting(ada.id, info, then_ms)
      Dedupe.sweep()

      assert Dedupe.take_pending(ada.id) == nil
      assert [{:ok, _}] = refuse(ada, {:carried, [message.id]})
      assert told(space) == [message.id]
    end
  end

  describe "Dedupe waiting records (task 01a29c15)" do
    alias Platform.Chat.ReplyFailure.{Dedupe, Watchdog}

    test "one outlives the pending delivery and dies at its own limit" do
      id = Ecto.UUID.generate()
      ttl = Dedupe.waiting_ttl_ms()
      assert ttl == Watchdog.busy_max_ms() + 5 * 60_000
      put = fn -> Dedupe.put_waiting(id, %{message_id: "m", reason: :mention}, 0) end

      put.()
      Dedupe.sweep(Dedupe.pending_ttl_ms() + 1)

      assert [%{message_id: "m", reason: :mention, seen_at: nil}] =
               Dedupe.take_waiting(id, :all, ttl - 1)

      assert Dedupe.take_waiting(id, :all, 1) == []

      for scope <- [:all, {:carried, ["m"]}] do
        put.()
        assert Dedupe.take_waiting(id, scope, ttl) == []
      end

      put.()
      assert Dedupe.sweep(ttl) >= 1
      assert Dedupe.take_waiting(id, :all, 1) == []
    end

    test "a live record is kept and an expired one replaced" do
      id = Ecto.UUID.generate()
      ttl = Dedupe.waiting_ttl_ms()
      :ok = Dedupe.put_waiting(id, %{message_id: "m", reason: :mention}, 0)
      :ok = Dedupe.mark_seen(id, ["m", "unknown"], 1)

      :ok = Dedupe.put_waiting(id, %{message_id: "m", reason: :watch}, ttl - 1)
      :ok = Dedupe.mark_seen(id, ["m"], ttl)
      assert [%{reason: :mention, seen_at: %DateTime{}}] = Dedupe.take_waiting(id, :all, 1)

      :ok = Dedupe.put_waiting(id, %{message_id: "m", reason: :mention}, 0)
      :ok = Dedupe.mark_seen(id, ["m"], 1)
      :ok = Dedupe.put_waiting(id, %{message_id: "m", reason: :watch}, ttl)
      assert [%{reason: :watch, seen_at: nil}] = Dedupe.take_waiting(id, :all, ttl)
    end

    test "marking a message that was just taken does not bring it back" do
      id = Ecto.UUID.generate()
      :ok = Dedupe.put_waiting(id, %{message_id: "m", reason: :mention})
      assert [_] = Dedupe.take_waiting(id, {:carried, ["m", "m"]})
      :ok = Dedupe.mark_seen(id, ["m"])
      assert Dedupe.take_waiting(id, :all) == []
    end
  end
end
