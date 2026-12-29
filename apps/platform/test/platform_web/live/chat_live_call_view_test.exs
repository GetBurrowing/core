defmodule PlatformWeb.ChatLiveCallViewTest do
  @moduledoc """
  Task 01a2ba9f stage 1: a call started from a chat gets a real Return-to-call
  target. A channel call and a DM call have no meeting slug; the banner sends
  them to their own chat with `?call=open`, which ChatLive reads into the
  server-held `:call_view_open` and then strips with a replace patch.

  On a connected MOUNT the strip is a patch LiveView applies inside the join
  (it re-runs `handle_params/3` with the new URL), which the test client does
  not report as a patch; the same-LiveView cases assert the strip.

  `?call=open` opens the view of a call the viewer is ALREADY in. It never
  joins: no call here, or someone else's call, leaves everything untouched.

  The LiveKit token in any payload is never printed.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.Participant, as: MeetingParticipant
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Repo

  setup do
    _ = start_supervised(MeetingState)
    livekit = Application.get_env(:platform, :livekit, [])
    meetings_enabled = Application.get_env(:platform, :meetings_enabled)

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    Application.put_env(:platform, :meetings_enabled, true)

    on_exit(fn ->
      Application.put_env(:platform, :livekit, livekit)
      Application.put_env(:platform, :meetings_enabled, meetings_enabled)
    end)

    :ok
  end

  defp user!(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "chat-call-view-#{n}@example.com",
      name: name,
      oidc_sub: "oidc-chat-call-view-#{n}"
    })
  end

  defp channel!(members) do
    n = System.unique_integer([:positive])

    {:ok, channel} =
      Chat.create_space(%{name: "Call View #{n}", slug: "call-view-#{n}", kind: "channel"})

    for member <- members do
      {:ok, _} =
        Chat.add_participant(channel.id, %{
          participant_type: "user",
          participant_id: member.id,
          display_name: member.name,
          joined_at: DateTime.utc_now()
        })
    end

    channel
  end

  defp conn_as(conn, user), do: init_test_session(conn, current_user_id: user.id)

  defp chat_path(space), do: "/chat/#{space.slug || space.id}"

  defp open_as(conn, user, space, query \\ "") do
    {:ok, view, _html} = conn |> conn_as(user) |> live(chat_path(space) <> query)
    view
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp q(view, selector),
    do: view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp overlay_open(view) do
    view
    |> q(~s([data-role="quickmeet-mobile-overlay"]))
    |> LazyHTML.attribute("data-call-view-open")
  end

  defp overlay_classes(view) do
    view
    |> q(~s([data-role="quickmeet-mobile-overlay"]))
    |> LazyHTML.attribute("class")
    |> Enum.flat_map(&String.split/1)
  end

  defp return_href(view),
    do: view |> q("[data-role=meeting-return]") |> LazyHTML.attribute("href")

  defp active_rows(space, user) do
    Repo.aggregate(
      from(p in MeetingParticipant,
        join: r in assoc(p, :room),
        where: r.space_id == ^space.id and p.user_id == ^user.id and is_nil(p.left_at)
      ),
      :count
    )
  end

  # Start a call the way the chat's call button does.
  defp start_call(view) do
    render_click(view, "meeting_join", %{})
    assert_push_event(view, "join-meeting", payload)
    payload
  end

  describe "a channel call" do
    setup %{conn: conn} do
      alice = user!("Alice Park")
      channel = channel!([alice])
      %{conn: conn, alice: alice, channel: channel}
    end

    test "its state names the kind and carries no meeting slug", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.channel)
      start_call(view)

      state = MeetingState.get_for_user(ctx.alice.id)
      assert state.call_kind == :chat_call
      # The old bug: the CHANNEL slug was broadcast as the meeting slug, so
      # the banner linked to /meetings/<channel slug>, "Meeting not found."
      assert state.meeting_slug == nil
      assert state.space_slug == ctx.channel.slug
    end

    test "joining opens the call view; minimizing is server state and shows the banner", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.channel)
      start_call(view)

      assert assigns(view).call_view_open == true
      assert overlay_open(view) == ["true"]
      refute "hidden" in overlay_classes(view)
      # The call's own chat with the view up is the call room: no doubled UI.
      assert assigns(view).in_call_room == true
      refute has_element?(view, "#meeting-top-bar")

      render_click(view, "call_view_minimize", %{})

      assert assigns(view).call_view_open == false
      assert overlay_open(view) == ["false"]
      assert "hidden" in overlay_classes(view)
      assert assigns(view).in_call_room == false
      assert return_href(view) == ["#{chat_path(ctx.channel)}?call=open"]
    end

    test "the banner target reopens the view in the same LiveView, without joining", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.channel)
      %{room_name: room_name} = start_call(view)
      render_click(view, "call_view_minimize", %{})
      meetings_before = Repo.aggregate(Meeting, :count)

      render_patch(view, "#{chat_path(ctx.channel)}?call=open")

      # The parameter is consumed and stripped with a replace patch.
      assert_patched(view, chat_path(ctx.channel))
      assert assigns(view).call_view_open == true
      assert overlay_open(view) == ["true"]
      assert assigns(view).in_call_room == true
      refute has_element?(view, "#meeting-top-bar")

      # No second join: no `join-meeting` push, still one participant row,
      # the same room, no new meeting row.
      refute_push_event(view, "join-meeting", _)
      assert active_rows(ctx.channel, ctx.alice) == 1
      assert assigns(view).call_room_name == room_name
      assert Repo.aggregate(Meeting, :count) == meetings_before
    end

    test "after the URL is stripped, the open state stays server-held", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.channel)
      start_call(view)
      render_click(view, "call_view_minimize", %{})
      render_patch(view, "#{chat_path(ctx.channel)}?call=open")
      assert_patched(view, chat_path(ctx.channel))

      # Minimizing again changes the state, not the URL.
      render_click(view, "call_view_minimize", %{})
      assert assigns(view).call_view_open == false
      assert return_href(view) == ["#{chat_path(ctx.channel)}?call=open"]
    end

    test "from another page, the banner restores the held call into a fresh ChatLive", ctx do
      first = open_as(ctx.conn, ctx.alice, ctx.channel)
      %{room_name: room_name} = start_call(first)
      render_click(first, "call_view_minimize", %{})

      # The shell elsewhere renders the target...
      {:ok, tasks, _} = ctx.conn |> conn_as(ctx.alice) |> live(~p"/tasks")
      assert return_href(tasks) == ["#{chat_path(ctx.channel)}?call=open"]

      # ...and following it mounts a new ChatLive, which re-adopts the call
      # (the same room name the client kept connected) and opens its view.
      fresh = open_as(ctx.conn, ctx.alice, ctx.channel, "?call=open")
      assert_push_event(fresh, "join-meeting", %{room_name: ^room_name})

      assert assigns(fresh).in_meeting == true
      assert assigns(fresh).call_view_open == true
      assert overlay_open(fresh) == ["true"]
      assert active_rows(ctx.channel, ctx.alice) == 1
    end

    test "Rejoin's join_meeting is ChatLive's explicit join", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.channel)
      render_hook(view, "join_meeting", %{})

      assert_push_event(view, "join-meeting", _)
      assert assigns(view).in_meeting == true
      assert active_rows(ctx.channel, ctx.alice) == 1
    end
  end

  describe "a DM call" do
    setup %{conn: conn} do
      alice = user!("Alice Park")
      bob = user!("Bob Lee")
      {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)
      %{conn: conn, alice: alice, bob: bob, dm: dm}
    end

    test "names the other person and links to the DM by id with the call view", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.dm)
      start_call(view)

      state = MeetingState.get_for_user(ctx.alice.id)
      assert state.call_kind == :dm_call
      assert state.meeting_slug == nil
      assert state.space_name == "Bob Lee"

      render_click(view, "call_view_minimize", %{})
      assert return_href(view) == ["/chat/#{ctx.dm.id}?call=open"]

      assert view |> q("[data-role=meeting-name]") |> LazyHTML.text() |> String.trim() ==
               "Bob Lee"

      assert view
             |> q(~s([data-role="quickmeet-mobile-overlay"] header > div:first-child p))
             |> LazyHTML.text()
             |> String.trim() == "Bob Lee"
    end

    test "?call=open reopens the hidden DM call view", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.dm)
      start_call(view)
      render_click(view, "call_view_minimize", %{})
      assert "hidden" in overlay_classes(view)

      render_patch(view, "/chat/#{ctx.dm.id}?call=open")
      assert_patched(view, "/chat/#{ctx.dm.id}")

      refute "hidden" in overlay_classes(view)
      assert assigns(view).call_view_open == true
      refute_push_event(view, "join-meeting", _)
    end
  end

  describe "?call=open never joins by itself" do
    test "a space with no call: nothing happens", %{conn: conn} do
      alice = user!("Alice Park")
      channel = channel!([alice])

      view = open_as(conn, alice, channel, "?call=open")

      assert assigns(view).in_meeting == false
      assert assigns(view).call_view_open == false
      refute_push_event(view, "join-meeting", _)
      assert active_rows(channel, alice) == 0
      assert MeetingState.get_for_user(alice.id) == nil
    end

    test "someone else's call in the space is not joined", %{conn: conn} do
      alice = user!("Alice Park")
      bob = user!("Bob Lee")
      channel = channel!([alice, bob])

      bob_view = open_as(conn, bob, channel)
      start_call(bob_view)

      view = open_as(conn, alice, channel, "?call=open")

      assert assigns(view).in_meeting == false
      refute_push_event(view, "join-meeting", _)
      assert active_rows(channel, alice) == 0
      assert MeetingState.get_for_user(alice.id) == nil
    end

    test "a held call in ANOTHER space is not restored here", %{conn: conn} do
      alice = user!("Alice Park")
      call_space = channel!([alice])
      other = channel!([alice])

      first = open_as(conn, alice, call_space)
      start_call(first)

      view = open_as(conn, alice, other, "?call=open")

      assert assigns(view).in_meeting == false
      refute_push_event(view, "join-meeting", _)
      assert active_rows(other, alice) == 0
    end
  end

  # The regression the ticket reports: a chat call's banner sent people to
  # MeetingLive, which said "Meeting not found." and bounced to /calendar.
  describe "from the meetings page" do
    test "a chat call's banner target is the chat, never a /meetings route", %{conn: conn} do
      alice = user!("Alice Park")

      Repo.insert!(%Platform.Tenancy.OrgMembership{
        user_id: alice.id,
        org_id: Platform.TenancyFixtures.acme_org_id(),
        role: "admin"
      })

      conn = conn_as(conn, alice)
      channel = channel!([alice])

      {:ok, view, _} = live(conn, chat_path(channel))
      start_call(view)

      # An unrelated meeting's page: MeetingLive, where the bar shows.
      {:ok, project} =
        Platform.Tasks.create_project(%{
          name: "Call View Project #{System.unique_integer([:positive])}",
          org_id: Platform.TenancyFixtures.acme_org_id()
        })

      {:ok, other} = Meetings.create_meeting(%{project_id: project.id, name: "Other sync"})

      {:ok, meeting_view, _} = live(conn, ~p"/meetings/#{other.slug}")
      assert meeting_view.module == PlatformWeb.MeetingLive

      [href] = return_href(meeting_view)
      assert href == "#{chat_path(channel)}?call=open"
      refute String.starts_with?(href, "/meetings")

      {:ok, landed, html} = live(conn, href)
      assert landed.module == PlatformWeb.ChatLive
      refute html =~ "Meeting not found."
      assert Meetings.get_live_meeting_for_space(channel.id) == nil
    end
  end

  # ── Stage 4: every back path keeps the call reachable ────────────────

  defp overlay_title(view) do
    view
    |> q(~s([data-role="quickmeet-mobile-overlay"] header > div:first-child p))
    |> LazyHTML.text()
    |> String.trim()
  end

  defp panel_title(view) do
    view
    |> q(~s(#meeting-panel > div:first-child > div:first-child p))
    |> LazyHTML.text()
    |> String.trim()
  end

  defp panel_classes(view) do
    view
    |> q("#meeting-panel")
    |> LazyHTML.attribute("class")
    |> Enum.flat_map(&String.split/1)
  end

  describe "the call view stays in the call's own chat (stage 4)" do
    setup %{conn: conn} do
      alice = user!("Alice Park")
      call_space = channel!([alice])
      other = channel!([alice])
      %{conn: conn, alice: alice, call_space: call_space, other: other}
    end

    test "another chat while the view is OPEN shows that chat, not the call view", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(view)
      assert overlay_open(view) == ["true"]

      # Never minimized: the server still holds the view open.
      render_patch(view, chat_path(ctx.other))
      assert assigns(view).in_meeting == true
      assert assigns(view).call_view_open == true

      assert overlay_open(view) == ["false"]
      assert "hidden" in overlay_classes(view)
      refute "lg:flex" in panel_classes(view)
      # The tab bar's hide rule keys on a visible [data-in-call].
      refute has_element?(view, "[data-in-call]:not(.hidden)")

      # ...with the banner on top, pointing at the call's own chat.
      assert assigns(view).in_call_room == false
      assert has_element?(view, "#meeting-top-bar")
      assert return_href(view) == ["#{chat_path(ctx.call_space)}?call=open"]
    end

    test "the call view is titled with the call's chat, never the chat on screen", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(view)
      render_click(view, "call_view_minimize", %{})
      render_patch(view, chat_path(ctx.other))

      assert overlay_title(view) == ctx.call_space.name
      assert panel_title(view) == ctx.call_space.name
      refute overlay_title(view) == ctx.other.name
    end

    test "the banner target from another chat opens THAT call in one step", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(view)
      render_click(view, "call_view_minimize", %{})
      render_patch(view, chat_path(ctx.other))
      assert overlay_open(view) == ["false"]

      render_patch(view, "#{chat_path(ctx.call_space)}?call=open")
      assert_patched(view, chat_path(ctx.call_space))

      assert overlay_open(view) == ["true"]
      refute "hidden" in overlay_classes(view)
      assert overlay_title(view) == ctx.call_space.name
      assert assigns(view).in_call_room == true
      refute_push_event(view, "join-meeting", _)
    end

    test "the overlay is a dismissable layer whose native Back minimizes", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(view)

      assert view
             |> q(
               ~s(#quickmeet-mobile-overlay[phx-hook="CallViewLayer"][data-role="quickmeet-mobile-overlay"])
             )
             |> Enum.count() == 1

      [minimize] =
        view
        |> q(~s(#quickmeet-mobile-overlay [data-role="quickmeet-minimize"]))
        |> Enum.to_list()

      assert LazyHTML.attribute(minimize, "data-native-back") == ["close"]
      assert LazyHTML.attribute(minimize, "aria-label") == ["Back to chat"]
      assert [click] = LazyHTML.attribute(minimize, "phx-click")
      assert click =~ "call_view_minimize"
      assert click =~ "meeting-presence:minimized"

      # The minimize the layer's back pushes is the same server event.
      render_hook(view, "call_view_minimize", %{})
      assert assigns(view).call_view_open == false
      assert overlay_open(view) == ["false"]
      assert has_element?(view, "#meeting-top-bar")
    end
  end

  # ── Stage 4 review: one call at a time ──────────────────────────────────
  #
  # The reviewer's duplicate: a hop through Tasks mounts a fresh ChatLive
  # with `:in_meeting` false, so every OTHER chat offered Call again while the
  # banner said "In call". Tapping it opened a second Room and a second
  # participant row, and the first row stayed open even after leaving the
  # second call.
  describe "one call at a time (stage 4 review)" do
    setup %{conn: conn} do
      alice = user!("Alice Park")
      call_space = channel!([alice])
      other = channel!([alice])
      %{conn: conn, alice: alice, call_space: call_space, other: other}
    end

    # Every control that starts a call from a chat: the desktop header's
    # Call, the phone header's, and the details panel's "Start a call".
    defp call_controls(view) do
      render_click(view, "details_open", %{"page" => "space"})

      for sel <- ["#chat-call", ~s([data-role="space-call"]), ~s([data-role="details-call"])],
          has_element?(view, sel),
          do: sel
    end

    test "another chat in a fresh ChatLive offers no Call while the call is held", ctx do
      first = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(first)

      view = open_as(ctx.conn, ctx.alice, ctx.other)

      assert assigns(view).in_meeting == false
      assert assigns(view).call_elsewhere == true
      assert call_controls(view) == []

      # The control: the same chat offers all three with no call held.
      render_click(first, "meeting_leave", %{})
      fresh = open_as(ctx.conn, ctx.alice, ctx.other)
      assert length(call_controls(fresh)) == 3
    end

    test "a join pushed from another chat anyway is refused: no Room, no second row", ctx do
      first = open_as(ctx.conn, ctx.alice, ctx.call_space)
      %{room_name: room_name} = start_call(first)

      view = open_as(ctx.conn, ctx.alice, ctx.other)
      html = render_hook(view, "meeting_join", %{})

      refute_push_event(view, "join-meeting", _)
      assert html =~ "in a call in #{ctx.call_space.name}"
      assert assigns(view).in_meeting == false
      assert active_rows(ctx.other, ctx.alice) == 0
      assert active_rows(ctx.call_space, ctx.alice) == 1
      assert %{space_id: held} = MeetingState.get_for_user(ctx.alice.id)
      assert held == ctx.call_space.id
      assert room_name =~ ctx.call_space.id
    end

    test "the call's own chat still re-adopts the held call, with one row", ctx do
      first = open_as(ctx.conn, ctx.alice, ctx.call_space)
      %{room_name: room_name} = start_call(first)

      view = open_as(ctx.conn, ctx.alice, ctx.call_space)
      assert assigns(view).call_elsewhere == false
      assert has_element?(view, "#chat-call")

      render_click(view, "meeting_join", %{})
      assert_push_event(view, "join-meeting", %{room_name: ^room_name})
      assert active_rows(ctx.call_space, ctx.alice) == 1
    end

    test "Call comes back in the other chat once the held call is left", ctx do
      first = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(first)
      view = open_as(ctx.conn, ctx.alice, ctx.other)
      refute has_element?(view, "#chat-call")

      render_click(first, "meeting_leave", %{})
      assert active_rows(ctx.call_space, ctx.alice) == 0

      # `:meeting_left` reaches the other ChatLive on the user's topic (its
      # shell hook consumes it and refreshes the chat's `:call_elsewhere`).
      _ = :sys.get_state(view.pid)
      assert assigns(view).call_elsewhere == false
      assert has_element?(view, "#chat-call")

      start_call(view)
      assert active_rows(ctx.other, ctx.alice) == 1
    end

    test "a state entry whose participant row is closed blocks nothing", ctx do
      first = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(first)

      # The LiveKit webhook closed the row; the ETS entry is still there.
      Meetings.leave_for_user(ctx.call_space.id, ctx.alice.id)
      assert MeetingState.get_for_user(ctx.alice.id) != nil

      view = open_as(ctx.conn, ctx.alice, ctx.other)
      assert assigns(view).call_elsewhere == false
      start_call(view)
      assert active_rows(ctx.other, ctx.alice) == 1
    end

    test "Leave after opening another chat closes the CALL's row", ctx do
      view = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(view)
      render_click(view, "call_view_minimize", %{})
      render_patch(view, chat_path(ctx.other))

      render_click(view, "meeting_leave", %{})

      assert active_rows(ctx.call_space, ctx.alice) == 0
      assert active_rows(ctx.other, ctx.alice) == 0
    end

    test "a disconnect reported to a chat that did not join closes the CALL's row", ctx do
      first = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(first)

      # A fresh ChatLive in another chat (after a hop) hears the Room's
      # Disconnected: it never joined, so it has no `:call_space_id`.
      view = open_as(ctx.conn, ctx.alice, ctx.other)
      render_hook(view, "meeting_left", %{})

      assert active_rows(ctx.call_space, ctx.alice) == 0
      assert MeetingState.get_for_user(ctx.alice.id) == nil
    end

    test "a calendar meeting's Join is refused while a chat call is held", ctx do
      Repo.insert!(%Platform.Tenancy.OrgMembership{
        user_id: ctx.alice.id,
        org_id: Platform.TenancyFixtures.acme_org_id(),
        role: "admin"
      })

      first = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(first)

      {:ok, project} =
        Platform.Tasks.create_project(%{
          name: "One Call Project #{System.unique_integer([:positive])}",
          org_id: Platform.TenancyFixtures.acme_org_id()
        })

      {:ok, meeting} = Meetings.create_meeting(%{project_id: project.id, name: "Weekly review"})

      {:ok, meeting_view, _} =
        ctx.conn |> conn_as(ctx.alice) |> live(~p"/meetings/#{meeting.slug}")

      html = render_click(meeting_view, "meeting_join", %{})

      refute_push_event(meeting_view, "join-meeting", _)
      assert html =~ "in a call in #{ctx.call_space.name}"
      assert active_rows(%{id: meeting.chat_space_id}, ctx.alice) == 0
      assert active_rows(ctx.call_space, ctx.alice) == 1
      # Nothing was started for a join that was refused.
      assert Repo.get!(Meeting, meeting.id).status == "scheduled"
    end
  end

  # ── Stage 4 re-review: the meeting page and the DM wording ──────────────
  describe "one call at a time on the meeting page (stage 4 re-review)" do
    setup %{conn: conn} do
      alice = user!("Alice Park")
      call_space = channel!([alice])

      Repo.insert!(%Platform.Tenancy.OrgMembership{
        user_id: alice.id,
        org_id: Platform.TenancyFixtures.acme_org_id(),
        role: "admin"
      })

      {:ok, project} =
        Platform.Tasks.create_project(%{
          name: "One Call Page #{System.unique_integer([:positive])}",
          org_id: Platform.TenancyFixtures.acme_org_id()
        })

      {:ok, meeting} = Meetings.create_meeting(%{project_id: project.id, name: "Weekly review"})
      %{conn: conn, alice: alice, call_space: call_space, meeting: meeting}
    end

    defp meeting_page(ctx) do
      {:ok, view, _} =
        ctx.conn |> conn_as(ctx.alice) |> live(~p"/meetings/#{ctx.meeting.slug}")

      view
    end

    defp elsewhere_lines(view) do
      view
      |> q(~s([data-role="meeting-call-elsewhere"]))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
    end

    test "Join is hidden and the page names the held call instead", ctx do
      first = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(first)

      view = meeting_page(ctx)
      refute has_element?(view, ~s([data-role="meeting-join"]))

      line = "Leave your call in #{ctx.call_space.name} to join this one."
      # The header pill (lg) and the row under the header (below lg).
      assert elsewhere_lines(view) == [line, line]

      # The server still refuses a join pushed anyway.
      render_hook(view, "meeting_join", %{})
      refute_push_event(view, "join-meeting", _)
      assert active_rows(%{id: ctx.meeting.chat_space_id}, ctx.alice) == 0
      assert Repo.get!(Meeting, ctx.meeting.id).status == "scheduled"
    end

    test "Join comes back once the held call is left", ctx do
      first = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(first)
      view = meeting_page(ctx)
      assert elsewhere_lines(view) != []

      render_click(first, "meeting_leave", %{})
      _ = :sys.get_state(view.pid)

      assert elsewhere_lines(view) == []
      assert has_element?(view, ~s([data-role="meeting-join"]))
    end

    test "with no other call the page offers Join and no line", ctx do
      view = meeting_page(ctx)
      assert has_element?(view, ~s([data-role="meeting-join"]))
      assert elsewhere_lines(view) == []
    end

    test "a held DM call reads 'with <name>' on the page and in the refusal", ctx do
      bob = user!("Bob Lee")
      {:ok, dm} = Chat.find_or_create_dm(ctx.alice.id, "user", bob.id)
      first = open_as(ctx.conn, ctx.alice, dm)
      start_call(first)

      view = meeting_page(ctx)
      line = "Leave your call with Bob Lee to join this one."
      assert elsewhere_lines(view) == [line, line]

      html = render_hook(view, "meeting_join", %{})
      assert html =~ "You&#39;re in a call with Bob Lee. Leave it to start another."
      refute html =~ "in a call in Bob Lee"
    end
  end

  describe "the refusal's wording (stage 4 re-review)" do
    alias PlatformWeb.ChatLive.MeetingHooks

    test "a DM call is 'with', a channel or meeting is 'in'" do
      assert MeetingHooks.in_another_call_message(%{call_kind: :dm_call, space_name: "Dev Sam"}) ==
               "You're in a call with Dev Sam. Leave it to start another."

      assert MeetingHooks.in_another_call_message(%{
               call_kind: :chat_call,
               space_name: "Design sync"
             }) == "You're in a call in Design sync. Leave it to start another."

      assert MeetingHooks.in_another_call_message(%{call_kind: :meeting, space_name: "Standup"}) ==
               "You're in a call in Standup. Leave it to start another."

      assert MeetingHooks.in_another_call_message(%{}) ==
               "You're in a call in another chat. Leave it to start another."
    end
  end

  # ── Stage 4 review: a long call name is read whole on the call view ──────
  describe "the call view's title" do
    test "carries the full name and wraps it, never an ellipsis", %{conn: conn} do
      alice = user!("Alice Park")
      name = "Quarterly planning review for northern region product and design teams"
      assert String.length(name) == 70

      n = System.unique_integer([:positive])

      {:ok, space} =
        Chat.create_space(%{name: name, slug: "call-view-long-#{n}", kind: "channel"})

      {:ok, _} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: alice.id,
          display_name: alice.name,
          joined_at: DateTime.utc_now()
        })

      view = open_as(conn, alice, space)
      start_call(view)

      titles = q(view, ~s([data-role="call-view-title"]))
      assert Enum.count(titles) == 2

      for title <- titles do
        assert LazyHTML.text(title) |> String.trim() == name
        classes = title |> LazyHTML.attribute("class") |> Enum.flat_map(&String.split/1)
        refute "truncate" in classes
        refute Enum.any?(classes, &String.starts_with?(&1, "line-clamp"))
        assert "[overflow-wrap:anywhere]" in classes
      end

      # Neither header is a fixed height the wrapped name would overflow.
      for header <- [
            ~s([data-role="quickmeet-mobile-overlay"] header),
            "#meeting-panel > div:first-child"
          ] do
        classes =
          view |> q(header) |> LazyHTML.attribute("class") |> Enum.flat_map(&String.split/1)

        refute "h-12" in classes, "#{header} is a fixed h-12"
      end
    end
  end

  # Task 01a2ba9f, Moore's Switch finding, web half. Call 1 is a channel
  # call held on a computer tab; call 2 is a DM call that rings the person.
  # Answering it on the phone moves them over (`NativeCall.join/2`); the
  # tab's own late `meeting_left` must leave call 2 alone, and a web join
  # while a call is held stays refused even for a rung call.
  describe "answering a ring elsewhere while a call is held" do
    setup %{conn: conn} do
      Application.put_env(:platform, :notifications_module, __MODULE__.Quiet)
      Application.put_env(:platform, :voip_push_module, __MODULE__.Quiet)

      on_exit(fn ->
        Application.delete_env(:platform, :notifications_module)
        Application.delete_env(:platform, :voip_push_module)
      end)

      alice = user!("Alice Park")
      bob = user!("Bob Lee")
      org = Platform.Tenancy.get_org_by_slug!("globex")
      Platform.ExternalUserFixtures.plain_member!(alice, org)
      Platform.ExternalUserFixtures.plain_member!(bob, org)

      call_space = channel!([alice])
      other = channel!([alice])
      {:ok, dm} = Chat.find_or_create_dm(bob.id, "user", alice.id)
      {:ok, _} = Meetings.join_for_user(dm.id, bob.id, bob.name)
      call = Repo.one!(from(m in Meeting, where: m.chat_space_id == ^dm.id))

      Repo.delete_all(
        from(r in Platform.Meetings.Ring,
          where: r.meeting_id == ^call.id and r.user_id == ^alice.id
        )
      )

      %Platform.Meetings.Ring{}
      |> Platform.Meetings.Ring.changeset(%{
        meeting_id: call.id,
        user_id: alice.id,
        inviter_user_id: bob.id,
        trigger: "meeting_started",
        state: "ringing"
      })
      |> Repo.insert!()

      test_pid = self()
      {:ok, _} = Application.ensure_all_started(:req)
      Application.put_env(:platform, :livekit_req_client, Req.new(plug: {Req.Test, :web_move}))

      Req.Test.stub(:web_move, fn conn ->
        {:ok, raw, conn} = Plug.Conn.read_body(conn)

        if conn.request_path == "/twirp/livekit.RoomService/RemoveParticipant" do
          %{"room" => room, "identity" => identity} = Jason.decode!(raw)
          send(test_pid, {:livekit_remove, room, identity})
        end

        Req.Test.json(conn, %{})
      end)

      on_exit(&Platform.LivekitStubPlug.restore_default_req_client/0)

      %{conn: conn, alice: alice, call_space: call_space, other: other, dm: dm, call: call}
    end

    defp state_space(user) do
      case MeetingState.get_for_user(user.id) do
        %{space_id: id} -> id
        nil -> nil
      end
    end

    test "a web join of the rung call while a call is held is still refused", ctx do
      tab = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(tab)

      dm_view = open_as(ctx.conn, ctx.alice, ctx.dm)
      render_hook(dm_view, "meeting_join", %{})

      refute_push_event(dm_view, "join-meeting", _)
      assert active_rows(ctx.dm, ctx.alice) == 0
      assert active_rows(ctx.call_space, ctx.alice) == 1
      assert state_space(ctx.alice) == ctx.call_space.id
    end

    test "answered on the phone: the tab's identity leaves room 1, its late leave spares call 2",
         ctx do
      tab = open_as(ctx.conn, ctx.alice, ctx.call_space)
      %{room_name: room_1} = start_call(tab)

      assert {:ok, _} = Platform.Mobile.NativeCall.join(ctx.alice, ctx.call.id)

      identity = "user:#{ctx.alice.id}"
      assert_receive {:livekit_remove, ^room_1, ^identity}, 2_000

      # The removed tab's Room reports Disconnected (no reason it can name).
      render_hook(tab, "meeting_left", %{})

      assert assigns(tab).in_meeting == false
      assert active_rows(ctx.dm, ctx.alice) == 1
      assert active_rows(ctx.call_space, ctx.alice) == 0
      assert state_space(ctx.alice) == ctx.dm.id
    end

    test "a tab that hopped chats during call 1 spares call 2 on its late leave too", ctx do
      tab = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(tab)

      # A fresh ChatLive in another chat: it never joined, its client adopts
      # call 1's Room.
      hopped = open_as(ctx.conn, ctx.alice, ctx.other)
      assert {:ok, _} = Platform.Mobile.NativeCall.join(ctx.alice, ctx.call.id)

      render_hook(hopped, "meeting_left", %{})

      assert active_rows(ctx.dm, ctx.alice) == 1
      assert state_space(ctx.alice) == ctx.dm.id
    end

    # Task 01a2bd9f, Moore's must (a): a tab opened AFTER the move-over mounts
    # with call 2 as its own call (`:mounted_call_space_id`), but its client
    # may adopt call 1's still-open Room. Its late leave names room 1, so it
    # must write nothing; a leave naming call 2's room is still call 2's.
    test "a tab opened after the move-over: a late leave naming room 1 spares call 2", ctx do
      tab = open_as(ctx.conn, ctx.alice, ctx.call_space)
      %{room_name: room_1} = start_call(tab)
      assert {:ok, _} = Platform.Mobile.NativeCall.join(ctx.alice, ctx.call.id)

      late = open_as(ctx.conn, ctx.alice, ctx.other)
      render_hook(late, "meeting_left", %{"room_name" => room_1, "cause" => "remote"})

      assert active_rows(ctx.dm, ctx.alice) == 1
      assert state_space(ctx.alice) == ctx.dm.id
    end

    test "a tab opened after the move-over: a leave naming call 2's room leaves call 2", ctx do
      tab = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(tab)
      assert {:ok, _} = Platform.Mobile.NativeCall.join(ctx.alice, ctx.call.id)

      late = open_as(ctx.conn, ctx.alice, ctx.other)

      render_hook(late, "meeting_left", %{
        "room_name" => Meetings.room_name_for_space(ctx.dm.id),
        "cause" => "self"
      })

      assert active_rows(ctx.dm, ctx.alice) == 0
      assert state_space(ctx.alice) == nil
    end

    test "Switch in the app: call 1's late leaves (native, then the page) spare call 2", ctx do
      # Call 1 is a DM call the app's web page started and handed to the
      # native call (the join-meeting payload names its meeting).
      carol = user!("Carol Diaz")

      Platform.ExternalUserFixtures.plain_member!(
        carol,
        Platform.Tenancy.get_org_by_slug!("globex")
      )

      {:ok, dm_1} = Chat.find_or_create_dm(ctx.alice.id, "user", carol.id)
      page = open_as(ctx.conn, ctx.alice, dm_1)
      %{meeting_id: call_1} = start_call(page)
      assert is_binary(call_1)
      assert {:ok, _} = Platform.Mobile.NativeCall.join(ctx.alice, call_1)

      # Switch: the join for call 2 goes out at once ...
      assert {:ok, _} = Platform.Mobile.NativeCall.join(ctx.alice, ctx.call.id)

      # ... and call 1's leave, and the page's callEnded, arrive after it.
      assert :ok = Platform.Mobile.NativeCall.leave(ctx.alice, call_1)
      render_hook(page, "meeting_left", %{})

      assert active_rows(ctx.dm, ctx.alice) == 1
      assert active_rows(dm_1, ctx.alice) == 0
      assert state_space(ctx.alice) == ctx.dm.id
    end

    test "after Switch, hanging up call 2 on the phone takes the strip off every page", ctx do
      tab = open_as(ctx.conn, ctx.alice, ctx.call_space)
      start_call(tab)
      assert {:ok, _} = Platform.Mobile.NativeCall.join(ctx.alice, ctx.call.id)

      page = open_as(ctx.conn, ctx.alice, ctx.other)
      assert has_element?(page, "#meeting-top-bar")

      assert :ok = Platform.Mobile.NativeCall.leave(ctx.alice, ctx.call.id)

      assert state_space(ctx.alice) == nil
      _ = :sys.get_state(page.pid)
      refute has_element?(page, "#meeting-top-bar")
      refute has_element?(open_as(ctx.conn, ctx.alice, ctx.other), "#meeting-top-bar")
    end
  end

  defmodule Quiet do
    @moduledoc false
    def deliver_voip_to_user(_user_id, _payload), do: :ok
    def fan_out_to_humans(_ids, _payload, _opts \\ []), do: :ok
    def fan_out_to_user(_user_id, _payload, _opts \\ []), do: :ok
  end
end
