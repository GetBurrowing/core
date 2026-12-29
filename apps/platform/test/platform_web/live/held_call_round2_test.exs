defmodule PlatformWeb.HeldCallRound2Test do
  @moduledoc """
  Task 01a2bd9f, Moore's round 2 must-fixes (found by reading the code).

    * Must 1: after a server restart the per-user call state is gone (it
      lives in memory) and LiveKit sends no new `participant_joined`, so
      every restore that read only the call state refused a call the person
      was still in: the meeting page ended at Rejoin, chat lost its call
      controls with the mic live, the phone's plugin was refused in chat, and
      a plugin restore on the meeting page recorded the phone's call as web.
      One function now says who holds the call (`Meetings.call_holder/2`):
      the call state, or with none the open participant row's recorded
      holder. A tab still never takes the phone's call.
    * Must 2: a marker a reload left behind took the call the person later
      joined on another computer. A page without its own Room
      (`has_room: false`) is refused for good: it keeps no report, and the
      reply (`held: false`) tells the island to clear its marker
      (assets/test/meeting_return.test.js).
    * Survivors #1-#3 of the holder fix: the holder lookup's order, the
      "not in the call" check before keeping a report, and a join clearing a
      kept report.

  A "server restart" here deletes the call state row from the ETS table
  directly: no `:meeting_left` broadcast, exactly as a restart sends none.

  `async: false`: application env and the process-global call state table.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Mobile.NativeCall
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tenancy.OrgMembership

  @hook "/api/webhooks/livekit"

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
    Process.flag(:trap_exit, true)
    %{user: user, meeting: live_meeting!()}
  end

  defp member! do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "held-r2-#{n}@example.com",
        name: "HeldR2 #{n}",
        oidc_sub: "oidc-held-r2-#{n}"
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
        name: "Held R2 #{n}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    {:ok, meeting} =
      Meetings.create_meeting(%{
        project_id: project.id,
        name: "Held R2 #{n}",
        slug: "held-r2-#{n}"
      })

    {:ok, live} = Meetings.start_meeting(meeting)
    live
  end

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

  defp in_meeting?(view), do: :sys.get_state(view.pid).socket.assigns[:in_meeting] == true
  defp kept_report(view), do: :sys.get_state(view.pid).socket.assigns[:held_tab_report]

  defp room_name(meeting), do: Meetings.room_name_for_space(meeting.chat_space_id)

  defp tab_held(view, meeting, has_room),
    do:
      render_hook(view, "call_tab_held", %{
        "room_name" => room_name(meeting),
        "has_room" => has_room
      })

  defp native_live(view, meeting),
    do:
      render_hook(view, "native_call_live", %{
        "meeting_id" => meeting.id,
        "mic" => false,
        "camera" => false
      })

  defp restart_wipes_call_state!(user) do
    :ets.delete(:meeting_user_state, user.id)
    assert MeetingState.get_for_user(user.id) == nil
  end

  defp webhook(event, meeting, user, sid) do
    room = Meetings.get_active_room(meeting.chat_space_id)

    conn =
      post(build_conn(), @hook, %{
        "event" => event,
        "room" => %{"name" => room.livekit_room_name},
        "participant" => %{"identity" => "user:#{user.id}", "name" => user.name, "sid" => sid}
      })

    assert %{"status" => _} = json_response(conn, 200)
  end

  # A computer tab joins on the web (the holder `web` is recorded).
  defp web_join!(conn, user, meeting) do
    view = meeting_page(conn, user, meeting)
    render_hook(view, "join_meeting", %{})
    assert in_meeting?(view)
    view
  end

  describe "must 1: a server restart wipes the call state, the row stays open" do
    test "a computer tab still connected restores on the meeting page",
         %{conn: conn, user: user, meeting: meeting} do
      joined = web_join!(conn, user, meeting)
      GenServer.stop(joined.pid, :normal)
      restart_wipes_call_state!(user)

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting, true)

      assert in_meeting?(view)
      assert_push_event(view, "join-meeting", %{})
      refute MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end

    # 7004 step 5 in the browser: the restore entered "Mic off" while the
    # tab's Room was publishing the mic. The tab now reports its Room's mic.
    for page <- [:meeting, :chat] do
      test "the restore enters with the tab's Room's own mic and camera (#{page} page)",
           %{conn: conn, user: user, meeting: meeting} do
        joined = web_join!(conn, user, meeting)
        GenServer.stop(joined.pid, :normal)
        restart_wipes_call_state!(user)

        view =
          if unquote(page) == :meeting,
            do: meeting_page(conn, user, meeting),
            else: chat_page(conn, user, meeting)

        render_hook(view, "call_tab_held", %{
          "room_name" => room_name(meeting),
          "has_room" => true,
          "mic" => true,
          "camera" => false
        })

        assert in_meeting?(view)
        assert :sys.get_state(view.pid).socket.assigns.mic_enabled == true
        assert_push_event(view, "join-meeting", %{mic_enabled: true, camera_enabled: false})
      end
    end

    test "a computer tab still connected restores in chat",
         %{conn: conn, user: user, meeting: meeting} do
      joined = web_join!(conn, user, meeting)
      GenServer.stop(joined.pid, :normal)
      restart_wipes_call_state!(user)

      view = chat_page(conn, user, meeting)
      tab_held(view, meeting, true)

      assert in_meeting?(view)
      assert_push_event(view, "join-meeting", %{})
    end

    test "the phone's plugin restores in chat, and the call stays the phone's",
         %{conn: conn, user: user, meeting: meeting} do
      assert {:ok, _} = NativeCall.join(user, meeting.id)
      restart_wipes_call_state!(user)

      view = chat_page(conn, user, meeting)
      native_live(view, meeting)

      assert in_meeting?(view)
      assert MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end

    test "a plugin restore on the meeting page records the phone's call as native",
         %{conn: conn, user: user, meeting: meeting} do
      assert {:ok, _} = NativeCall.join(user, meeting.id)
      restart_wipes_call_state!(user)

      view = meeting_page(conn, user, meeting)
      native_live(view, meeting)

      assert in_meeting?(view)
      assert MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end

    test "no tab takes the phone's call, on the meeting page or in chat",
         %{conn: conn, user: user, meeting: meeting} do
      assert {:ok, _} = NativeCall.join(user, meeting.id)
      restart_wipes_call_state!(user)

      for view <- [meeting_page(conn, user, meeting), chat_page(conn, user, meeting)] do
        tab_held(view, meeting, true)
        refute in_meeting?(view)
        refute_push_event(view, "join-meeting", %{})
      end
    end

    test "an open row with no recorded holder (written before holders were) is not a tab's to take",
         %{conn: conn, user: user, meeting: meeting} do
      # The webhook's upsert alone records no holder.
      {:ok, room} = Meetings.ensure_room(meeting.chat_space_id)
      {:ok, _} = Meetings.activate_room(room)

      {:ok, _} =
        Meetings.upsert_live_participant(room, %{
          identity: "user:#{user.id}",
          name: user.name,
          sid: "PA_old"
        })

      assert Meetings.call_holder(meeting.chat_space_id, user.id) == :native

      {:ok, _} =
        Platform.Meetings.Membership.ensure_chat_space_participant(
          meeting.chat_space_id,
          user.id,
          user.name
        )

      view = chat_page(conn, user, meeting)
      tab_held(view, meeting, true)
      refute in_meeting?(view)
    end

    test "a call state naming another space is that call's: the open row here is not restored",
         %{conn: conn, user: user, meeting: meeting} do
      joined = web_join!(conn, user, meeting)
      GenServer.stop(joined.pid, :normal)
      other = live_meeting!()
      MeetingState.broadcast_joined(user.id, other.chat_space_id, "Other", nil, other.slug)

      assert Meetings.call_holder(meeting.chat_space_id, user.id) == nil
      view = chat_page(conn, user, meeting)
      tab_held(view, meeting, true)
      refute in_meeting?(view)
    end

    test "after a reconnect restored the state on a webhook row (no holder on it), a restart still restores the tab",
         %{conn: conn, user: user, meeting: meeting} do
      joined = web_join!(conn, user, meeting)
      webhook("participant_joined", meeting, user, "PA_1")
      webhook("participant_left", meeting, user, "PA_1")
      webhook("participant_joined", meeting, user, "PA_2")
      GenServer.stop(joined.pid, :normal)
      restart_wipes_call_state!(user)

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting, true)

      assert in_meeting?(view)
    end
  end

  # Moore's round 2 follow-up: `call_holder/2` reads closed rows for the
  # holder, so every restore must still require an OPEN participant row. A
  # person who left on purpose (their last row closed by Leave), with the
  # call state wiped by a restart, is never brought back by a tab's report
  # or by the plugin's.
  describe "left on purpose, then a restart: nothing restores" do
    defp left_on_purpose!(conn, user, meeting, how) do
      case how do
        :web ->
          view = web_join!(conn, user, meeting)
          render_hook(view, "meeting_leave", %{})
          refute in_meeting?(view)
          GenServer.stop(view.pid, :normal)

        :native ->
          assert {:ok, _} = NativeCall.join(user, meeting.id)
          assert :ok = NativeCall.leave(user, meeting.id)
      end

      assert Meetings.active_participant_for_user_in_space(meeting.chat_space_id, user.id) == nil
      restart_wipes_call_state!(user)
    end

    for how <- [:web, :native], page <- [:meeting, :chat] do
      test "(a) after a #{how} Leave, the tab's report with has_room: true does not join (#{page} page)",
           %{conn: conn, user: user, meeting: meeting} do
        left_on_purpose!(conn, user, meeting, unquote(how))
        view = open_page(unquote(page), conn, user, meeting)

        tab_held(view, meeting, true)

        refute in_meeting?(view)
        refute_push_event(view, "join-meeting", %{})
      end

      test "(b) after a #{how} Leave, the plugin's native_call_live does not join (#{page} page)",
           %{conn: conn, user: user, meeting: meeting} do
        left_on_purpose!(conn, user, meeting, unquote(how))
        view = open_page(unquote(page), conn, user, meeting)

        native_live(view, meeting)

        refute in_meeting?(view)
        refute_push_event(view, "join-meeting", %{})
      end
    end

    defp open_page(:meeting, conn, user, meeting), do: meeting_page(conn, user, meeting)

    defp open_page(:chat, conn, user, meeting) do
      {:ok, _} =
        Platform.Meetings.Membership.ensure_chat_space_participant(
          meeting.chat_space_id,
          user.id,
          user.name
        )

      chat_page(conn, user, meeting)
    end
  end

  # Survivor #1: the holder is the LATEST join's. The computer's web call
  # dropped and came back (a webhook row with no holder), then the phone
  # took it over natively on that row, then the phone's connection dropped
  # and came back: the call is the phone's.
  describe "survivor #1: the latest recorded holder wins" do
    test "web, then the phone on a later row: restored native, after a restart too",
         %{conn: conn, user: user, meeting: meeting} do
      joined = web_join!(conn, user, meeting)
      GenServer.stop(joined.pid, :normal)
      webhook("participant_joined", meeting, user, "PA_1")
      webhook("participant_left", meeting, user, "PA_1")
      webhook("participant_joined", meeting, user, "PA_2")
      assert {:ok, _} = NativeCall.join(user, meeting.id)
      webhook("participant_left", meeting, user, "PA_2")
      assert MeetingState.get_for_user(user.id) == nil
      webhook("participant_joined", meeting, user, "PA_3")

      assert MeetingState.native_join?(MeetingState.get_for_user(user.id))
      restart_wipes_call_state!(user)
      assert Meetings.call_holder(meeting.chat_space_id, user.id) == :native
    end
  end

  describe "must 2: a marker a reload left behind" do
    test "A reloads (Join), B joins, B drops and returns: A never takes the call",
         %{conn: conn, user: user, meeting: meeting} do
      # A was in the call; its reload's leave landed first, so the call is over.
      a_joined = web_join!(conn, user, meeting)
      GenServer.stop(a_joined.pid, :normal)
      webhook("participant_joined", meeting, user, "PA_A")
      webhook("participant_left", meeting, user, "PA_A")
      assert MeetingState.get_for_user(user.id) == nil

      # A's reloaded page: no Room of its own; refused, and told so.
      a = meeting_page(conn, user, meeting)
      tab_held(a, meeting, false)
      assert_reply(a, %{held: false})
      refute in_meeting?(a)
      assert kept_report(a) == nil

      # B, another computer, joins.
      b = web_join!(build_conn(), user, meeting)
      webhook("participant_joined", meeting, user, "PA_B1")
      refute in_meeting?(a)

      # B's network drops and comes back: the restore tells every view.
      webhook("participant_left", meeting, user, "PA_B1")
      webhook("participant_joined", meeting, user, "PA_B2")
      render(a)

      refute in_meeting?(a)
      refute_push_event(a, "join-meeting", %{})
      _ = b
    end

    test "a page that still has its Room keeps its report and gets held: false",
         %{conn: conn, user: user, meeting: meeting} do
      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting, true)

      assert_reply(view, %{held: false})
      assert %{"has_room" => true} = kept_report(view)
    end

    test "an accepted restore replies held: true",
         %{conn: conn, user: user, meeting: meeting} do
      joined = web_join!(conn, user, meeting)
      GenServer.stop(joined.pid, :normal)

      view = chat_page(conn, user, meeting)
      tab_held(view, meeting, false)

      assert_reply(view, %{held: true})
      assert in_meeting?(view)
    end
  end

  # Survivor #2: a page in the call keeps no report. Its Room then drops
  # (its own `meeting_left`), and LiveKit later reports the person back
  # (another device): that page must not take the call on a report it sent
  # while it was in the call.
  describe "survivor #2: no report is kept while the page is in the call" do
    test "a report sent in the call is not re-run after the page's Room dropped",
         %{conn: conn, user: user, meeting: meeting} do
      view = web_join!(conn, user, meeting)
      tab_held(view, meeting, true)
      assert kept_report(view) == nil

      render_hook(view, "meeting_left", %{})
      refute in_meeting?(view)
      webhook("participant_joined", meeting, user, "PA_9")
      render(view)

      refute in_meeting?(view)
    end
  end

  # Survivor #3: a join clears a kept report. The page reported while its
  # Room was still up and was refused (report kept), then joined and left
  # explicitly. A later restore (LiveKit reporting the person back) must not
  # pull this page in on the old report.
  describe "survivor #3: a join clears the kept report" do
    test "refused with its Room, joined, left: a later restore does not rejoin it",
         %{conn: conn, user: user, meeting: meeting} do
      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting, true)
      assert %{} = kept_report(view)

      render_hook(view, "join_meeting", %{})
      assert in_meeting?(view)
      assert kept_report(view) == nil
      render_hook(view, "meeting_leave", %{})
      refute in_meeting?(view)

      webhook("participant_joined", meeting, user, "PA_7")
      render(view)

      refute in_meeting?(view)
    end
  end
end
