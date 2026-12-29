defmodule PlatformWeb.MeetingLiveReturnStatusTest do
  @moduledoc """
  Task 01a2bd9f stage 2: the phone meeting screen's call status line
  (`PlatformWeb.MeetingLive.CallStatus`, design canvas 01a2bda0 `direction`).

  Coming back to Burrow mid-call showed Join, which says you are out. The
  page now says what it knows: "Checking call status" while a held call is
  restored (capped at 15 s, then Rejoin or Close), "In call · Mic on/off"
  once in, "Microphone status unavailable" when the mic is not confirmed,
  "Call disconnected" only for a CONFIRMED drop, and "Rejoin unavailable"
  with Close when rejoining cannot be offered. A rejoin never unmutes.

  `async: false`: application env and the process-global call state table.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Meetings
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.MeetingLive.CallStatus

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
    %{user: user, meeting: live_meeting!()}
  end

  # ── Fixtures ───────────────────────────────────────────────────────────

  defp member! do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "return-status-#{n}@example.com",
        name: "ReturnStatus #{n}",
        oidc_sub: "oidc-return-status-#{n}"
      })
      |> Repo.insert!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  defp live_meeting! do
    n = System.unique_integer([:positive])

    {:ok, project} =
      Tasks.create_project(%{
        name: "Return Status #{n}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    {:ok, meeting} =
      Meetings.create_meeting(%{
        project_id: project.id,
        name: "Return Status Meeting #{n}",
        slug: "return-status-#{n}"
      })

    {:ok, live} = Meetings.start_meeting(meeting)
    live
  end

  # The person is in the call (participant row) and the web join's state
  # row, with its committed mic.
  defp held_web!(user, meeting, mic \\ true) do
    {:ok, _} = Meetings.join_for_user(meeting.chat_space_id, user.id, user.name)
    MeetingState.broadcast_joined(user.id, meeting.chat_space_id, "Call", nil, meeting.slug)
    MeetingState.broadcast_media_state(user.id, %{mic_enabled: mic, camera_enabled: false})
  end

  defp held_native!(user, meeting) do
    {:ok, _} = Meetings.join_for_user(meeting.chat_space_id, user.id, user.name)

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

  defp meeting_page(conn, user, meeting) do
    {:ok, view, _html} =
      conn
      |> init_test_session(current_user_id: user.id)
      |> live("/meetings/#{meeting.slug}")

    view
  end

  defp tab_held(view, meeting),
    do:
      render_hook(view, "call_tab_held", %{
        "room_name" => Meetings.room_name_for_space(meeting.chat_space_id)
      })

  # The iOS app's own page: the plugin reports the live call, then the call
  # client reports it attached with its capabilities and confirmed media.
  defp native_in_call(view, meeting, mic) do
    render_hook(view, "native_call_live", %{
      "meeting_id" => meeting.id,
      "mic" => mic,
      "camera" => false
    })

    render_hook(view, "native_call_attached", %{
      "capabilities" => %{"mic" => true},
      "mic" => mic,
      "camera" => false
    })
  end

  defp doc(view), do: view |> render() |> LazyHTML.from_document()

  defp has?(view, selector), do: view |> doc() |> LazyHTML.query(selector) |> Enum.any?()

  defp text(view, selector) do
    view
    |> doc()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp attr(view, selector, name) do
    view |> doc() |> LazyHTML.query(selector) |> LazyHTML.attribute(name) |> List.first()
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # ── N3: checking, never "out" ──────────────────────────────────────────

  describe "a held call before the page restores it" do
    test "reads Checking call status, with no Join", %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)

      assert text(view, "[data-role=meeting-call-status]") == "Checking call status"
      refute has?(view, "[data-role=meeting-join]")
    end

    test "the phone's native row reads the same on device B (no plugin)",
         %{conn: conn, user: user, meeting: m} do
      held_native!(user, m)
      view = meeting_page(conn, user, m)

      assert text(view, "[data-role=meeting-call-status]") == "Checking call status"
      refute has?(view, "[data-role=meeting-join]")
      refute assigns(view)[:in_meeting]
    end

    test "a viewer who holds no call sees Join and no status",
         %{conn: conn, user: user, meeting: m} do
      view = meeting_page(conn, user, m)

      assert has?(view, "[data-role=meeting-join]")
      refute has?(view, "[data-role=meeting-call-status]")
    end

    test "a call state row with no live participant row is not held",
         %{conn: conn, user: user, meeting: m} do
      MeetingState.broadcast_joined(user.id, m.chat_space_id, "Call", nil, m.slug)
      view = meeting_page(conn, user, m)

      assert has?(view, "[data-role=meeting-join]")
      refute has?(view, "[data-role=meeting-call-status]")
    end
  end

  describe "Moore's 15 s cap" do
    test "the cap is armed at 15 s on mount", %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)

      assert CallStatus.cap_ms() == 15_000
      left = :erlang.read_timer(assigns(view).call_status_timer)
      assert is_integer(left) and left > 14_000 and left <= 15_000
    end

    test "unresolved after the cap, Checking becomes Rejoin or Close",
         %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)

      send(view.pid, :call_status_cap)

      refute text(view, "[data-role=meeting-call-status-row]") =~ "Checking call status"
      assert has?(view, "[data-role=meeting-rejoin]")
      assert text(view, "[data-role=meeting-rejoin]") == "Rejoin meeting"
      assert text(view, "[data-role=meeting-call-status-close]") == "Close"
      refute has?(view, "[data-role=meeting-call-dropped]")

      view |> element("[data-role=meeting-call-status-close]") |> render_click()
      refute has?(view, "[data-role=meeting-call-status-row]")
      assert has?(view, "[data-role=meeting-join]")
    end

    test "the cap is moot once the restore resolved", %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)
      tab_held(view, m)
      send(view.pid, :call_status_cap)

      assert text(view, "[data-role=meeting-call-status]") == "In call · Mic on"
      refute has?(view, "[data-role=meeting-rejoin]")
    end

    # Stage 3 (Moore's item 3): a page that knows at once it can never
    # restore (the island's `call_not_held`: no marker, no plugin) does not
    # wait out the cap. The 15 s stays the limit only when no report comes.
    test "in the call on the phone, the computer's page offers Rejoin at once",
         %{conn: conn, user: user, meeting: m} do
      held_native!(user, m)
      view = meeting_page(conn, user, m)
      timer = assigns(view).call_status_timer
      assert is_reference(timer)

      render_hook(view, "call_not_held", %{})

      assert has?(view, "[data-role=meeting-rejoin]")
      refute text(view, "[data-role=meeting-call-status-row]") =~ "Checking call status"
      assert assigns(view).call_status_timer == nil
      assert :erlang.read_timer(timer) == false
      refute assigns(view)[:in_meeting]
    end

    test "a second tab with no marker gets Rejoin at once too",
         %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)

      render_hook(view, "call_not_held", %{})

      assert has?(view, "[data-role=meeting-rejoin]")
    end

    test "the report changes nothing once the call is restored, or when nothing is held",
         %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)
      tab_held(view, m)
      render_hook(view, "call_not_held", %{})

      assert text(view, "[data-role=meeting-call-status]") == "In call · Mic on"
      refute has?(view, "[data-role=meeting-rejoin]")

      other = meeting_page(conn, member!(), m)
      render_hook(other, "call_not_held", %{})
      assert has?(other, "[data-role=meeting-join]")
      refute has?(other, "[data-role=meeting-call-status-row]")
    end

    test "the meeting ended before the cap: Rejoin unavailable, with Close",
         %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)
      {:ok, _} = Meetings.end_meeting(m)

      send(view.pid, :call_status_cap)

      assert text(view, "[data-role=meeting-rejoin-unavailable]") =~ "Rejoin unavailable"

      assert has?(
               view,
               "[data-role=meeting-rejoin-unavailable] [data-role=meeting-call-status-close]"
             )

      refute has?(view, "[data-role=meeting-rejoin]")
    end
  end

  # ── N1/N2/N4: in the call ──────────────────────────────────────────────

  describe "in the call" do
    test "after the restore it reads In call · Mic on", %{conn: conn, user: user, meeting: m} do
      held_web!(user, m, true)
      view = meeting_page(conn, user, m)
      tab_held(view, m)

      assert assigns(view).in_meeting
      assert text(view, "[data-role=meeting-call-status]") == "In call · Mic on"
      refute has?(view, "[data-role=meeting-join]")
      # N5: the control names the confirmed state; the accessible name stays.
      assert text(view, "[data-role=meeting-mic] .call-control-label-word[data-shown=true]") ==
               "Mic on"

      assert attr(view, "[data-role=meeting-mic]", "aria-label") == "Mute microphone"
    end

    test "native_media_state with mic false reads Mic off", %{conn: conn, user: user, meeting: m} do
      held_native!(user, m)
      view = meeting_page(conn, user, m)
      native_in_call(view, m, true)
      assert text(view, "[data-role=meeting-call-status]") == "In call · Mic on"

      render_hook(view, "native_media_state", %{"mic" => false, "camera" => false})

      assert text(view, "[data-role=meeting-call-status]") == "In call · Mic off"
      assert attr(view, "[data-role=meeting-mic]", "aria-label") == "Unmute microphone"
    end

    test "a null mic reads Microphone status unavailable, never off",
         %{conn: conn, user: user, meeting: m} do
      held_native!(user, m)
      view = meeting_page(conn, user, m)
      native_in_call(view, m, true)

      render_hook(view, "native_media_state", %{"mic" => nil, "camera" => false})

      status = text(view, "[data-role=meeting-call-status]")
      assert status == "In call · Microphone status unavailable"
      refute status =~ "Mic off"
      assert attr(view, "[data-role=meeting-mic]", "data-on") == "unknown"
      assert attr(view, "[data-role=meeting-mic]", "disabled") != nil

      assert attr(view, "[data-role=meeting-mic]", "aria-label") ==
               "Microphone status unavailable"

      assert text(view, "[data-role=meeting-device-status]") =~ "Check the call on your phone"

      # A later confirmation heals it.
      render_hook(view, "native_media_state", %{"mic" => false, "camera" => false})
      assert text(view, "[data-role=meeting-call-status]") == "In call · Mic off"
    end

    test "a plugin restore that reports no mic is unknown until confirmed",
         %{conn: conn, user: user, meeting: m} do
      held_native!(user, m)
      view = meeting_page(conn, user, m)

      render_hook(view, "native_call_live", %{
        "meeting_id" => m.id,
        "mic" => nil,
        "camera" => nil
      })

      assert text(view, "[data-role=meeting-call-status]") ==
               "In call · Microphone status unavailable"

      assert text(view, "[data-role=meeting-device-status]") =~ "Camera status unavailable"
    end

    test "the browser watcher's unknown and lost never say out",
         %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)
      tab_held(view, m)

      render_hook(view, "meeting_call_conn", %{"state" => "unknown"})
      assert text(view, "[data-role=meeting-call-status]") == "Checking call status"

      render_hook(view, "meeting_call_conn", %{"state" => "lost"})
      assert text(view, "[data-role=meeting-call-status]") == "Call connection interrupted"
      refute has?(view, "[data-role=meeting-call-dropped]")

      render_hook(view, "meeting_call_conn", %{"state" => "connected"})
      assert text(view, "[data-role=meeting-call-status]") == "In call · Mic on"
    end
  end

  # ── N6/N7: a confirmed drop, a Leave, no rejoin ────────────────────────

  describe "a confirmed drop" do
    test "shows Call disconnected and Rejoin meeting", %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)
      tab_held(view, m)

      render_hook(view, "meeting_left", %{"cause" => "remote"})

      refute assigns(view).in_meeting
      assert text(view, "[data-role=meeting-call-dropped]") == "Call disconnected"
      assert text(view, "[data-role=meeting-call-recovery]") =~ "You are no longer in this call."
      assert text(view, "[data-role=meeting-rejoin]") == "Rejoin meeting"
      refute has?(view, "[data-role=meeting-join]")
      # Not a leave: the "You left the call" recap would cover this and lie.
      refute has?(view, "[data-role=call-recap]")
    end

    test "an explicit Leave does not show it", %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)
      tab_held(view, m)

      view
      |> element("[data-role=meeting-stage-controls] [data-role=meeting-leave]")
      |> render_click()

      # The Room's Disconnected follows the Leave.
      render_hook(view, "meeting_left", %{"cause" => "remote"})

      refute has?(view, "[data-role=meeting-call-dropped]")
      refute has?(view, "[data-role=meeting-call-status-row]")
      # A Leave keeps its recap.
      assert has?(view, "[data-role=call-recap]")
    end

    test "a leave the page made itself, or one with no cause, is not a drop",
         %{conn: conn, user: user, meeting: m} do
      for params <- [%{"cause" => "self"}, %{}, %{"cause" => "replaced"}] do
        held_web!(user, m)
        view = meeting_page(conn, user, m)
        tab_held(view, m)

        render_hook(view, "meeting_left", params)

        refute has?(view, "[data-role=meeting-call-dropped]"), inspect(params)
        refute has?(view, "[data-role=meeting-rejoin]"), inspect(params)
      end
    end

    test "duplicate_identity is never a drop, and keeps the participant row",
         %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)
      tab_held(view, m)

      render_hook(view, "meeting_left", %{"cause" => "remote", "reason" => "duplicate_identity"})

      refute has?(view, "[data-role=meeting-call-dropped]")

      assert Meetings.active_participant_for_user_in_space(m.chat_space_id, user.id)
    end

    test "with the call off: Rejoin unavailable, with Close", %{
      conn: conn,
      user: user,
      meeting: m
    } do
      held_web!(user, m)
      view = meeting_page(conn, user, m)
      tab_held(view, m)
      m |> Ecto.Changeset.change(call_enabled: false) |> Repo.update!()

      render_hook(view, "meeting_left", %{"cause" => "remote"})

      assert text(view, "[data-role=meeting-rejoin-unavailable]") =~ "Rejoin unavailable"
      refute has?(view, "[data-role=meeting-rejoin]")

      view
      |> element("[data-role=meeting-rejoin-unavailable] [data-role=meeting-call-status-close]")
      |> render_click()

      refute has?(view, "[data-role=meeting-call-status-row]")
    end

    test "with the meeting ended: Rejoin unavailable", %{conn: conn, user: user, meeting: m} do
      held_web!(user, m)
      view = meeting_page(conn, user, m)
      tab_held(view, m)
      m |> Ecto.Changeset.change(status: "ended") |> Repo.update!()

      render_hook(view, "meeting_left", %{"cause" => "remote"})

      assert text(view, "[data-role=meeting-rejoin-unavailable]") =~ "Rejoin unavailable"
      refute has?(view, "[data-role=meeting-rejoin]")
    end
  end

  describe "rejoin never unmutes (Moore's must 3)" do
    test "an unknown mic rejoins off", %{conn: conn, user: user, meeting: m} do
      held_native!(user, m)
      view = meeting_page(conn, user, m)
      native_in_call(view, m, true)
      render_hook(view, "native_media_state", %{"mic" => nil, "camera" => false})

      render_hook(view, "meeting_left", %{"cause" => "remote"})

      assert attr(view, "[data-role=meeting-rejoin-mic]", "data-on") == "false"
      assert text(view, "[data-role=meeting-rejoin-mic]") == "Mic off"

      view |> element("[data-role=meeting-rejoin]") |> render_click()
      assert assigns(view).in_meeting
      assert_push_event(view, "join-meeting", %{mic_enabled: false})
    end

    test "a confirmed-off mic rejoins off", %{conn: conn, user: user, meeting: m} do
      held_web!(user, m, false)
      view = meeting_page(conn, user, m)
      tab_held(view, m)
      render_hook(view, "meeting_left", %{"cause" => "remote"})

      assert attr(view, "[data-role=meeting-rejoin-mic]", "data-on") == "false"
      view |> element("[data-role=meeting-rejoin]") |> render_click()
      assert_push_event(view, "join-meeting", %{mic_enabled: false})
    end

    test "a confirmed-on mic is shown on, and can be turned off before rejoining",
         %{conn: conn, user: user, meeting: m} do
      held_web!(user, m, true)
      view = meeting_page(conn, user, m)
      tab_held(view, m)
      render_hook(view, "meeting_left", %{"cause" => "remote"})

      assert attr(view, "[data-role=meeting-rejoin-mic]", "data-on") == "true"
      view |> element("[data-role=meeting-rejoin-mic]") |> render_click()
      assert attr(view, "[data-role=meeting-rejoin-mic]", "data-on") == "false"

      view |> element("[data-role=meeting-rejoin]") |> render_click()
      assert_push_event(view, "join-meeting", %{mic_enabled: false})
    end

    test "the cap's Rejoin uses the call's committed mic, off when muted",
         %{conn: conn, user: user, meeting: m} do
      held_web!(user, m, false)
      view = meeting_page(conn, user, m)
      send(view.pid, :call_status_cap)

      assert attr(view, "[data-role=meeting-rejoin-mic]", "data-on") == "false"
      view |> element("[data-role=meeting-rejoin]") |> render_click()
      assert assigns(view).in_meeting
      assert_push_event(view, "join-meeting", %{mic_enabled: false})
    end
  end
end
