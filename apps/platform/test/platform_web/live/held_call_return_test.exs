defmodule PlatformWeb.HeldCallReturnTest do
  @moduledoc """
  Task 01a2bd9f stage 1: coming back to Burrow during a call showed Join
  although the person was still in it.

  A fresh mount (a reload, a page the phone discarded, a server restart) has
  no server memory that THIS page held the call. The `meeting_return` island
  (assets/js/lib/meeting_return.js) tells the server, and only in two cases:

    * `call_tab_held {room_name}`: this tab's own sessionStorage marker;
    * `native_call_live {meeting_id, mic, camera}`: this page's own iOS app
      plugin reports a live call.

  Moore's must 1: opening a page never takes the call from another device or
  another tab. A native-marked call state row (the phone's call) is never
  restored from a tab, and a fresh mount with no client report joins nothing.
  Must 3: a restore enters with the last confirmed mic and never unmutes.

  Every LiveView mount here is fresh: `Phoenix.LiveViewTest` pins `_mounts`
  to 0, so no server-side reconnect restore runs.

  `async: false`: application env and the process-global call state table.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tenancy
  alias Platform.Tenancy.Org
  alias Platform.Tenancy.OrgMembership

  setup do
    original = Application.get_env(:platform, :livekit, [])

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    on_exit(fn -> Application.put_env(:platform, :livekit, original) end)

    user = member!()
    on_exit(fn -> MeetingState.broadcast_left(user.id) end)
    %{user: user, meeting: live_meeting!(Platform.TenancyFixtures.acme_org_id())}
  end

  # ── Fixtures ───────────────────────────────────────────────────────────

  defp create_user!(label) do
    n = System.unique_integer([:positive])

    %User{}
    |> User.changeset(%{
      email: "held-call-#{label}-#{n}@example.com",
      name: "HeldCall #{label} #{n}",
      oidc_sub: "oidc-held-call-#{label}-#{n}"
    })
    |> Repo.insert!()
  end

  defp member! do
    user = create_user!("member")

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  defp live_meeting!(org_id) do
    n = System.unique_integer([:positive])
    {:ok, project} = Tasks.create_project(%{name: "Held Call #{n}", org_id: org_id})

    {:ok, meeting} =
      Meetings.create_meeting(%{
        project_id: project.id,
        name: "Held Call Meeting #{n}",
        slug: "held-call-#{n}"
      })

    {:ok, live} = Meetings.start_meeting(meeting)
    live
  end

  # The person is in the call: their active participant row.
  defp in_call!(user, meeting) do
    {:ok, _} = Meetings.join_for_user(meeting.chat_space_id, user.id, user.name)
    :ok
  end

  # The per-user call state a web join writes, with its committed mic.
  defp web_row!(user, meeting, mic \\ true) do
    MeetingState.broadcast_joined(user.id, meeting.chat_space_id, "Call", nil, meeting.slug)
    MeetingState.broadcast_media_state(user.id, %{mic_enabled: mic, camera_enabled: false})
  end

  # The row the iOS app's native join writes (device A's call).
  defp native_row!(user, meeting) do
    MeetingState.broadcast_joined(
      user.id,
      meeting.chat_space_id,
      "Call",
      nil,
      meeting.slug,
      :meeting,
      native: true
    )
  end

  defp room_name(meeting), do: Meetings.room_name_for_space(meeting.chat_space_id)

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  defp meeting_page(conn, user, meeting) do
    {:ok, view, _html} = conn |> login(user) |> live("/meetings/#{meeting.slug}")
    view
  end

  defp chat_page(conn, user, meeting) do
    space = Chat.get_space(meeting.chat_space_id)
    {:ok, view, _html} = conn |> login(user) |> live("/chat/#{Chat.space_path_segment(space)}")
    view
  end

  defp has?(view, selector) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> Enum.any?()
  end

  defp in_meeting?(view), do: :sys.get_state(view.pid).socket.assigns[:in_meeting] == true
  defp mic?(view), do: :sys.get_state(view.pid).socket.assigns[:mic_enabled]

  defp tab_held(view, meeting),
    do: render_hook(view, "call_tab_held", %{"room_name" => room_name(meeting)})

  defp native_live(view, meeting_id, mic \\ false),
    do:
      render_hook(view, "native_call_live", %{
        "meeting_id" => meeting_id,
        "mic" => mic,
        "camera" => false
      })

  # ── The meeting page ───────────────────────────────────────────────────

  describe "meeting page: native_call_live" do
    test "with this meeting's id restores the call", %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      view = meeting_page(conn, user, meeting)
      # An open participant row with no call state (as after a server
      # restart) is a held call: "Checking call status", never Join (task
      # 01a2bd9f stage 4, F1).
      assert has?(view, "[data-role=meeting-call-status]")
      refute has?(view, "[data-role=meeting-join]")

      native_live(view, meeting.id)

      assert in_meeting?(view)
      assert has?(view, "[data-role=meeting-leave]")
      refute has?(view, "[data-role=meeting-join]")
      assert_push_event(view, "join-meeting", %{meeting_id: meeting_id})
      assert meeting_id == meeting.id
    end

    test "another meeting's id changes nothing", %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      other = live_meeting!(Platform.TenancyFixtures.acme_org_id())
      view = meeting_page(conn, user, meeting)

      native_live(view, other.id)

      refute in_meeting?(view)
      refute_push_event(view, "join-meeting", %{})
      assert has?(view, "[data-role=meeting-call-status]")
    end

    test "an ended meeting changes nothing", %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      {:ok, _} = Meetings.end_meeting(meeting)
      view = meeting_page(conn, user, meeting)

      native_live(view, meeting.id)

      refute in_meeting?(view)
      assert Repo.get!(Meetings.Meeting, meeting.id).status == "ended"
    end

    test "a user the join gate refuses changes nothing", %{conn: conn, meeting: _} do
      org =
        %Org{}
        |> Org.changeset(%{
          name: "Held Tenant",
          slug: "held_tenant_#{System.unique_integer([:positive])}",
          parent_org_id: Tenancy.get_org_by_slug!("acme").id
        })
        |> Repo.insert!()

      ext = create_user!("ext")
      {:ok, _} = Tenancy.mark_membership_external(%{user_id: ext.id, org_id: org.id})
      meeting = live_meeting!(org.id)
      {:ok, invite} = Meetings.invite_external_user(meeting, ext.email)
      in_call!(ext, meeting)

      # An external member reaches the page on the meet host.
      original_meet = Application.get_env(:platform, :meet_host)
      Application.put_env(:platform, :meet_host, "meet.example.com")

      on_exit(fn ->
        if original_meet,
          do: Application.put_env(:platform, :meet_host, original_meet),
          else: Application.delete_env(:platform, :meet_host)
      end)

      view = meeting_page(%{conn | host: "meet.example.com"}, ext, meeting)
      {:ok, _} = Meetings.revoke_invite(invite)

      native_live(view, meeting.id)

      refute in_meeting?(view)
      MeetingState.broadcast_left(ext.id)
    end

    test "restores with the plugin's muted mic, never the first-join default",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      view = meeting_page(conn, user, meeting)
      assert mic?(view) == true

      native_live(view, meeting.id, false)

      assert in_meeting?(view)
      assert mic?(view) == false
      assert_push_event(view, "join-meeting", %{mic_enabled: false})
    end
  end

  describe "meeting page: two devices, two tabs (Moore's must 1)" do
    test "device B (no plugin, no marker) with the call on device A: no join, Join shown",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      native_row!(user, meeting)

      view = meeting_page(conn, user, meeting)

      refute in_meeting?(view)
      # Stage 2: while the call is held, the page says it is checking (and
      # never Join, which says you are out); after 15 s, Rejoin or Close.
      assert has?(view, "[data-role=meeting-call-status]")
      refute has?(view, "[data-role=meeting-join]")
      # Even a marker cannot take the phone's call.
      tab_held(view, meeting)
      refute in_meeting?(view)
    end

    # Stage 3 (Moore's item 1): a reconnect restores only on the tab's own
    # report. The reconnect mount used to restore on the server's rows
    # alone; now only the island's `call_tab_held` after `reconnected()` does.
    test "two tabs reconnect: only the one with the marker restores",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting, false)

      marked = meeting_page(conn, user, meeting)
      other = meeting_page(conn, user, meeting)

      # What the island sends after its `reconnected()`, from the marked tab.
      tab_held(marked, meeting)
      render(other)

      assert in_meeting?(marked)
      assert_push_event(marked, "join-meeting", %{mic_enabled: false})
      refute in_meeting?(other)
      refute_push_event(other, "join-meeting", %{})
    end

    test "a reconnected tab with the marker never takes a native-only row",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      native_row!(user, meeting)

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting)

      refute in_meeting?(view)
      refute_push_event(view, "join-meeting", %{})
      assert MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end

    test "a plugin restore keeps the phone's native mark on the call state row",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      native_row!(user, meeting)

      view = meeting_page(conn, user, meeting)
      native_live(view, meeting.id)

      assert in_meeting?(view)
      assert MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end

    test "a plugin restore of a web row leaves it web",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting)

      view = meeting_page(conn, user, meeting)
      native_live(view, meeting.id)

      assert in_meeting?(view)
      refute MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end

    test "a second tab without the marker does not auto-join",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting)

      view = meeting_page(conn, user, meeting)
      render(view)

      refute in_meeting?(view)
      assert has?(view, "[data-role=meeting-call-status]")
      refute has?(view, "[data-role=meeting-join]")
    end

    # "Reloaded" with the server still holding the call: a page the phone
    # discarded, or a reload back before LiveKit's leave (see "a reload,
    # with the webhooks" for the usual order, which lands on Join).
    test "the same tab reloaded with the marker restores, still muted",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting, false)

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting)

      assert in_meeting?(view)
      assert has?(view, "[data-role=meeting-leave]")
      refute has?(view, "[data-role=meeting-join]")
      assert mic?(view) == false
      assert_push_event(view, "join-meeting", %{mic_enabled: false})
    end

    test "a marker for another space's room restores nothing",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting)
      other = live_meeting!(Platform.TenancyFixtures.acme_org_id())

      view = meeting_page(conn, user, meeting)
      tab_held(view, other)

      refute in_meeting?(view)
    end
  end

  # ── A reload, with the LiveKit webhooks (stage 3, Moore's CHECK) ───────
  #
  # A reload's `pagehide` disconnects the page's Room (meeting_client.js
  # `_onPageHide`), so LiveKit reports the person gone, and stage 2's must
  # (b) clears their call state when that leave closes their only open row.
  # Which arrives first decides the reload:

  describe "a reload, with the webhooks" do
    defp leave_webhook(conn, meeting, user) do
      room = Meetings.get_active_room(meeting.chat_space_id)

      post(conn, "/api/webhooks/livekit", %{
        "event" => "participant_left",
        "room" => %{"name" => room.livekit_room_name},
        "participant" => %{"identity" => "user:#{user.id}", "name" => user.name}
      })
    end

    test "LiveKit's leave first (the usual order): the reloaded tab gets Join, not a restore",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting, false)

      assert %{"status" => "ok"} = json_response(leave_webhook(conn, meeting, user), 200)
      assert MeetingState.get_for_user(user.id) == nil

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting)

      refute in_meeting?(view)
      assert has?(view, "[data-role=meeting-join]")
      refute has?(view, "[data-role=meeting-call-status]")
    end

    test "the reloaded page first: its marker restores the call",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting, false)

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting)

      assert in_meeting?(view)
    end
  end

  # ── The chat page (fresh mount) ────────────────────────────────────────

  describe "chat fresh mount" do
    test "restores with this tab's marker", %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting, false)

      view = chat_page(conn, user, meeting)
      refute in_meeting?(view)

      tab_held(view, meeting)

      assert in_meeting?(view)
      assert mic?(view) == false
      assert_push_event(view, "join-meeting", %{mic_enabled: false})
    end

    test "restores on a live plugin report, keeping the plugin's muted mic",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      native_row!(user, meeting)

      view = chat_page(conn, user, meeting)
      refute in_meeting?(view)
      assert mic?(view) == true

      native_live(view, meeting.id, false)

      assert in_meeting?(view)
      assert mic?(view) == false
      assert_push_event(view, "join-meeting", %{mic_enabled: false})
    end

    test "does not restore for a native-only row (device B: no plugin)",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      native_row!(user, meeting)

      view = chat_page(conn, user, meeting)
      tab_held(view, meeting)

      refute in_meeting?(view)
    end

    test "a second tab without the marker does not auto-join",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting)

      view = chat_page(conn, user, meeting)
      render(view)

      refute in_meeting?(view)
    end

    # No call state row with the participant row still open is a server
    # restart (Moore's round 2 must 1): the row answers who holds the call.
    # This row recorded no holder, so it counts as the phone's: the tab's
    # marker does not restore it, the page's own plugin does.
    test "no call state row: the marker does not restore an unrecorded holder, the plugin does",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)

      view = chat_page(conn, user, meeting)
      tab_held(view, meeting)
      refute in_meeting?(view)

      native_live(view, meeting.id)
      assert in_meeting?(view)
    end

    test "a plugin report for another meeting restores nothing",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      native_row!(user, meeting)
      other = live_meeting!(Platform.TenancyFixtures.acme_org_id())

      view = chat_page(conn, user, meeting)
      native_live(view, other.id)

      refute in_meeting?(view)
    end

    test "two tabs reconnect: only the one with the marker restores",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      web_row!(user, meeting, false)

      marked = chat_page(conn, user, meeting)
      other = chat_page(conn, user, meeting)
      tab_held(marked, meeting)
      render(other)

      assert in_meeting?(marked)
      refute in_meeting?(other)
    end

    test "a plugin restore keeps the phone's native mark on the call state row",
         %{conn: conn, user: user, meeting: meeting} do
      in_call!(user, meeting)
      native_row!(user, meeting)

      view = chat_page(conn, user, meeting)
      native_live(view, meeting.id)

      assert in_meeting?(view)
      assert MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end
  end
end
