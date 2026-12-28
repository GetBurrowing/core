defmodule PlatformWeb.ChatLiveAgentBusyTest do
  @moduledoc """
  The busy and waiting states in the chat dock.

  The reported bug: a mention to an agent that was busy with a long job read
  "<Agent> couldn't reply to this message. Something went wrong…" with a
  Restart button. Now, while a message waits on an agent, the typing
  indicator's slot says which of two things is true:

    * "<Agent> is busy · <activity> · since <time>": its runtime is
      connected and it is working on something else;
    * "Waiting for <Agent> · your message will be delivered when it
      reconnects": its runtime is offline and the message is held.

  Pinned: both lines render from the `{:agent_busy, ...}` broadcast; the
  line goes when the agent posts, when it starts typing (it has turned to
  this space), and on a `busy: nil` clear; a broadcast for another space
  does nothing (anti-vacuity: the same payload with this space's id does).

  With a REAL watch (task 01a29c1b): the watchdog's own check puts the line on
  the page, and once the message has its failure line it is gone for good,
  after a later check and on a page opened then too.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AsyncAssertions

  alias Platform.Accounts.User
  alias Platform.Agents.{Agent, NativeAgents}
  alias Platform.Chat
  alias Platform.Chat.ReplyFailure
  alias Platform.Chat.ReplyFailure.{FailedCalls, Watchdog}
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo

  setup %{conn: conn} do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "busy-#{n}@example.com",
        name: "Busy Viewer",
        oidc_sub: "oidc-busy-#{n}"
      })

    {:ok, space} =
      Chat.create_space(%{name: "Busy #{n}", slug: "busy-#{n}", kind: "channel"})

    {:ok, _} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    agent =
      Repo.insert!(%Agent{
        slug: "busy-agent-#{n}",
        name: "Ada",
        status: "active",
        model_config: %{"primary" => "anthropic/claude-sonnet-4-6"}
      })

    {:ok, agent_p} =
      Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: agent.id,
        display_name: "Ada",
        joined_at: DateTime.utc_now()
      })

    conn = init_test_session(conn, current_user_id: user.id)
    %{conn: conn, space: space, agent_p: agent_p, user: user}
  end

  defp busy_lines(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query(~s(#chat-typing-indicator [data-role="agent-busy"]))
    |> Enum.map(&{LazyHTML.attribute(&1, "data-state"), LazyHTML.text(&1)})
  end

  defp busy!(view, space, pid, busy) do
    send(view.pid, {:agent_busy, %{space_id: space.id, participant_id: pid, busy: busy}})
    render(view)
  end

  test "busy: name, activity and since, in the indicator's slot; no Restart anywhere", ctx do
    %{conn: conn, space: space, agent_p: agent_p} = ctx
    {:ok, view, html} = live(conn, ~p"/chat/#{space.slug}")
    assert busy_lines(html) == []

    since = ~U[2026-11-18 20:51:57Z]

    html =
      busy!(view, space, agent_p.id, %{
        state: "busy",
        activity: "working on “Ship it”",
        since: since,
        agent_name: "Ada"
      })

    assert [{["busy"], text}] = busy_lines(html)
    assert text =~ "Ada is busy · working on “Ship it”"
    assert text =~ "since"

    doc = LazyHTML.from_document(html)

    assert [_] =
             doc
             |> LazyHTML.query(
               ~s|#chat-typing-indicator:not([hidden]) time[datetime="#{DateTime.to_iso8601(since)}"]|
             )
             |> Enum.to_list()

    refute html =~ "Restart"
    refute html =~ "couldn't reply"

    # The agent turns to this space: busy gives way to thinking.
    send(
      view.pid,
      {:agent_typing, %{space_id: space.id, participant_id: agent_p.id, typing: true}}
    )

    html = render(view)
    assert busy_lines(html) == []
    assert html =~ "is thinking"
  end

  test "queued: Waiting for <Agent>, cleared when the agent posts", ctx do
    %{conn: conn, space: space, agent_p: agent_p} = ctx
    {:ok, view, _html} = live(conn, ~p"/chat/#{space.slug}")

    html =
      busy!(view, space, agent_p.id, %{
        state: "queued",
        activity: nil,
        since: DateTime.utc_now(),
        agent_name: "Ada"
      })

    assert [{["queued"], text}] = busy_lines(html)
    assert text =~ "Waiting for Ada · your message will be delivered when it reconnects"

    {:ok, _} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: agent_p.id,
        content_type: "text",
        content: "back now"
      })

    assert_eventually(fn -> busy_lines(render(view)) == [] end)
  end

  test "a clear removes it; another space's broadcast never shows", ctx do
    %{conn: conn, space: space, agent_p: agent_p} = ctx
    {:ok, view, _html} = live(conn, ~p"/chat/#{space.slug}")
    busy = %{state: "busy", activity: nil, since: DateTime.utc_now(), agent_name: "Ada"}

    send(
      view.pid,
      {:agent_busy, %{space_id: Ecto.UUID.generate(), participant_id: agent_p.id, busy: busy}}
    )

    assert busy_lines(render(view)) == []

    assert [{["busy"], text}] = busy!(view, space, agent_p.id, busy) |> busy_lines()
    # No activity known: the bare line, still with since.
    assert text =~ "Ada is busy"
    refute text =~ "Ada is busy ·"

    assert busy!(view, space, agent_p.id, nil) |> busy_lines() == []
  end

  describe "with a real watch" do
    setup %{user: user, space: space} do
      previous = Application.fetch_env(:platform, :native_reply_watchdog_ms)
      # Far longer than a test: each check is driven by hand (`check!/2`).
      Application.put_env(:platform, :native_reply_watchdog_ms, 60_000)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:platform, :native_reply_watchdog_ms, value)
          :error -> Application.delete_env(:platform, :native_reply_watchdog_ms)
        end
      end)

      {:ok, agent, runtime} =
        NativeAgents.create(user.id, %{name: "Bea", harness: "claude_code"})

      {:ok, agent_p} = Chat.add_agent_participant(space.id, agent, display_name: agent.name)
      RuntimePresence.track(runtime.runtime_id)

      on_exit(fn ->
        Watchdog.disarm(agent.id)
        RuntimePresence.untrack(runtime.runtime_id)
      end)

      person = Enum.find(Chat.list_participants(space.id), &(&1.participant_id == user.id))

      {:ok, message} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: person.id,
          content_type: "text",
          content: "a quick question"
        })

      :ok =
        ReplyFailure.remember_delivery(%{
          agent: agent,
          message: message,
          agent_participant: agent_p,
          reason: :mention
        })

      %{agent: agent, message: message}
    end

    # Positive control for the test below: without a failure line the busy
    # line does come, stays at the next check, and a page opened then has it.
    test "no failure line: busy shows after a check and stays", ctx do
      %{conn: conn, space: space, agent: agent, message: message} = ctx
      {:ok, view, _html} = live(conn, ~p"/chat/#{space.slug}")
      assert busy_lines(render(view)) == []

      busy_on_page!(view, agent, message)

      # Taken off this page only, so that the line can only come from a check.
      clear_on_page!(view, space)
      check!(agent, message)
      assert_eventually(fn -> match?([{["busy"], _}], busy_lines(render(view))) end)

      {:ok, second, _html} = live(conn, ~p"/chat/#{space.slug}")
      assert [{["busy"], text}] = busy_lines(render(second))
      assert text =~ "Bea is busy"
    end

    test "the failure line ends busy: gone, still gone after a check, not on a new page", ctx do
      %{conn: conn, space: space, agent: agent, message: message} = ctx
      {:ok, view, _html} = live(conn, ~p"/chat/#{space.slug}")
      busy_on_page!(view, agent, message)
      refute has_element?(view, ~s([data-role="reply-failure"]))

      assert [{:ok, _}] =
               ReplyFailure.notify_refused(
                 agent.id,
                 :out_of_credits,
                 %{},
                 {:carried, [message.id]}
               )

      assert busy_lines(render(view)) == []
      assert has_element?(view, ~s([data-role="reply-failure"]))

      # A page opened before any later check: only the dropped watch keeps it
      # off here.
      {:ok, second, _html} = live(conn, ~p"/chat/#{space.slug}")
      assert busy_lines(render(second)) == []

      check!(agent, message)
      # A check that did say busy would do so well inside this time.
      Process.sleep(300)
      assert busy_lines(render(view)) == []
      assert busy_lines(render(second)) == []

      {:ok, third, _html} = live(conn, ~p"/chat/#{space.slug}")
      assert busy_lines(render(third)) == []
    end

    test "an answer that was cut off: its one line ends busy, in a second window too", ctx do
      %{conn: conn, space: space, agent: agent, message: message} = ctx
      previous = Application.fetch_env(:platform, :reply_failure_engine_retry)
      Application.put_env(:platform, :reply_failure_engine_retry, cut_ms: 1_000)

      on_exit(fn ->
        FailedCalls.reset()

        case previous do
          {:ok, value} -> Application.put_env(:platform, :reply_failure_engine_retry, value)
          :error -> Application.delete_env(:platform, :reply_failure_engine_retry)
        end
      end)

      {:ok, view, _html} = live(conn, ~p"/chat/#{space.slug}")
      {:ok, second, _html} = live(conn, ~p"/chat/#{space.slug}")
      busy_on_page!(view, agent, message)
      assert [{["busy"], _}] = busy_lines(render(second))

      call = FailedCalls.started(agent.id, [message.id])
      assert FailedCalls.failed(call, :cut_off, :answer_cut_off, %{}) == :wait
      # Still busy: Claude Code may yet recover.
      assert [{["busy"], _}] = busy_lines(render(view))

      for page <- [view, second] do
        assert_eventually(fn -> has_element?(page, ~s([data-role="reply-failure"])) end)
        assert_eventually(fn -> busy_lines(render(page)) == [] end)
        row = page |> element(~s([data-role="reply-failure"])) |> render()

        assert row |> LazyHTML.from_fragment() |> LazyHTML.query("p") |> LazyHTML.text() ==
                 "Bea ran out of room before finishing an answer. " <>
                   "Try asking for one part at a time."
      end

      check!(agent, message)
      Process.sleep(300)
      for page <- [view, second], do: assert(busy_lines(render(page)) == [])

      {:ok, third, _html} = live(conn, ~p"/chat/#{space.slug}")
      assert busy_lines(render(third)) == []
      assert has_element?(third, ~s([data-role="reply-failure"]))
    end
  end

  # Run one check of `message`'s watch now, as its timer would. No agent host
  # is connected here, so a verdict does not wait for one.
  defp check!(agent, message),
    do: send(Process.whereis(Watchdog), {:check, {agent.id, message.id}})

  defp busy_on_page!(view, agent, message) do
    check!(agent, message)

    assert_eventually(fn ->
      match?([{["busy"], "" <> _}], busy_lines(render(view))) and
        match?([%{busy: %{}}], Watchdog.watches())
    end)

    assert [{["busy"], text}] = busy_lines(render(view))
    assert text =~ "Bea is busy"
  end

  defp clear_on_page!(view, space) do
    [{pid, _busy}] = Map.to_list(Watchdog.busy_in_space(space.id))
    assert busy_lines(busy!(view, space, pid, nil)) == []
  end
end
