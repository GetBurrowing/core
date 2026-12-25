defmodule PlatformWeb.ChatLive.MeetingRefusalStrapTest do
  @moduledoc """
  A usage gateway refusal on a joined call (task 01a22918 stage 4; canvas
  01a22e21 rev 11, "Who sees what"): the strap says why BY ROLE. A root-org
  admin reads the reason, the amount and the one action (a new-tab link to
  the Agent usage panel); a member reads that transcription stopped and who
  to ask, never a number; recovery is "Transcription is back.".

  Mutant this names: show the billing reason to members -> "a member never
  sees a number or the billing reason" goes red.

  `async: false`: LiveKit settings and the render names are application env,
  and `ServiceState` is one node-wide table.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AgentUsageFixtures, only: [link!: 1]

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.ServiceState
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @strap ~s([data-role="meeting-service-notice"])

  @cap %{
    limit: "agent",
    raised_by: "install_admin",
    mode: "postpaid",
    cap_millicredits: 50_000
  }

  setup do
    original = Application.get_env(:platform, :livekit, [])
    saved_rendered = Application.fetch_env(:platform, :meetings_rendered)

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    Application.put_env(:platform, :meetings_rendered, %{
      transcription: "on",
      stt_primary: "local"
    })

    Platform.Meetings.Readiness.Cache.clear()

    on_exit(fn ->
      Application.put_env(:platform, :livekit, original)
      Platform.Meetings.Readiness.Cache.clear()

      case saved_rendered do
        {:ok, v} -> Application.put_env(:platform, :meetings_rendered, v)
        :error -> Application.delete_env(:platform, :meetings_rendered)
      end
    end)

    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "Ref #{n}", slug: "ref-#{n}", kind: "channel"})
    {:ok, room} = Meetings.ensure_room(space.id)
    on_exit(fn -> ServiceState.reset(room.id) end)

    %{path: ~p"/chat/#{space.slug}", room: room}
  end

  defp member_conn(conn) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "svc-ref-#{n}@example.com",
        name: "Refusal Viewer #{n}",
        oidc_sub: "oidc-svc-ref-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    on_exit(fn -> MeetingState.broadcast_left(user.id) end)
    init_test_session(conn, current_user_id: user.id)
  end

  defp admin_conn(conn) do
    admin = Platform.TenancyFixtures.root_admin!()
    on_exit(fn -> MeetingState.broadcast_left(admin.id) end)
    init_test_session(conn, current_user_id: admin.id)
  end

  defp join!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_click(view, "meeting_join", %{})
    assert_push_event(view, "join-meeting", %{})
    view
  end

  # The call surface draws the strap in more than one place (desktop and
  # phone layouts); every copy must read the same, so the list collapses to
  # one entry.
  defp strap(view) do
    doc = view |> render() |> LazyHTML.from_fragment()

    [one] =
      doc
      |> LazyHTML.query(@strap)
      |> Enum.map(fn strap ->
        %{
          text: strap |> LazyHTML.query("[data-notice-text]") |> LazyHTML.text() |> String.trim(),
          action:
            strap
            |> LazyHTML.query(~s([data-role="meeting-service-notice-action"]))
            |> LazyHTML.text()
            |> String.trim(),
          href:
            strap
            |> LazyHTML.query(~s(a[data-role="meeting-service-notice-action"]))
            |> LazyHTML.attribute("href")
            |> List.first()
        }
      end)
      |> Enum.uniq()

    one
  end

  test "a member never sees a number or the billing reason", %{conn: conn, path: path, room: room} do
    view = join!(member_conn(conn), path)
    :ok = ServiceState.stt_refused(:monthly_cap_reached, @cap)

    s = strap(view)

    assert s.text ==
             "Transcription stopped. Audio and video continue. Ask an admin about the monthly limit."

    refute s.text =~ ~r/[$\d]/
    refute s.text =~ "reached its"
    assert s.action == ""
    assert s.href == nil
    assert ServiceState.get(room.id).transcription.tier == :down
  end

  test "an admin sees the reason, the amount and Raise limit as a panel link",
       %{conn: conn, path: path} do
    view = join!(admin_conn(conn), path)
    :ok = ServiceState.stt_refused(:monthly_cap_reached, @cap)

    s = strap(view)

    assert s.text ==
             "Transcription stopped: this install reached its monthly limit of 50 credits. Audio and video continue."

    assert s.action == "Raise limit"
    assert s.href == "/admin#agent-usage"
  end

  test "an empty agent pool: an admin reads out of Burrow credits; recovery is back",
       %{conn: conn, path: path} do
    link!(%{})
    view = conn |> admin_conn() |> put_connect_params(%{"store_app" => false}) |> join!(path)
    :ok = ServiceState.stt_refused(:out_of_credits, %{action: "buy_agent_credits"})

    assert strap(view).text ==
             "Transcription stopped: this install is out of Burrow credits. Audio and video continue."

    assert strap(view).action == "Add credits"
    assert strap(view).href == "/admin#agent-usage"

    # In a phone app (task 01a29583 stage 4) the line stands without it.
    phone = conn |> admin_conn() |> put_connect_params(%{"store_app" => true}) |> join!(path)
    assert strap(phone).text == strap(view).text
    assert strap(phone).action == ""
    assert strap(phone).href == nil

    # Nor while a payment is under way.
    link!(%{credit_purchase: %{id: "p1", state: :confirming, since: DateTime.utc_now()}})
    paying = conn |> admin_conn() |> put_connect_params(%{"store_app" => false}) |> join!(path)
    assert strap(paying).text == strap(view).text
    assert {strap(paying).action, strap(paying).href} == {"", nil}

    :ok = ServiceState.stt_recovered()
    refute strap(view).text =~ "Transcription stopped"

    # The test room has no assistant runtime, so its "offline" notice leads
    # the strap; the recovery line is in Meeting status.
    render_click(view, "meeting_status_toggle", %{})
    assert render(view) =~ "Transcription is back."
  end
end
