defmodule Platform.Chat.ReplyFailureObservedTest do
  @moduledoc """
  Reply-failure notices for failures the AGENT HOST observes (task 01a10322
  stage 7).

  The behavioural gate found a native agent whose runtime could be connected
  while Claude Code could not run a turn (a well-formed but invalid API key),
  and one stuck before Claude's input box. Neither failed the dispatch, so
  neither produced a notice with the right action. Pinned here:

    * a delivered message gets its notice when the host then reports
      `needs_login` (action Log in) or `crashed` (action Restart <Name>), once;
    * a message the agent already answered gets none;
    * an agent already observed `needs_login` is not dispatched to at all,
      and the person gets the notice at once;
    * every notice clears the agent's "is thinking…" indicator.
  """
  use PlatformWeb.ChannelCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.AgentHost
  alias Platform.Agents.{Agent, NativeAgents}
  alias Platform.Chat
  alias Platform.Chat.{AttentionRouter, Message, ReplyFailure}
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Chat.ReplyFailure.{Dedupe, Watchdog}
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias PlatformWeb.Components.ReplyFailureRow

  @token "agent-host-token-01a10322-s7-observed"

  setup do
    previous_token = Application.get_env(:platform, :agent_host_token)
    previous_mode = Application.get_env(:platform, :chat_agent_dispatch_mode)
    previous_window = Application.get_env(:platform, :reply_failure_notice_dedupe_s)
    Application.put_env(:platform, :agent_host_token, @token)
    Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)
    # Each test posts several notices for one agent on purpose.
    Application.put_env(:platform, :reply_failure_notice_dedupe_s, 0)

    on_exit(fn ->
      restore(:agent_host_token, previous_token)
      restore(:chat_agent_dispatch_mode, previous_mode)
      restore(:reply_failure_notice_dedupe_s, previous_window)
    end)

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)
    presence = Process.whereis(RuntimePresence) || start_supervised!(RuntimePresence)
    Sandbox.allow(Repo, self(), presence)

    n = System.unique_integer([:positive])

    owner =
      Repo.insert!(%User{
        email: "observed-#{n}@example.com",
        name: "Observed #{n}",
        oidc_sub: "oidc-observed-#{n}"
      })

    {:ok, agent, _runtime} =
      NativeAgents.create(owner.id, %{name: "Bea#{n}", harness: "claude_code"})

    {:ok, _} = NativeAgents.set_desired_state(agent, "running")

    {:ok, space} =
      Chat.create_space(%{name: "Observed", slug: "observed-#{n}", kind: "channel"})

    {:ok, user} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: owner.id,
        display_name: "Owner",
        joined_at: DateTime.utc_now()
      })

    {:ok, _} = Chat.ensure_space_agent(space.id, agent.id, role: "member")
    {:ok, agent_p} = Chat.add_agent_participant(space.id, agent, display_name: agent.name)

    channel = join_host!()
    inventory!(channel, [%{"agent_id" => agent.id, "state" => "running"}])

    %{owner: owner, agent: agent, space: space, user: user, agent_p: agent_p, channel: channel}
  end

  defp restore(key, nil), do: Application.delete_env(:platform, key)
  defp restore(key, value), do: Application.put_env(:platform, key, value)

  defp join_host! do
    {:ok, socket} =
      connect(PlatformWeb.AgentHostSocket, %{},
        connect_info: %{x_headers: [{"x-agent-host-token", @token}]}
      )

    {:ok, _reply, channel} = subscribe_and_join(socket, "agent_host:control", %{})
    channel
  end

  defp inventory!(channel, agents) do
    ref = push(channel, "host.inventory", %{"profile" => "contained", "agents" => agents})
    assert_reply ref, :ok
  end

  defp report!(channel, agent, state, extra \\ %{}) do
    ref =
      push(channel, "agent.state", Map.merge(%{"agent_id" => agent.id, "state" => state}, extra))

    assert_reply ref, :ok
  end

  # A user message the agent's runtime received: what AgentResponder records
  # after a successful broadcast.
  defp delivered!(ctx, text, reason \\ :mention) do
    %{space: space, user: user, agent: agent, agent_p: agent_p} = ctx

    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: user.id,
        content_type: "text",
        content: text
      })

    :ok =
      ReplyFailure.remember_delivery(%{
        agent: agent,
        message: message,
        agent_participant: agent_p,
        reason: reason
      })

    message
  end

  # Which message each line is under, and its cause, oldest first.
  defp told(space) do
    space
    |> notices()
    |> Enum.sort_by(& &1.id)
    |> Enum.map(&{&1.metadata["message_id"], &1.metadata["cause"]})
  end

  # Every armed watch has given its verdict AND that verdict is finished: a
  # watch is dropped before its verdict runs, in a task that may wait up to
  # 10 s for the agent host.
  defp watchdog_done! do
    assert Enum.any?(1..100, fn _ ->
             Watchdog.watches() == [] or (Process.sleep(50) && false)
           end)

    for pid <- Task.Supervisor.children(Platform.TaskSupervisor) do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 12_000
    end
  end

  defp notices(space) do
    space.id |> Chat.list_messages(limit: 100) |> Enum.filter(&ReplyFailure.notice?/1)
  end

  describe "a delivered message, then the host observes a failure" do
    test "needs_login: exactly one notice, cause needs_login, action Log in", ctx do
      %{channel: channel, agent: agent, space: space} = ctx
      message = delivered!(ctx, "reply with the word PONG")

      report!(channel, agent, "needs_login", %{
        "detail" => "auth_error",
        "login" => %{"step" => "auth_error"}
      })

      assert [%Message{} = notice] = notices(space)
      assert notice.metadata["cause"] == "needs_login"
      assert notice.metadata["message_id"] == message.id

      assert notice.content ==
               "#{agent.name} couldn't reply to this message.\n#{agent.name}'s Claude login has expired."

      assert ReplyFailureRow.action_label(notice.metadata["cause"], agent.name) == "Log in"

      # The same state reported again is not a new failure.
      report!(channel, agent, "needs_login", %{"detail" => "auth_error"})
      assert [_one] = notices(space)
    end

    test "crashed (stuck before Claude's input box): cause crashed, action Restart", ctx do
      %{channel: channel, agent: agent, space: space} = ctx
      _ = delivered!(ctx, "hello?")

      report!(channel, agent, "crashed", %{"detail" => "stuck: Claude's input box did not appear"})

      assert [%Message{metadata: %{"cause" => "crashed"}} = notice] = notices(space)
      assert notice.content =~ "#{agent.name} stopped unexpectedly while replying."
      assert ReplyFailureRow.action_label("crashed", agent.name) == "Restart #{agent.name}"
    end

    test "POSITIVE CONTROL: without a delivery, the same transition posts nothing", ctx do
      %{channel: channel, agent: agent, space: space} = ctx
      report!(channel, agent, "needs_login")
      assert notices(space) == []
    end

    test "a message the agent already answered gets no notice", ctx do
      %{channel: channel, agent: agent, space: space, agent_p: agent_p} = ctx
      _ = delivered!(ctx, "first")

      {:ok, _reply} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: agent_p.id,
          content_type: "text",
          content: "PONG"
        })

      report!(channel, agent, "crashed")
      assert notices(space) == []
    end

    # The POSITIVE CONTROL of "a message nobody addressed to the agent keeps
    # the window" below: with the window free it does get its line.
    test "a message nobody addressed to the agent gets a line, and holds the window", ctx do
      Application.put_env(:platform, :reply_failure_notice_dedupe_s, 300)
      %{channel: channel, agent: agent, space: space} = ctx
      first = delivered!(ctx, "a remark to the room", :active_agent)
      report!(channel, agent, "needs_login", %{"detail" => "auth_error"})
      assert told(space) == [{first.id, "needs_login"}]

      report!(channel, agent, "running")
      _ = delivered!(ctx, "another remark", :active_agent)
      report!(channel, agent, "needs_login", %{"detail" => "auth_error"})
      assert told(space) == [{first.id, "needs_login"}]
    end

    test "a running report consumes nothing: the later failure still finds the delivery", ctx do
      %{channel: channel, agent: agent, space: space} = ctx
      _ = delivered!(ctx, "first")
      report!(channel, agent, "starting")
      report!(channel, agent, "needs_login")
      assert [%Message{metadata: %{"cause" => "needs_login"}}] = notices(space)
    end

    test "the notice clears the agent's typing indicator", ctx do
      %{channel: channel, agent: agent, space: space, agent_p: agent_p} = ctx
      :ok = ChatPubSub.subscribe(space.id)
      _ = delivered!(ctx, "are you there")

      report!(channel, agent, "needs_login")

      pid = agent_p.id
      assert_receive {:agent_typing, %{participant_id: ^pid, typing: false}}
    end
  end

  # Task 01a29d2c. The host reports an expired sign-in before the watchdog
  # looks, so `notify_pending/1` is the first to claim the message. Without the
  # delivery's reason it used the per-agent window: the message was claimed, no
  # line was posted, and the watchdog's own claim was then a duplicate.
  # Mutant: drop the reason from the pending record, or do not pass it on →
  # the first three tests find no line.
  describe "a sign-in that expires less than five minutes after a failure line" do
    setup ctx do
      Application.put_env(:platform, :reply_failure_notice_dedupe_s, 300)
      Application.put_env(:platform, :native_reply_watchdog_ms, 1_000)

      on_exit(fn ->
        Application.put_env(:platform, :native_reply_watchdog_ms, false)
        Watchdog.disarm(ctx.agent.id)
      end)

      # A crash posts its line per agent window, so the window is held now.
      first = delivered!(ctx, "the first question")
      report!(ctx.channel, ctx.agent, "crashed")
      assert told(ctx.space) == [{first.id, "crashed"}]
      report!(ctx.channel, ctx.agent, "running")

      %{first: first}
    end

    test "the message that meets it gets exactly one line, and no second one", ctx do
      message = delivered!(ctx, "the second question")
      report!(ctx.channel, ctx.agent, "needs_login", %{"detail" => "auth_error"})
      expected = [{ctx.first.id, "crashed"}, {message.id, "needs_login"}]

      assert told(ctx.space) == expected
      watchdog_done!()
      assert told(ctx.space) == expected

      # And again: renewed, then expired once more.
      report!(ctx.channel, ctx.agent, "running")
      third = delivered!(ctx, "the third question")
      report!(ctx.channel, ctx.agent, "needs_login", %{"detail" => "auth_error"})
      watchdog_done!()
      assert told(ctx.space) == expected ++ [{third.id, "needs_login"}]
    end

    test "a second person's message gets exactly one line too", ctx do
      n = System.unique_integer([:positive])

      other =
        Repo.insert!(%User{
          email: "observed-other-#{n}@example.com",
          name: "Other",
          oidc_sub: "oidc-observed-other-#{n}"
        })

      {:ok, second} =
        Chat.add_participant(ctx.space.id, %{
          participant_type: "user",
          participant_id: other.id,
          display_name: "Other",
          joined_at: DateTime.utc_now()
        })

      message = delivered!(%{ctx | user: second}, "a question from someone else")
      report!(ctx.channel, ctx.agent, "needs_login", %{"detail" => "auth_error"})
      watchdog_done!()

      assert told(ctx.space) == [{ctx.first.id, "crashed"}, {message.id, "needs_login"}]
    end

    # A new daemon has forgotten its verdict: it reports the agent running, and
    # needs_login again only after it has asked, some 10 s later.
    test "a message sent just after a restart of the host's daemon gets exactly one line", ctx do
      report!(ctx.channel, ctx.agent, "needs_login", %{"detail" => "auth_error"})
      watchdog_done!()

      Process.unlink(ctx.channel.channel_pid)
      assert_reply leave(ctx.channel), :ok
      channel = join_host!()
      inventory!(channel, [%{"agent_id" => ctx.agent.id, "state" => "running"}])
      assert %{state: :running} = AgentHost.status(ctx.agent)

      message = delivered!(ctx, "are you back?")
      report!(channel, ctx.agent, "needs_login", %{"detail" => "auth_error"})
      watchdog_done!()

      assert told(ctx.space) == [{ctx.first.id, "crashed"}, {message.id, "needs_login"}]
    end

    test "a message nobody addressed to the agent keeps the window", ctx do
      _ = delivered!(ctx, "a remark to the room", :active_agent)
      report!(ctx.channel, ctx.agent, "needs_login", %{"detail" => "auth_error"})
      watchdog_done!()
      assert told(ctx.space) == [{ctx.first.id, "crashed"}]
    end

    test "a crash keeps the window, also for an addressed message", ctx do
      _ = delivered!(ctx, "the second question")
      report!(ctx.channel, ctx.agent, "crashed")
      watchdog_done!()
      assert told(ctx.space) == [{ctx.first.id, "crashed"}]
    end
  end

  describe "an agent already observed needs_login" do
    test "is not dispatched to; the mention gets the Log in notice at once", ctx do
      %{channel: channel, agent: agent, space: space, user: user, agent_p: agent_p} = ctx
      report!(channel, agent, "needs_login")
      assert %{state: :needs_login} = AgentHost.status(agent)
      assert ReplyFailure.refuse_dispatch_cause(agent) == :needs_login

      :ok = ChatPubSub.subscribe(space.id)

      {:ok, message} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: user.id,
          content_type: "text",
          content: "@#{agent.slug} reply with the word PONG"
        })

      :ok = GenServer.call(AttentionRouter, :__drain__)

      assert [%Message{} = notice] = notices(space)
      assert notice.metadata["cause"] == "needs_login"
      assert notice.metadata["message_id"] == message.id
      # Nothing was remembered as delivered: it was never sent.
      assert Dedupe.take_pending(agent.id) == nil

      pid = agent_p.id
      assert_receive {:agent_typing, %{participant_id: ^pid, typing: false}}
    end

    # Task 01a27560 stage 2. Mutant: drop the per-message claim for an
    # addressed needs_login (or the reason passed by dispatch_to_external/2)
    # → the second person's message is deduped by the agent window.
    test "two people addressing a needs_login agent inside the dedupe window are each told",
         ctx do
      Application.put_env(:platform, :reply_failure_notice_dedupe_s, 300)
      %{channel: channel, agent: agent, space: space, user: user} = ctx
      report!(channel, agent, "needs_login", %{"detail" => "auth_error"})

      second_owner =
        Repo.insert!(%User{
          email: "observed-second-#{System.unique_integer([:positive])}@example.com",
          name: "Second",
          oidc_sub: "oidc-observed-second-#{System.unique_integer([:positive])}"
        })

      {:ok, second} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: second_owner.id,
          display_name: "Second",
          joined_at: DateTime.utc_now()
        })

      messages =
        for author <- [user, second] do
          {:ok, message} =
            Chat.post_message(%{
              space_id: space.id,
              participant_id: author.id,
              content_type: "text",
              content: "@#{agent.slug} are you there?"
            })

          :ok = GenServer.call(AttentionRouter, :__drain__)
          message
        end

      found = notices(space)
      assert length(found) == 2
      assert Enum.all?(found, &(&1.metadata["cause"] == "needs_login"))

      assert Enum.sort(Enum.map(found, & &1.metadata["message_id"])) ==
               Enum.sort(Enum.map(messages, & &1.id))
    end

    # Mutant: apply the per-message claim to ambient reasons too → the second
    # ambient delivery posts and this fails.
    test "an ambient delivery to a needs_login agent keeps the per-agent window", ctx do
      Application.put_env(:platform, :reply_failure_notice_dedupe_s, 300)
      %{channel: channel, agent: agent, space: space, user: user, agent_p: agent_p} = ctx
      report!(channel, agent, "needs_login", %{"detail" => "auth_error"})

      post = fn text ->
        {:ok, message} =
          Chat.post_message(%{
            space_id: space.id,
            participant_id: user.id,
            content_type: "text",
            content: text
          })

        message
      end

      context = fn message, reason ->
        %{agent: agent, message: message, agent_participant: agent_p, reason: reason}
      end

      assert {:ok, _} = ReplyFailure.notify(context.(post.("Bingo"), :active_agent), :needs_login)
      assert :deduped = ReplyFailure.notify(context.(post.("a link"), :watch), :needs_login)
      assert length(notices(space)) == 1

      # POSITIVE CONTROL: an addressed message inside the same window is told.
      assert {:ok, _} = ReplyFailure.notify(context.(post.("@bea hi"), :mention), :needs_login)
      assert length(notices(space)) == 2
    end

    # Task 01a27560 stage 2: N messages waiting on one agent can be told at
    # the same check. The first notices in a space race to create its system
    # participant; the loser's notice used to be dropped with its message
    # already claimed, so it was never posted (seen as a flake of the
    # recheck test). Mutant: drop the re-read in `system_participant/1`.
    test "notices posted at once in a space with no system participant are all posted", ctx do
      %{channel: channel, agent: agent, space: space, user: user, agent_p: agent_p} = ctx
      report!(channel, agent, "needs_login", %{"detail" => "auth_error"})

      refute Repo.exists?(
               from(p in Platform.Chat.Participant,
                 where: p.space_id == ^space.id and p.participant_type == "system"
               )
             )

      messages =
        for i <- 1..8 do
          {:ok, message} =
            Chat.post_message(%{
              space_id: space.id,
              participant_id: user.id,
              content_type: "text",
              content: "@bea question #{i}"
            })

          message
        end

      parent = self()

      tasks =
        for message <- messages do
          Task.async(fn ->
            send(parent, {:ready, self()})

            receive do
              :go -> :ok
            end

            ReplyFailure.notify(
              %{agent: agent, message: message, agent_participant: agent_p, reason: :mention},
              :needs_login
            )
          end)
        end

      for _ <- tasks, do: assert_receive({:ready, _}, 2_000)
      for task <- tasks, do: send(task.pid, :go)
      results = Enum.map(tasks, &Task.await(&1, 10_000))

      assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results)
      assert length(notices(space)) == 8
    end

    test "POSITIVE CONTROL: an agent observed running is not refused", ctx do
      assert ReplyFailure.refuse_dispatch_cause(ctx.agent) == nil
      assert ReplyFailure.refuse_dispatch_cause(%Agent{id: Ecto.UUID.generate()}) == nil
    end
  end

  describe "Dedupe pending" do
    test "an expired delivery is not taken" do
      id = Ecto.UUID.generate()
      :ok = Dedupe.put_pending(id, %{message_id: "m"}, 0)
      assert Dedupe.take_pending(id, Dedupe.pending_ttl_ms() + 1) == nil

      :ok = Dedupe.put_pending(id, %{message_id: "m"}, 0)
      assert Dedupe.take_pending(id, 1) == %{message_id: "m"}
      assert Dedupe.take_pending(id, 1) == nil
    end

    test "sweep removes expired pending rows too" do
      id = Ecto.UUID.generate()
      :ok = Dedupe.put_pending(id, %{message_id: "m"}, 0)
      assert Dedupe.sweep(Dedupe.pending_ttl_ms() + 1) >= 1
      assert Dedupe.take_pending(id, 0) == nil
    end
  end
end
