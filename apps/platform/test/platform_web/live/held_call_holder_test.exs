defmodule PlatformWeb.HeldCallHolderTest do
  @moduledoc """
  Task 01a2bd9f, Moore's review of stage 3 item 2: a computer tab's call
  came back marked as the phone's.

  A computer that loses its network long enough gets LiveKit's
  `participant_left` (`Meetings.release_call_state/2` clears the call state)
  and then `participant_joined`, and `Meetings.restore_call_state/2` wrote
  the row back marked NATIVE whoever held the call. A page whose socket had
  also remounted then had its own marker refused (`tab_holds_call?/3`), and
  showed "Checking call status", then Rejoin, with its LiveKit Room
  connected.

  The holder's kind (native or web) is now kept on the participant row at
  join time (`metadata["holder"]`), which outlives the release, and the
  restore writes back THAT kind. Both orders restore a web tab:

    * LiveKit's `participant_joined` first, then the tab's `call_tab_held`;
    * the tab's `call_tab_held` first (refused: no row yet), then
      `participant_joined`: the restore tells the person's views
      (`{:call_state_restored, _}`) and a view holding a refused tab report
      re-evaluates it.

  A phone's call still comes back native, and no web tab takes it.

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
    %{user: user, meeting: live_meeting!()}
  end

  defp member! do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "held-holder-#{n}@example.com",
        name: "HeldHolder #{n}",
        oidc_sub: "oidc-held-holder-#{n}"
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
        name: "Held Holder #{n}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    {:ok, meeting} =
      Meetings.create_meeting(%{
        project_id: project.id,
        name: "Held Holder Meeting #{n}",
        slug: "held-holder-#{n}"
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

  defp room_name(meeting), do: Meetings.room_name_for_space(meeting.chat_space_id)

  # The computer's Room is still up across the network loss (it reconnects
  # to LiveKit as a new sid), so its report says it has its Room.
  defp tab_held(view, meeting),
    do:
      render_hook(view, "call_tab_held", %{
        "room_name" => room_name(meeting),
        "has_room" => true
      })

  defp webhook(event, meeting, user, sid) do
    room = Meetings.get_active_room(meeting.chat_space_id)

    conn =
      post(build_conn(), @hook, %{
        "event" => event,
        "room" => %{"name" => room.livekit_room_name},
        "participant" => %{"identity" => "user:#{user.id}", "name" => user.name, "sid" => sid}
      })

    assert %{"status" => "ok"} = json_response(conn, 200)
  end

  # The computer's tab joins on the web, LiveKit confirms it as `PA_1`, then
  # the network loss: LiveKit reports PA_1 gone and the call state goes.
  defp web_call_then_network_loss!(conn, user, meeting) do
    joined = meeting_page(conn, user, meeting)
    render_hook(joined, "join_meeting", %{})
    assert in_meeting?(joined)
    refute MeetingState.native_join?(MeetingState.get_for_user(user.id))

    webhook("participant_joined", meeting, user, "PA_1")
    webhook("participant_left", meeting, user, "PA_1")
    assert MeetingState.get_for_user(user.id) == nil
    # The page's socket remounts too; the old process is gone.
    GenServer.stop(joined.pid, :normal)
  end

  # The same call held by the phone (the iOS app's native join).
  defp native_call_then_network_loss!(user, meeting) do
    assert {:ok, _} = NativeCall.join(user, meeting.id)
    assert MeetingState.native_join?(MeetingState.get_for_user(user.id))

    webhook("participant_joined", meeting, user, "PA_1")
    webhook("participant_left", meeting, user, "PA_1")
    assert MeetingState.get_for_user(user.id) == nil
  end

  describe "a web tab's call after a network loss" do
    test "(a) left, then joined with a new sid, then the tab's report: restored as web",
         %{conn: conn, user: user, meeting: meeting} do
      Process.flag(:trap_exit, true)
      web_call_then_network_loss!(conn, user, meeting)

      webhook("participant_joined", meeting, user, "PA_2")
      row = MeetingState.get_for_user(user.id)
      assert %{space_id: space_id} = row
      assert space_id == meeting.chat_space_id
      refute MeetingState.native_join?(row)

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting)

      assert in_meeting?(view)
      assert_push_event(view, "join-meeting", %{})
      refute MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end

    test "(b) the tab's report first, then joined: the meeting page restores",
         %{conn: conn, user: user, meeting: meeting} do
      Process.flag(:trap_exit, true)
      web_call_then_network_loss!(conn, user, meeting)

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting)
      refute in_meeting?(view)

      webhook("participant_joined", meeting, user, "PA_2")
      render(view)

      assert in_meeting?(view)
      assert_push_event(view, "join-meeting", %{})
      refute MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end

    test "(b) the tab's report first, then joined: the chat page restores",
         %{conn: conn, user: user, meeting: meeting} do
      Process.flag(:trap_exit, true)
      web_call_then_network_loss!(conn, user, meeting)

      view = chat_page(conn, user, meeting)
      tab_held(view, meeting)
      refute in_meeting?(view)

      webhook("participant_joined", meeting, user, "PA_2")
      render(view)

      assert in_meeting?(view)
      assert_push_event(view, "join-meeting", %{})
    end

    test "(b) a page that sent no report is not joined by the restore",
         %{conn: conn, user: user, meeting: meeting} do
      Process.flag(:trap_exit, true)
      web_call_then_network_loss!(conn, user, meeting)

      view = meeting_page(conn, user, meeting)
      webhook("participant_joined", meeting, user, "PA_2")
      render(view)

      refute in_meeting?(view)
      refute_push_event(view, "join-meeting", %{})
    end
  end

  describe "a phone's call after a network loss" do
    test "(c) joined first: comes back native and the tab's report takes nothing",
         %{conn: conn, user: user, meeting: meeting} do
      native_call_then_network_loss!(user, meeting)

      webhook("participant_joined", meeting, user, "PA_2")
      assert MeetingState.native_join?(MeetingState.get_for_user(user.id))

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting)

      refute in_meeting?(view)
      refute_push_event(view, "join-meeting", %{})
      assert MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end

    test "(c) the tab's report first: the restore comes back native and joins no tab",
         %{conn: conn, user: user, meeting: meeting} do
      native_call_then_network_loss!(user, meeting)

      view = meeting_page(conn, user, meeting)
      tab_held(view, meeting)
      webhook("participant_joined", meeting, user, "PA_2")
      render(view)

      refute in_meeting?(view)
      refute_push_event(view, "join-meeting", %{})
      assert MeetingState.native_join?(MeetingState.get_for_user(user.id))
    end
  end
end
