defmodule PlatformWeb.MeetingPresenceEventsTest do
  @moduledoc """
  Task 01a1e82a stage 2: the server half of the in-call toasts and the
  full-load guard. The shell pushes `meeting_presence:toast` for a join, a
  leave (naming who is still in the room) and a host-ended meeting, answers
  the guard's explicit leave with the same leave the bar's Leave runs, and
  renders the call state plus the authenticated route list on
  `#meeting-presence`. Real space, live meeting, active room and participant
  rows throughout.
  """
  use PlatformWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.Participant
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Repo
  alias Platform.Tasks.Project
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  @event "meeting_presence:toast"

  setup %{conn: conn} do
    _ = start_supervised(MeetingState)

    user =
      Repo.insert!(%User{
        email: "presence_#{System.unique_integer([:positive])}@example.com",
        name: "Pat Example",
        oidc_sub: "oidc-presence-#{System.unique_integer([:positive])}",
        preferences: %{"first_run_goal" => "existing"}
      })

    acme = Tenancy.get_org_by_slug!("acme")
    Repo.insert!(%OrgMembership{user_id: user.id, org_id: acme.id, role: "admin"})
    conn = init_test_session(conn, current_user_id: user.id)

    {:ok, project} =
      %Project{}
      |> Project.changeset(%{
        name: "Presence Project #{System.unique_integer([:positive])}",
        slug: "presence-project-#{System.unique_integer([:positive])}",
        org_id: acme.id
      })
      |> Repo.insert()

    {:ok, space} =
      Chat.create_space(%{
        name: "Weekly sync",
        slug: "presence-#{System.unique_integer([:positive])}",
        kind: "channel"
      })

    {:ok, host_row} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: "Pat Example",
        joined_at: DateTime.utc_now()
      })

    meeting_id = Platform.Types.UUIDv7.generate()

    {:ok, meeting} =
      %Meeting{id: meeting_id}
      |> Meeting.changeset(%{
        project_id: project.id,
        chat_space_id: space.id,
        host_participant_id: host_row.id,
        slug: "weekly-sync-#{System.unique_integer([:positive])}",
        name: "Weekly sync",
        status: "live",
        started_at: DateTime.utc_now(),
        livekit_room_name: "meeting-#{meeting_id}"
      })
      |> Repo.insert()

    {:ok, room} = Meetings.ensure_room(space.id)
    {:ok, room} = Meetings.activate_room(room)

    {:ok, me} =
      Meetings.upsert_live_participant(room, %{identity: "user:#{user.id}", name: "Pat Example"})

    other = other_user!("Sam Example")

    {:ok, _} =
      Meetings.upsert_live_participant(room, %{identity: "user:#{other.id}", name: "Sam Example"})

    on_exit(fn -> MeetingState.broadcast_left(user.id) end)

    %{conn: conn, user: user, space: space, meeting: meeting, room: room, me: me}
  end

  defp other_user!(name) do
    Repo.insert!(%User{
      email: "presence_other_#{System.unique_integer([:positive])}@example.com",
      name: name,
      oidc_sub: "oidc-presence-other-#{System.unique_integer([:positive])}"
    })
  end

  defp join!(%{user: user, space: space, meeting: meeting}) do
    :ok = MeetingState.broadcast_joined(user.id, space.id, space.name, space.slug, meeting.slug)
  end

  defp left_at(participant), do: Repo.get!(Participant, participant.id).left_at

  test "a join pushes \"You joined\"; the restore-on-reconnect re-broadcast does not", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/tasks")

    join!(ctx)
    _ = render(view)

    assert_push_event(view, @event, %{
      kind: "joined",
      name: "Weekly sync",
      meeting_id: meeting_id,
      mic: true,
      camera: false
    })

    assert meeting_id == ctx.meeting.id

    join!(ctx)
    _ = render(view)
    refute_push_event(view, @event, %{kind: "joined"})
  end

  test "#meeting-presence carries the call state and the authenticated routes", ctx do
    {:ok, view, _html} = live(ctx.conn, ~p"/tasks")

    assert has_element?(
             view,
             ~s(#meeting-presence[phx-hook="MeetingPresence"][data-call-active="false"])
           )

    join!(ctx)
    _ = render(view)

    assert has_element?(
             view,
             ~s(#meeting-presence[data-call-active="true"][data-meeting-id="#{ctx.meeting.id}"][data-meeting-name="Weekly sync"])
           )

    assert has_element?(
             view,
             ~s(#meeting-presence[data-return-path="/meetings/#{ctx.meeting.slug}"][data-call-room="false"])
           )

    assert has_element?(view, ~s(#meeting-presence[data-others-count="1"][data-can-end="true"]))

    [routes_json] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#meeting-presence")
      |> LazyHTML.attribute("data-auth-routes")

    routes = Jason.decode!(routes_json)
    assert "/chat/:space_slug" in routes
    assert "/calendar" in routes
    assert "/meetings/:slug" in routes
    refute "/admin" in routes
    refute "/canvases/:id" in routes
    assert routes == PlatformWeb.MeetingPresenceEvents.auth_route_patterns()
  end

  test "the bar's Leave stamps left_at and pushes \"You left\" naming who is still in", ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/calendar")
    _ = render(view)

    send(view.pid, :meeting_bar_leave)
    _ = render(view)

    refute is_nil(left_at(ctx.me))

    assert_push_event(view, @event, %{
      kind: "left",
      name: "Weekly sync",
      names: ["Sam Example"],
      count: 1,
      return_path: return_path
    })

    assert return_path == "/meetings/#{ctx.meeting.slug}"
    refute has_element?(view, "#meeting-top-bar")

    # Its own `:meeting_left` broadcast loops back; that is not a second leave.
    _ = render(view)
    refute_push_event(view, @event, %{kind: "left"})
  end

  # Task 01a2ba9f leave fix: the strip's Leave closes the row and the
  # MeetingState entry in its own event. A navigation right after the tap
  # puts the channel's `phx_leave` in the view's mailbox right behind the
  # click, AHEAD of the `:meeting_bar_leave` the click's handler sends the
  # view itself, so the view stops before that message runs. The test
  # builds exactly that mailbox: the click and the `phx_leave` frames are
  # sent to the view back to back, as the socket hands them over.
  test "a strip Leave followed at once by a navigation still closes the row", ctx do
    join!(ctx)
    {:ok, view, html} = live(ctx.conn, ~p"/calendar")
    assert has_element?(view, "#meeting-top-bar [data-bar-leave]")

    [cid] =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("[data-phx-component]:has(#meeting-top-bar)")
      |> LazyHTML.attribute("data-phx-component")

    ref = Process.monitor(view.pid)
    topic = "lv:#{view.id}"

    send(view.pid, %Phoenix.Socket.Message{
      topic: topic,
      event: "event",
      payload: %{
        "type" => "click",
        "event" => "leave_meeting",
        "value" => %{},
        "cid" => String.to_integer(cid)
      },
      ref: "98"
    })

    send(view.pid, %Phoenix.Socket.Message{
      topic: topic,
      event: "phx_leave",
      payload: %{},
      ref: "99"
    })

    assert_receive {:DOWN, ^ref, :process, _, _}, 2_000

    refute is_nil(left_at(ctx.me))
    assert MeetingState.get_for_user(ctx.user.id) == nil
  end

  test "a strip Leave answers meeting_bar_left, so the page drops the media after the server has it",
       ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/calendar")
    _ = render(view)

    view |> element("#meeting-top-bar [data-bar-leave]") |> render_click()

    assert_push_event(view, "meeting_bar_left", %{})
    refute is_nil(left_at(ctx.me))
    assert_push_event(view, @event, %{kind: "left", names: ["Sam Example"], count: 1})
    refute has_element?(view, "#meeting-top-bar")
    # The event's own broadcast loops back after the reset: one "You left".
    _ = render(view)
    refute_push_event(view, @event, %{kind: "left"})
  end

  # Task 01a2ba9f stage 1: for a chat call, Rejoin's target is the chat's
  # BARE path. meeting_presence.js compares it with `location.pathname` and
  # then pushes `join_meeting`, which ChatLive now answers; a `?call=open`
  # here would never match, and `/meetings/<channel slug>` never existed.
  test "a chat call's \"You left\" Rejoin goes to the chat's bare path", ctx do
    %{user: user, space: space} = ctx

    :ok =
      MeetingState.broadcast_joined(user.id, space.id, space.name, space.slug, nil, :chat_call)

    {:ok, view, _html} = live(ctx.conn, ~p"/calendar")
    _ = render(view)

    send(view.pid, :meeting_bar_leave)
    _ = render(view)

    assert_push_event(view, @event, %{kind: "left", return_path: return_path})
    assert return_path == "/chat/#{space.slug}"
  end

  test "a leave from another surface still says \"You left\"", ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/inbox")
    _ = render(view)

    :ok = Meetings.leave_for_user(ctx.space.id, ctx.user.id)
    :ok = MeetingState.broadcast_left(ctx.user.id)
    _ = render(view)

    assert_push_event(view, @event, %{kind: "left", names: ["Sam Example"], count: 1})
  end

  test "the guard's explicit leave replies with the left payload and pushes nothing", ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/calendar")
    _ = render(view)

    view |> element("#meeting-presence") |> render_hook("meeting_presence_leave", %{})

    assert_reply(view, %{
      left: %{kind: "left", name: "Weekly sync", names: ["Sam Example"], count: 1}
    })

    refute is_nil(left_at(ctx.me))
    assert is_nil(MeetingState.get_for_user(ctx.user.id))
    refute has_element?(view, "#meeting-top-bar")
    refute_push_event(view, @event, %{kind: "left"})
  end

  test "a host-ended meeting pushes \"<host> ended <name>\", leaves, and drops the bar", ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/tasks")
    _ = render(view)
    assert has_element?(view, "#meeting-top-bar")

    {:ok, _ended} = Meetings.end_meeting(ctx.meeting)
    _ = render(view)

    assert_push_event(view, @event, %{kind: "ended", host: "Pat Example", name: "Weekly sync"})
    refute_push_event(view, @event, %{kind: "left"})
    refute has_element?(view, "#meeting-top-bar")
    refute is_nil(left_at(ctx.me))
  end

  test "End for everyone ends the meeting for its host", ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/tasks")
    _ = render(view)

    view |> element("#meeting-presence") |> render_hook("meeting_presence_end", %{})
    _ = render(view)

    assert Repo.get!(Meeting, ctx.meeting.id).status == "ended"
    assert_push_event(view, @event, %{kind: "ended", name: "Weekly sync"})
  end

  test "End for everyone is refused for someone who is not the host", ctx do
    {:ok, _} =
      ctx.meeting
      |> Ecto.Changeset.change(host_participant_id: nil)
      |> Repo.update()

    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/tasks")
    _ = render(view)
    assert has_element?(view, ~s(#meeting-presence[data-can-end="false"]))

    view |> element("#meeting-presence") |> render_hook("meeting_presence_end", %{})
    _ = render(view)

    assert Repo.get!(Meeting, ctx.meeting.id).status == "live"
  end

  # Stage 3 rider: `:meeting_can_end` is computed when the shell tracks the
  # meeting and can go stale (the host changed since). The end handler must
  # re-check on the meeting it fetches, not trust the assign.
  test "End for everyone re-checks the host when the assign is stale", ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/tasks")
    _ = render(view)
    assert has_element?(view, ~s(#meeting-presence[data-can-end="true"]))

    {:ok, _} =
      ctx.meeting
      |> Ecto.Changeset.change(host_participant_id: nil)
      |> Repo.update()

    # The assign still says this viewer may end it.
    assert has_element?(view, ~s(#meeting-presence[data-can-end="true"]))

    view |> element("#meeting-presence") |> render_hook("meeting_presence_end", %{})
    _ = render(view)

    assert Repo.get!(Meeting, ctx.meeting.id).status == "live"
    refute_push_event(view, @event, %{kind: "ended"})
  end

  test "#meeting-presence carries the other names and the join time for the lock screen",
       ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/tasks")
    _ = render(view)

    assert has_element?(view, ~s(#meeting-presence[data-other-names='["Sam Example"]']))
    assert has_element?(view, "#meeting-presence[data-started-at]")
  end

  # Task 01a23c2b stage 2: a move to another project of the same org. The
  # bar's subscription was on the OLD project's topic; `{:meeting_ended, _}`
  # is broadcast on the NEW one, so the shell must follow the move or the
  # call never ends in the bar.
  test "after a move to another project, the bar still hears the meeting end", ctx do
    {:ok, beta} =
      %Project{}
      |> Project.changeset(%{
        name: "Presence Beta #{System.unique_integer([:positive])}",
        slug: "presence-beta-#{System.unique_integer([:positive])}",
        org_id: Tenancy.get_org_by_slug!("acme").id
      })
      |> Repo.insert()

    old_topic = Meetings.project_meetings_topic(ctx.meeting.project_id)
    new_topic = Meetings.project_meetings_topic(beta.id)

    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/tasks")
    _ = render(view)
    assert has_element?(view, "#meeting-top-bar")
    assert old_topic in Registry.keys(Platform.PubSub, view.pid)

    assert {:ok, moved} = Meetings.move_meeting_for_user(ctx.meeting.id, beta.id, ctx.user)
    assert moved.project_id == beta.id
    _ = render(view)

    keys = Registry.keys(Platform.PubSub, view.pid)
    assert new_topic in keys
    refute old_topic in keys
    assert has_element?(view, "#meeting-top-bar")

    {:ok, _ended} = Meetings.end_meeting(Repo.get!(Meeting, ctx.meeting.id))
    _ = render(view)

    assert_push_event(view, @event, %{kind: "ended", name: "Weekly sync"})
    refute has_element?(view, "#meeting-top-bar")
  end

  # CalendarLive takes the project topic itself; a second shell subscription
  # would hand it every lifecycle event twice.
  test "takes the project topic once, and never doubles a host's own", ctx do
    join!(ctx)
    topic = Meetings.project_meetings_topic(ctx.meeting.project_id)

    {:ok, tasks, _html} = live(ctx.conn, ~p"/tasks")
    _ = render(tasks)
    assert Platform.PubSub |> Registry.keys(tasks.pid) |> Enum.count(&(&1 == topic)) == 1

    {:ok, cal, _html} = live(ctx.conn, ~p"/calendar")
    _ = render(cal)
    assert Platform.PubSub |> Registry.keys(cal.pid) |> Enum.count(&(&1 == topic)) == 1
  end

  # Task 01a1e82a remediation, finding 3: the clock is the MEETING's elapsed
  # time. `MeetingState` restamps `started_at` on every join broadcast
  # (including the restore after the call room), which restarted it at 0:00.
  test "the bar and #meeting-presence count from the meeting's start, across a restore", ctx do
    started = DateTime.add(DateTime.utc_now(), -600, :second)

    {:ok, _} =
      ctx.meeting
      |> Ecto.Changeset.change(started_at: started)
      |> Repo.update()

    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/calendar")
    _ = render(view)

    iso = DateTime.to_iso8601(Repo.get!(Meeting, ctx.meeting.id).started_at)
    assert has_element?(view, ~s(#meeting-top-bar[data-started-at="#{iso}"]))
    assert has_element?(view, ~s(#meeting-presence[data-started-at="#{iso}"]))

    # The restore re-broadcast (leaving the call room) does not restart it.
    join!(ctx)
    _ = render(view)
    assert has_element?(view, ~s(#meeting-top-bar[data-started-at="#{iso}"]))

    {:ok, other, _html} = live(ctx.conn, ~p"/inbox")
    assert has_element?(other, ~s(#meeting-top-bar[data-started-at="#{iso}"]))
  end

  # Task 01a1e82a remediation, finding 8, behind a confirmation since task
  # 01a2ba9f stage 2: the first tap only asks; Keep backs out.
  test "the bar's End call for everyone asks first, then ends the meeting for its host", ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/tasks")
    _ = render(view)

    refute has_element?(view, "#meeting-top-bar [data-bar-end]")

    view
    |> element("#meeting-top-bar [data-bar-end-ask]", "End call for everyone")
    |> render_click()

    assert Repo.get!(Meeting, ctx.meeting.id).status != "ended"

    confirm = "#meeting-bar-end-confirm"
    assert has_element?(view, ~s(#{confirm}[role="group"]))

    assert has_element?(
             view,
             "#{confirm} #meeting-bar-end-confirm-title",
             "End the call for everyone in"
           )

    assert has_element?(view, "#{confirm} [data-bar-end-cancel]", "Keep the call")
    assert view |> element("#{confirm} [data-bar-end-cancel]") |> render() =~ "focus"
    assert view |> element("#{confirm} [data-bar-end]") |> render() =~ "meeting_presence_end"
    refute has_element?(view, "#meeting-top-bar [data-bar-end-ask]")

    view |> element("#meeting-bar-end-confirm [data-bar-end-cancel]") |> render_click()
    refute has_element?(view, "#meeting-bar-end-confirm")
    assert has_element?(view, "#meeting-top-bar [data-bar-end-ask]")
    assert Repo.get!(Meeting, ctx.meeting.id).status != "ended"

    view |> element("#meeting-top-bar [data-bar-end-ask]") |> render_click()

    view
    |> element("#meeting-bar-end-confirm [data-bar-end]", "End call for everyone")
    |> render_click()

    _ = render(view)

    assert Repo.get!(Meeting, ctx.meeting.id).status == "ended"
    assert_push_event(view, @event, %{kind: "ended", name: "Weekly sync"})
    refute has_element?(view, "#meeting-top-bar")
  end

  test "#meeting-presence carries the current path for the Rejoin intent", ctx do
    join!(ctx)
    {:ok, view, _html} = live(ctx.conn, ~p"/inbox")
    assert has_element?(view, ~s(#meeting-presence[data-path="/inbox"]))
  end
end
