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
end
