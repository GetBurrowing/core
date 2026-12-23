defmodule Platform.Chat.ReplyFailureWatchdogTest do
  @moduledoc """
  No message to a native agent ends silently (task 01a10322 stage 7, round 2).

  The behavioural gate found two mentions with no reply, no notice and a
  "thinking…" indicator that never cleared, because nothing failed that
  anyone observed:

    * case 7008, an agent that answered in its own terminal;
    * case 7009, an agent whose key went bad after it worked: the pane read
      ready and the dev channel dropped the message.

  `Platform.Chat.ReplyFailure.Watchdog` is the one mechanism for both. Pinned
  here, each with its positive control:

    * a delivered message with no reply and no turn activity gets EXACTLY ONE
      notice inside the window, and the indicator clears;
    * the host is asked whether the key works; a rejected key reads
      needs_login (row tagged, action Log in), anything else unknown (action
      Restart <Name> for a native agent);
    * a reply in time, or turn activity, holds the notice off;
    * a federated agent, or the watchdog switched off, arms nothing.
  """
  use PlatformWeb.ChannelCase, async: false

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

  @token "agent-host-token-01a10322-s7r2-watchdog"
  @window_ms 150

  setup do
    keys = [
      :agent_host_token,
      :chat_agent_dispatch_mode,
      :reply_failure_notice_dedupe_s,
      :native_reply_watchdog_ms,
      :native_reply_watchdog_max_ms
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:platform, &1)})
    Application.put_env(:platform, :agent_host_token, @token)
    Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)
    # A zero window: only the per-MESSAGE dedupe can keep a second notice out,
    # which is the one the host's report and the watchdog race on.
    Application.put_env(:platform, :reply_failure_notice_dedupe_s, 0)
    Application.put_env(:platform, :native_reply_watchdog_ms, @window_ms)
    Application.put_env(:platform, :native_reply_watchdog_max_ms, 10_000)

    on_exit(fn ->
      for {key, value} <- previous do
        case value do
          {:ok, v} -> Application.put_env(:platform, key, v)
          :error -> Application.delete_env(:platform, key)
        end
      end
    end)

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)
    presence = Process.whereis(RuntimePresence) || start_supervised!(RuntimePresence)
    Sandbox.allow(Repo, self(), presence)
    assert is_pid(Process.whereis(Watchdog))

    n = System.unique_integer([:positive])

    owner =
      Repo.insert!(%User{
        email: "watchdog-#{n}@example.com",
        name: "Watchdog #{n}",
        oidc_sub: "oidc-watchdog-#{n}"
      })

    {:ok, agent, _runtime} =
      NativeAgents.create(owner.id, %{name: "Bea#{n}", harness: "claude_code"})

    {:ok, _} = NativeAgents.set_desired_state(agent, "running")

    {:ok, space} =
      Chat.create_space(%{name: "Watchdog", slug: "watchdog-#{n}", kind: "channel"})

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

  # A user message delivered to the agent's runtime: what AgentResponder
  # records after a successful broadcast.
  defp delivered!(%{space: space, user: user, agent: agent, agent_p: agent_p}, text) do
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
        reason: :mention
      })

    message
  end

  defp notices(space) do
    space.id |> Chat.list_messages(limit: 100) |> Enum.filter(&ReplyFailure.notice?/1)
  end

  # The host's side of `agent.check_auth`: answer `result` under the ref core
  # sent, as services/agent-host/src/host.ts does.
  defp answer_auth!(channel, agent, result) do
    agent_id = agent.id
    assert_push "agent.check_auth", %{"agent_id" => ^agent_id, "ref" => ref}, 3_000
    ref = push(channel, "agent.auth", %{"ref" => ref, "agent_id" => agent_id, "result" => result})
    assert_reply ref, :ok
  end

  describe "a delivered message that gets no reply and no turn activity" do
    test "exactly one notice inside the window, cause unknown, and thinking clears", ctx do
      %{channel: channel, agent: agent, space: space, agent_p: agent_p} = ctx
      :ok = ChatPubSub.subscribe(space.id)
      message = delivered!(ctx, "what is your marker?")
      assert [%{message_id: message_id}] = Watchdog.watches()
      assert message_id == message.id

      answer_auth!(channel, agent, "unknown")

      [notice] = assert_eventually(fn -> notices(space) |> then(&(&1 != [] && &1)) end)
      assert notice.metadata["cause"] == "unknown"
      assert notice.metadata["detail"] == "no_response"
      assert notice.metadata["message_id"] == message.id

      assert notice.content ==
               "#{agent.name} couldn't reply to this message.\nSomething went wrong before #{agent.name} could reply."

      pid = agent_p.id
      assert_receive {:agent_typing, %{participant_id: ^pid, typing: false}}, 1_000

      # A native agent's unknown cause offers Restart; a federated agent's
      # keeps "Open" (positive control for the branch).
      assert ReplyFailureRow.action_label("unknown", agent.name, true) == "Restart #{agent.name}"
      assert ReplyFailureRow.action_label("unknown", agent.name, false) == "Open #{agent.name}"

      # Exactly one: several windows later there is still one, the watch is
      # gone, and the notice was not routed back to the agent as a turn.
      Process.sleep(@window_ms * 4)
      assert [_one] = notices(space)
      assert Watchdog.watches() == []
      assert {:ok, []} = AttentionRouter.route(notice)
      assert Repo.aggregate(from_agent(agent, space), :count) == 0
    end

    test "a key the host finds rejected reads needs_login: row tagged, action Log in, one notice",
         ctx do
      %{channel: channel, agent: agent, space: space} = ctx
      _ = delivered!(ctx, "reply with the word OK3")

      answer_auth!(channel, agent, "rejected")

      # The host then reports the agent needs_login (host.ts handleCheckAuth),
      # which posts through notify_pending too. Both race for ONE message.
      ref =
        push(channel, "agent.state", %{
          "agent_id" => agent.id,
          "state" => "needs_login",
          "detail" => "auth_error",
          "login" => %{"step" => "auth_error"}
        })

      assert_reply ref, :ok

      [notice] = assert_eventually(fn -> notices(space) |> then(&(&1 != [] && &1)) end)
      assert notice.metadata["cause"] == "needs_login"
      assert notice.content =~ "#{agent.name}'s Claude login has expired."
      assert ReplyFailureRow.action_label("needs_login", agent.name, true) == "Log in"
      assert %{state: :needs_login} = AgentHost.status(agent)

      Process.sleep(@window_ms * 4)
      assert [_one] = notices(space)

      # The next mention is refused at dispatch with the same cause: the row
      # stays tagged until a start gives the agent a new key.
      assert ReplyFailure.refuse_dispatch_cause(agent) == :needs_login
    end
  end

  # Both claim the same per-message key; the zero window here holds nothing.
  describe "a refused model call for the same message (task 01a29c15)" do
    test "refused first: the watch is dropped, the host never asked, no second line", ctx do
      %{agent: agent, space: space} = ctx
      message = delivered!(ctx, "hello")
      assert [_watch] = Watchdog.watches()

      assert [{:ok, _}] =
               ReplyFailure.notify_refused(
                 agent.id,
                 :out_of_credits,
                 %{},
                 {:carried, [message.id]}
               )

      # Task 01a29c1b: a line ends the watch, so no verdict is ever reached.
      assert Watchdog.watches() == []
      agent_id = agent.id
      refute_push "agent.check_auth", %{"agent_id" => ^agent_id}, @window_ms * 4

      assert [notice] = notices(space)
      assert notice.metadata["cause"] == "out_of_credits"
    end

    test "the watchdog first: the refused call adds no second line", ctx do
      %{channel: channel, agent: agent, space: space} = ctx
      message = delivered!(ctx, "hello")
      answer_auth!(channel, agent, "ok")
      [notice] = assert_eventually(fn -> notices(space) |> then(&(&1 != [] && &1)) end)
      assert notice.metadata["cause"] == "unknown"

      assert ReplyFailure.notify_refused(
               agent.id,
               :out_of_credits,
               %{},
               {:carried, [message.id]}
             ) == [:deduped]

      assert [_one] = notices(space)
    end
  end

  describe "POSITIVE CONTROLS: what holds the notice off" do
    test "a reply inside the window: no notice, and the host is never asked", ctx do
      %{agent: agent, space: space, agent_p: agent_p} = ctx
      _ = delivered!(ctx, "reply with the word PONG")

      {:ok, _reply} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: agent_p.id,
          content_type: "text",
          content: "PONG"
        })

      agent_id = agent.id
      refute_push "agent.check_auth", %{"agent_id" => ^agent_id}, @window_ms * 4
      assert notices(space) == []
      assert Watchdog.watches() == []
    end

    test "turn activity holds it off; when the activity stops, the notice comes", ctx do
      %{channel: channel, agent: agent, space: space} = ctx
      _ = delivered!(ctx, "a long job")
      agent_id = agent.id

      # Activity every third of a window for four windows.
      for _ <- 1..12 do
        :ok = Watchdog.activity(agent.id)
        Process.sleep(div(@window_ms, 3))
      end

      refute_push "agent.check_auth", %{"agent_id" => ^agent_id}, 0
      assert notices(space) == []
      assert [_watch] = Watchdog.watches()

      answer_auth!(channel, agent, "ok")
      [notice] = assert_eventually(fn -> notices(space) |> then(&(&1 != [] && &1)) end)
      assert notice.metadata["cause"] == "unknown"
    end

    test "turn activity never holds it off past the cap", ctx do
      Application.put_env(:platform, :native_reply_watchdog_max_ms, @window_ms * 2)
      %{channel: channel, agent: agent, space: space} = ctx
      _ = delivered!(ctx, "busy forever")

      task =
        Task.async(fn ->
          for _ <- 1..30 do
            Watchdog.activity(agent.id)
            Process.sleep(div(@window_ms, 3))
          end
        end)

      answer_auth!(channel, agent, "unknown")
      [_notice] = assert_eventually(fn -> notices(space) |> then(&(&1 != [] && &1)) end)
      Task.shutdown(task, :brutal_kill)
    end
  end

  # The reported bug: a Claude Code agent in a multi-minute tool call shows no
  # turn activity, so after one window the watch posted "Something went
  # wrong" with a Restart button, and a Restart killed the work. Busy is not
  # a failure: with the runtime's heartbeat present, the space is told
  # "<Agent> is busy", the watch keeps going, and no notice is posted until
  # the busy cap or the runtime goes down.
  describe "a busy agent: runtime connected, no reply yet" do
    setup %{agent: agent} do
      Application.put_env(:platform, :native_reply_busy_max_ms, 60_000)
      on_exit(fn -> Application.delete_env(:platform, :native_reply_busy_max_ms) end)

      runtime = Platform.Federation.get_runtime_for_agent(agent)
      RuntimePresence.track(runtime.runtime_id)

      on_exit(fn ->
        # A busy watch outlives its test otherwise, re-checking every window.
        Watchdog.disarm(agent.id)
        RuntimePresence.untrack(runtime.runtime_id)
      end)

      %{runtime: runtime}
    end

    test "no notice: the space is told busy, with the activity and since when", ctx do
      %{channel: channel, agent: agent, space: space, agent_p: agent_p} = ctx
      :ok = ChatPubSub.subscribe(space.id)

      # What the agent was doing before the message arrived: a Burrow tool.
      :ok = Watchdog.activity(agent.id, {:tool, "plan_get", %{"plan_id" => "p"}})
      message = delivered!(ctx, "@bea quick question")

      answer_auth!(channel, agent, "ok")

      pid = agent_p.id

      assert_receive {:agent_busy,
                      %{
                        participant_id: ^pid,
                        busy: %{state: "busy", activity: "using plan_get"} = busy
                      }},
                     2_000

      assert %DateTime{} = busy.since
      # Busy replaces thinking, rather than sitting under it.
      assert_receive {:agent_typing, %{participant_id: ^pid, typing: false}}

      Process.sleep(@window_ms * 3)
      assert notices(space) == []
      assert [%{message_id: message_id, busy: %{state: "busy"}}] = Watchdog.watches()
      assert message_id == message.id
      assert %{^pid => %{state: "busy"}} = Watchdog.busy_in_space(space.id)

      # The busy re-check never asks the host about the key again.
      agent_id = agent.id
      refute_push "agent.check_auth", %{"agent_id" => ^agent_id}, 0

      # The agent answers: the watch ends and busy is cleared.
      {:ok, _} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: agent_p.id,
          content_type: "text",
          content: "here you go"
        })

      assert_receive {:agent_busy, %{participant_id: ^pid, busy: nil}}, 2_000
      assert_eventually(fn -> Watchdog.watches() == [] end)
      assert notices(space) == []
    end

    test "the activity names the task the agent is working on", ctx do
      %{channel: channel, agent: agent, space: space, agent_p: agent_p} = ctx
      :ok = ChatPubSub.subscribe(space.id)
      task = insert_task!("Ship the federation ack")

      :ok = Watchdog.activity(agent.id, {:tool, "task_get", %{"task_id" => task.id}})
      _ = delivered!(ctx, "@bea status?")
      answer_auth!(channel, agent, "ok")

      pid = agent_p.id
      expected = "working on “Ship the federation ack”"

      assert_receive {:agent_busy, %{participant_id: ^pid, busy: %{activity: ^expected}}},
                     2_000
    end

    test "the runtime losing its heartbeat ends busy: the notice, with Restart", ctx do
      %{channel: channel, agent: agent, space: space, runtime: runtime} = ctx
      :ok = ChatPubSub.subscribe(space.id)
      _ = delivered!(ctx, "@bea still there?")
      answer_auth!(channel, agent, "ok")
      assert_receive {:agent_busy, %{busy: %{state: "busy"}}}, 2_000
      assert notices(space) == []

      RuntimePresence.untrack(runtime.runtime_id)

      [notice] = assert_eventually(fn -> notices(space) |> then(&(&1 != [] && &1)) end)
      assert notice.metadata["cause"] == "unknown"
      refute ReplyFailure.runtime_alive?(agent)

      assert ReplyFailureRow.action_label("unknown", agent.name, true, true) ==
               "Restart #{agent.name}"
    end

    test "past the busy cap the notice comes anyway, offering Open, not Restart", ctx do
      Application.put_env(:platform, :native_reply_busy_max_ms, @window_ms * 3)
      %{channel: channel, agent: agent, space: space} = ctx
      _ = delivered!(ctx, "@bea a very long wait")
      answer_auth!(channel, agent, "ok")

      [notice] = assert_eventually(fn -> notices(space) |> then(&(&1 != [] && &1)) end, 3_000)
      assert notice.metadata["cause"] == "unknown"
      assert_eventually(fn -> Watchdog.watches() == [] end)

      # The runtime is still up: a restart would kill whatever it is doing.
      assert ReplyFailure.runtime_alive?(agent)

      assert ReplyFailureRow.action_label("unknown", agent.name, true, false) ==
               "Open #{agent.name}"
    end
  end

  # Task 01a27560 stage 2. An expired sign-in ends busy: the host's
  # observation is read at every check, and a sign-in that fails while a
  # message waits is found by re-asking the host, at most once per agent per
  # recheck interval.
  describe "a busy agent whose sign-in fails" do
    setup %{agent: agent} do
      Application.put_env(:platform, :native_reply_busy_max_ms, 60_000)

      on_exit(fn ->
        Application.delete_env(:platform, :native_reply_busy_max_ms)
        Application.delete_env(:platform, :native_reply_auth_recheck_ms)
      end)

      runtime = Platform.Federation.get_runtime_for_agent(agent)
      RuntimePresence.track(runtime.runtime_id)

      on_exit(fn ->
        Watchdog.disarm(agent.id)
        RuntimePresence.untrack(runtime.runtime_id)
      end)

      %{runtime: runtime}
    end

    # Mutant: remove the observed-needs_login branch from `no_response/1` →
    # the first message stays busy until the 60 s cap and this fails.
    test "a busy watch posts the needs_login notice once the host observes needs_login", ctx do
      %{channel: channel, agent: agent, space: space} = ctx
      first = delivered!(ctx, "@bea first question")
      second = delivered!(ctx, "@bea second question")
      answer_auth!(channel, agent, "ok")
      answer_auth!(channel, agent, "ok")

      assert_eventually(fn ->
        match?([%{busy: %{}}, %{busy: %{}}], Watchdog.watches())
      end)

      assert notices(space) == []

      # The host now observes the expired sign-in. Its report posts for the
      # LAST delivery only (notify_pending/1); the first message was waiting
      # busy and is told at its next check.
      ref =
        push(channel, "agent.state", %{
          "agent_id" => agent.id,
          "state" => "needs_login",
          "detail" => "auth_error"
        })

      assert_reply ref, :ok

      found =
        assert_eventually(fn -> notices(space) |> then(&(length(&1) == 2 && &1)) end, 3_000)

      assert Enum.all?(found, &(&1.metadata["cause"] == "needs_login"))

      assert Enum.sort(Enum.map(found, & &1.metadata["message_id"])) ==
               Enum.sort([first.id, second.id])

      assert_eventually(fn -> Watchdog.watches() == [] end)
    end

    # Mutant: restore the once-only auth clause (a busy re-check never asks)
    # → no second `agent.check_auth` push and this fails.
    test "check_auth is re-asked on a busy re-check after the recheck interval, once per agent",
         ctx do
      Application.put_env(:platform, :native_reply_auth_recheck_ms, @window_ms * 6)
      %{channel: channel, agent: agent, space: space} = ctx
      _ = delivered!(ctx, "@bea one")
      _ = delivered!(ctx, "@bea two")
      # The first verdict of each message always asks.
      answer_auth!(channel, agent, "ok")
      answer_auth!(channel, agent, "ok")

      assert_eventually(fn ->
        match?([%{busy: %{}}, %{busy: %{}}], Watchdog.watches())
      end)

      # Two watches re-check every window; the host is asked once for both.
      agent_id = agent.id
      answer_auth!(channel, agent, "ok")
      refute_push "agent.check_auth", %{"agent_id" => ^agent_id}, @window_ms * 2
      assert notices(space) == []

      # The next interval's question finds the sign-in rejected; the host
      # reports needs_login as host.ts does. Both waiting messages are told.
      answer_auth!(channel, agent, "rejected")

      ref =
        push(channel, "agent.state", %{
          "agent_id" => agent.id,
          "state" => "needs_login",
          "detail" => "auth_error"
        })

      assert_reply ref, :ok

      found =
        assert_eventually(fn -> notices(space) |> then(&(length(&1) == 2 && &1)) end, 3_000)

      assert Enum.all?(found, &(&1.metadata["cause"] == "needs_login"))
    end

    test "REGRESSION: a busy agent with a live heartbeat, recent turn activity and no auth failure gets no notice",
         ctx do
      %{channel: channel, agent: agent, space: space, user: user, agent_p: agent_p} = ctx
      :ok = Watchdog.activity(agent.id, {:tool, "plan_get", %{"plan_id" => "p"}})

      # Not remembered as a delivery, so no watch races this direct verdict.
      {:ok, message} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: user.id,
          content_type: "text",
          content: "@bea are you there?"
        })

      watch = %{
        agent_id: agent.id,
        message_id: message.id,
        space_id: space.id,
        agent_participant_id: agent_p.id,
        reason: :mention,
        delivered_at: DateTime.utc_now()
      }

      verdict = Task.async(fn -> ReplyFailure.no_response(watch) end)
      answer_auth!(channel, agent, "unknown")
      assert {:busy, %{state: "busy"}} = Task.await(verdict, 5_000)

      # A busy re-check inside the recheck interval: busy again, host not asked.
      assert {:busy, %{state: "busy"}} =
               ReplyFailure.no_response(Map.put(watch, :busy, %{state: "busy"}))

      agent_id = agent.id
      refute_push "agent.check_auth", %{"agent_id" => ^agent_id}, 0
      assert notices(space) == []
      assert Repo.aggregate(from_agent(agent, space), :count) == 0
    end

    # Regression lock for the field report: a subscription agent (the host
    # answers `unknown`), live heartbeat, host reading `running`, the watch
    # past the busy cap -> exactly one notice, cause unknown.
    test "REGRESSION: past the busy cap a subscription agent the host reads running gets exactly one unknown notice",
         ctx do
      Application.put_env(:platform, :native_reply_busy_max_ms, @window_ms * 3)
      %{channel: channel, agent: agent, space: space} = ctx
      assert %{state: :running} = AgentHost.status(agent)
      _ = delivered!(ctx, "@bea a scheduled check-in")
      answer_auth!(channel, agent, "unknown")

      [notice] = assert_eventually(fn -> notices(space) |> then(&(&1 != [] && &1)) end, 3_000)
      assert notice.metadata["cause"] == "unknown"
      assert ReplyFailure.runtime_alive?(agent)
      assert_eventually(fn -> Watchdog.watches() == [] end)

      Process.sleep(@window_ms * 4)
      assert [_one] = notices(space)
    end
  end

  # Task 01a29c1b. The line went out and `busy: nil` with it, but the watch
  # stayed armed: at every later check the message was still unanswered and
  # the runtime alive, so the space was told "is busy" again, for up to 30
  # minutes. The window here is far longer than a test, so no check fires by
  # itself: each one is driven by hand (`check!/2`).
  describe "a message that has its failure line is never busy again" do
    setup %{agent: agent, space: space} do
      Application.put_env(:platform, :native_reply_watchdog_ms, 60_000)

      runtime = Platform.Federation.get_runtime_for_agent(agent)
      RuntimePresence.track(runtime.runtime_id)

      on_exit(fn ->
        Watchdog.disarm(agent.id)
        RuntimePresence.untrack(runtime.runtime_id)
      end)

      :ok = ChatPubSub.subscribe(space.id)
      :ok
    end

    # Mutant M1: no `Watchdog.settle/2` in `notify/2` → the watch is still
    # there right after the line.
    test "a refused call's line drops the watch, and two more checks say nothing", ctx do
      %{agent: agent, space: space} = ctx
      message = busy!(ctx, "hello")

      assert [{:ok, _}] = refuse!(agent, message)
      assert Watchdog.watches() == []
      assert_received {:agent_busy, %{busy: nil}}

      for _ <- 1..2 do
        check!(agent, message)
        refute_receive {:agent_busy, %{busy: %{}}}, 300
      end

      assert Watchdog.watches() == []
      assert Watchdog.busy_in_space(space.id) == %{}
      assert [_one] = notices(space)
    end

    test "so does the line the agent host's report posts (notify_pending/1)", ctx do
      %{agent: agent, space: space} = ctx
      message = busy!(ctx, "hello")

      report_crashed!(ctx)
      assert [%{metadata: %{"cause" => "crashed"}}] = notices(space)
      assert Watchdog.watches() == []
      assert_received {:agent_busy, %{busy: nil}}

      for _ <- 1..2 do
        check!(agent, message)
        refute_receive {:agent_busy, %{busy: %{}}}, 300
      end

      assert Watchdog.watches() == []
      assert ReplyFailure.runtime_alive?(agent)
    end

    # Mutant M3: drop the second told read in `busy/3` → busy is the last
    # broadcast.
    test "the race: a line posted while a verdict runs still has the last word", ctx do
      %{channel: channel, agent: agent} = ctx
      message = delivered!(ctx, "hello")
      check!(agent, message)

      # The verdict asks the host only after its first told check, so it is
      # past that check now, and it waits for as long as this test likes.
      agent_id = agent.id
      assert_push "agent.check_auth", %{"agent_id" => ^agent_id, "ref" => auth_ref}, 3_000

      assert [{:ok, _}] = refuse!(agent, message)
      assert_received {:agent_busy, %{busy: nil}}

      ref =
        push(channel, "agent.auth", %{
          "ref" => auth_ref,
          "agent_id" => agent_id,
          "result" => "ok"
        })

      assert_reply ref, :ok

      # The verdict does say busy, and takes it back.
      assert_receive {:agent_busy, %{busy: %{state: "busy"}}}, 2_000
      assert_receive {:agent_busy, %{busy: nil}}, 1_000
      refute_receive {:agent_busy, _}, 300
      assert Watchdog.watches() == []
    end

    # Mutant M4: let the cast put the entry back whatever the mark says.
    test "a verdict's busy that arrives after the line keeps no entry", ctx do
      %{agent: agent, space: space} = ctx
      told = busy!(ctx, "first")
      [entry] = Watchdog.watches()
      assert [{:ok, _}] = refuse!(agent, told)
      assert Watchdog.watches() == []

      GenServer.cast(Watchdog, {:busy, entry, entry.busy})
      assert Watchdog.watches() == []
      assert Watchdog.busy_in_space(space.id) == %{}

      # Positive control: the same cast for a message with no line does.
      other = delivered!(ctx, "second")
      GenServer.cast(Watchdog, {:busy, %{entry | message_id: other.id}, entry.busy})
      assert [%{busy: %{state: "busy"}}] = Watchdog.watches()
    end

    # Mutant M2: drop the told check at the top of `no_response/1`. The
    # second read in `busy/3` would still end in nil and `:none`, so what
    # tells them apart is that busy is never said at all.
    test "no_response/1 for a told message: :none, no busy, the host not asked", ctx do
      %{agent: agent} = ctx
      message = busy!(ctx, "hello")
      [entry] = Watchdog.watches()
      assert [{:ok, _}] = refuse!(agent, message)
      assert_received {:agent_busy, %{busy: nil}}

      assert ReplyFailure.no_response(entry) == :none

      assert_received {:agent_busy, %{busy: nil}}
      refute_received {:agent_busy, %{busy: %{}}}
      agent_id = agent.id
      refute_push "agent.check_auth", %{"agent_id" => ^agent_id}, 0
    end

    # Mutant M5: `settle/2` drops every watch of the agent.
    test "two waiting messages, one told: the other still reads busy", ctx do
      %{agent: agent, space: space, agent_p: agent_p} = ctx
      told = busy!(ctx, "first")
      waiting = busy!(ctx, "second")

      assert [{:ok, _}] = refuse!(agent, told)
      assert_received {:agent_busy, %{busy: nil}}

      waiting_id = waiting.id
      assert [%{message_id: ^waiting_id, busy: %{}}] = Watchdog.watches()

      check!(agent, waiting)
      assert_receive {:agent_busy, %{busy: %{state: "busy"}}}, 2_000
      pid = agent_p.id
      assert %{^pid => %{state: "busy"}} = Watchdog.busy_in_space(space.id)
    end

    # Mutant M6: read the CLAIM instead of the told mark → the second
    # person's watch is dropped, and they see neither a line nor busy.
    test "a line held back by the agent window: the second person still reads busy", ctx do
      Application.put_env(:platform, :reply_failure_notice_dedupe_s, 300)
      %{agent: agent, space: space, agent_p: agent_p} = ctx
      first = busy!(ctx, "first")
      report_crashed!(ctx)
      assert [%{metadata: %{"message_id" => told_id}}] = notices(space)
      assert told_id == first.id

      {:ok, second_person} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: Ecto.UUID.generate(),
          display_name: "Second",
          joined_at: DateTime.utc_now()
        })

      second = busy!(%{ctx | user: second_person}, "second")
      assert ReplyFailure.notify_pending(agent.id) == :deduped
      assert_still_busy!(agent, space, agent_p, second)

      # Claimed, and no line: exactly the state the mark tells apart.
      assert Dedupe.claim_per_message(agent.id, second.id) == :duplicate
      refute Dedupe.told?(agent.id, second.id)
      assert [_one] = notices(space)
    end

    test "a line that could not be posted: the message still reads busy", ctx do
      %{agent: agent, space: space, agent_p: agent_p} = ctx
      message = busy!(ctx, "hello")

      # Nothing can be posted in an archived space.
      {:ok, archived} = Chat.archive_space(space)
      assert [{:error, _}] = refuse!(agent, message)
      {:ok, _} = Chat.unarchive_space(archived)

      assert notices(space) == []
      assert Dedupe.claim_per_message(agent.id, message.id) == :duplicate
      assert_still_busy!(agent, space, agent_p, message)
    end
  end

  # Task 01a29e21. An agent whose model calls hang leaves everyone who wrote to it to
  # the watchdog's cap, and those who wrote together reach it together. The first took
  # the agent's window; the others' messages were claimed and got no line, ever.
  #
  # Mutants: claim `:no_response` in the window again -> "two people" goes red; claim
  # it per message whoever wrote -> "another agent's messages" goes red.
  describe "at the watchdog's cap" do
    setup %{agent: agent, space: space} do
      Application.put_env(:platform, :native_reply_watchdog_ms, 60_000)
      Application.put_env(:platform, :reply_failure_notice_dedupe_s, 300)
      runtime = Platform.Federation.get_runtime_for_agent(agent)
      RuntimePresence.track(runtime.runtime_id)

      on_exit(fn ->
        Watchdog.disarm(agent.id)
        RuntimePresence.untrack(runtime.runtime_id)
        Application.delete_env(:platform, :native_reply_busy_max_ms)
      end)

      :ok = ChatPubSub.subscribe(space.id)
    end

    test "two people at the watchdog's cap each get their line, and nobody reads busy", ctx do
      %{agent: agent, space: space} = ctx
      first = busy!(ctx, "first")
      second = busy!(%{ctx | user: person!(space, "Second")}, "second")
      assert map_size(Watchdog.busy_in_space(space.id)) == 1

      at_the_cap!(agent, [first, second])

      assert told(space) == Enum.sort([first.id, second.id])
      line = "Something went wrong before #{agent.name} could reply."

      for notice <- notices(space) do
        assert notice.content == "#{agent.name} couldn't reply to this message.\n" <> line
        assert notice.metadata["detail"] == "no_response"
      end

      assert Watchdog.busy_in_space(space.id) == %{}
    end

    test "another agent's messages still share one line in the window; a person's gets its own",
         ctx do
      %{agent: agent, space: space, owner: owner} = ctx
      {:ok, other, _} = NativeAgents.create(owner.id, %{name: "Cy", harness: "claude_code"})
      {:ok, other_p} = Chat.add_agent_participant(space.id, other, display_name: "Cy")

      pings = for n <- 1..3, do: busy!(%{ctx | user: other_p}, "ping #{n}")
      at_the_cap!(agent, pings)
      assert [_one] = told(space)

      # Control, inside that window.
      message = busy!(ctx, "and me?")
      at_the_cap!(agent, [message])
      assert message.id in told(space)
      assert [_, _] = told(space)
    end
  end

  defp at_the_cap!(agent, messages) do
    Application.put_env(:platform, :native_reply_busy_max_ms, 1)
    for message <- messages, do: check!(agent, message)
    assert_eventually(fn -> Watchdog.watches() == [] end)
  end

  defp person!(space, name) do
    {:ok, person} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    person
  end

  defp told(space),
    do: space |> notices() |> Enum.map(& &1.metadata["message_id"]) |> Enum.sort()

  # Run one check of `message`'s watch now, as its timer would.
  defp check!(agent, message),
    do: send(Process.whereis(Watchdog), {:check, {agent.id, message.id}})

  # A delivered message whose first check found the agent busy: the space was
  # told so (which every "no busy" assertion after it needs to mean anything)
  # and its watch is a busy one.
  defp busy!(%{channel: channel, agent: agent, agent_p: agent_p} = ctx, text) do
    message = delivered!(ctx, text)
    check!(agent, message)
    answer_auth!(channel, agent, "ok")
    pid = agent_p.id
    assert_receive {:agent_busy, %{participant_id: ^pid, busy: %{state: "busy"}}}, 2_000

    assert_eventually(fn ->
      Enum.any?(Watchdog.watches(), &(&1.message_id == message.id and is_map(&1.busy)))
    end)

    message
  end

  defp assert_still_busy!(agent, space, agent_p, message) do
    message_id = message.id
    pid = agent_p.id
    assert [%{message_id: ^message_id, busy: %{}}] = Watchdog.watches()

    # The held-back or failed line cleared busy once; the next check says it
    # again, and a page opened now shows it.
    assert_received {:agent_busy, %{busy: nil}}
    check!(agent, message)
    assert_receive {:agent_busy, %{participant_id: ^pid, busy: %{state: "busy"}}}, 2_000
    assert %{^pid => %{state: "busy"}} = Watchdog.busy_in_space(space.id)
  end

  defp refuse!(agent, message),
    do: ReplyFailure.notify_refused(agent.id, :out_of_credits, %{}, {:carried, [message.id]})

  # The host reports the agent crashed; core posts the line for its last
  # delivery before it answers the push.
  defp report_crashed!(%{channel: channel, agent: agent}) do
    ref = push(channel, "agent.state", %{"agent_id" => agent.id, "state" => "crashed"})
    assert_reply ref, :ok, _, 2_000
  end

  describe "what is never watched" do
    test "a federated agent", ctx do
      %{space: space, user: user} = ctx
      agent = %Agent{id: Ecto.UUID.generate(), runtime_id: nil, name: "Fed"}

      {:ok, message} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: user.id,
          content_type: "text",
          content: "hi"
        })

      assert Watchdog.arm(%{agent: agent, message: message}) == :ignored
      assert Watchdog.watches() == []
      # Positive control for the discriminator, without arming a watch that
      # would fire after this test: the native agent is managed, this one not.
      assert NativeAgents.managed?(ctx.agent)
      refute NativeAgents.managed?(agent)
    end

    # Mutant: drop the `addressed_reason?` clause from `Watchdog.arm/1` → the
    # ambient delivery is watched and this fails on `watches/0`.
    test "a message nobody addressed to the agent (routed as :active_agent)", ctx do
      %{space: space, user: user, agent: agent, agent_p: agent_p} = ctx

      {:ok, message} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: user.id,
          content_type: "text",
          content: "Bingo"
        })

      for reason <- [:active_agent, :watch] do
        :ok =
          ReplyFailure.remember_delivery(%{
            agent: agent,
            message: message,
            agent_participant: agent_p,
            reason: reason
          })

        assert Watchdog.watches() == [], "an ambient #{reason} delivery armed a watch"
        # Still remembered for the host-observed path (a crash is a crash).
        assert %{message_id: _} = Dedupe.take_pending(agent.id)
      end

      # Positive control for the discriminator, without arming a watch that
      # would fire after this test (the addressed tests above do that).
      refute ReplyFailure.addressed_reason?(:active_agent)
      refute ReplyFailure.addressed_reason?(:watch)
      assert ReplyFailure.addressed_reason?(:mention)
    end

    test "anything, while the watchdog is off", ctx do
      Application.put_env(:platform, :native_reply_watchdog_ms, false)
      _ = delivered!(ctx, "hello")
      assert Watchdog.watches() == []
      # The delivery is still remembered for the host-observed path.
      assert %{message_id: _} = Dedupe.take_pending(ctx.agent.id)
    end
  end

  describe "decide/4" do
    test "no activity is a verdict; activity waits a window from it, never past the cap" do
      entry = %{armed_at: 0, activity_at: nil}
      assert Watchdog.decide(entry, 100, 100, 1_000) == :verdict
      assert Watchdog.decide(%{entry | activity_at: 80}, 100, 100, 1_000) == {:wait, 80}
      assert Watchdog.decide(%{entry | activity_at: 950}, 1_000, 100, 1_000) == :verdict
      assert Watchdog.decide(%{entry | activity_at: 950}, 990, 100, 1_000) == {:wait, 10}
    end
  end

  describe "Dedupe.claim/4: one notice per message, atomically" do
    test "with a zero agent window, a second claim for the same message is a duplicate" do
      agent_id = Ecto.UUID.generate()
      assert Dedupe.claim(agent_id, "m1", 0, 10) == :ok
      assert Dedupe.claim(agent_id, "m1", 0, 11) == :duplicate
      # Positive control: another message of the same agent is not.
      assert Dedupe.claim(agent_id, "m2", 0, 12) == :ok
    end
  end

  describe "Dedupe.told?/3: the message has its line" do
    test "only a mark makes it true, for that agent and message, until it expires" do
      agent_id = Ecto.UUID.generate()
      day_ms = 24 * 60 * 60 * 1000

      # A claim alone does not.
      assert Dedupe.claim(agent_id, "m1", 0, 10) == :ok
      refute Dedupe.told?(agent_id, "m1", 11)

      assert Dedupe.mark_told(agent_id, "m1", 11) == :ok
      assert Dedupe.told?(agent_id, "m1", 12)
      refute Dedupe.told?(agent_id, "m2", 12)
      refute Dedupe.told?(Ecto.UUID.generate(), "m1", 12)
      refute Dedupe.told?(agent_id, "m1", 11 + day_ms)
    end
  end

  defp insert_task!(title) do
    n = System.unique_integer([:positive])

    {:ok, project} =
      Platform.Tasks.create_project(%{name: "Busy #{n}", slug: "busy-#{n}"})

    {:ok, task} = Platform.Tasks.create_task(%{project_id: project.id, title: title})
    task
  end

  defp from_agent(%Agent{id: agent_id}, space) do
    import Ecto.Query, only: [from: 2]
    from(m in Message, where: m.space_id == ^space.id and m.author_agent_id == ^agent_id)
  end
end
