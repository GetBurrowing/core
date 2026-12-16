defmodule PlatformWeb.CalendarLiveNativeInviteTest do
  @moduledoc """
  Add people from the organiser's selected Calendar-made event (task
  01a27b4f stage 2).

  Every scheduled call is authored in the Calendar editor, so the organiser
  selects a NATIVE event linked to the call (`Platform.Calendar.project_linked/3`
  drops the meeting row for them). Those details now carry the call record's
  live invite list with Add people, writing through `LiveInvites.stage/4`
  exactly as the kind "meeting" details do. The meeting is re-read from the
  selected entry under the viewer and requires `Meetings.can_edit_meeting?/2`;
  a plain invitee sees a refusal line instead of a control.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Access.Scope
  alias Platform.Calendar
  alias Platform.Calendar.Authoring
  alias Platform.Meetings
  alias Platform.Meetings.{Invite, Meeting}
  alias Platform.Repo

  @zone "America/Chicago"
  @details "[data-role=calendar-details]"
  @header "#{@details} [data-role=meeting-invite-list-header]"
  @guest_host "meet.example.com"

  defmodule Quiet do
    @moduledoc "Inbox and notifications stand-in."
    def emit(attrs), do: {:ok, attrs}
    def fan_out_to_user(_user_id, _payload, _opts \\ []), do: :ok
    def fan_out_to_humans(_ids, _payload, _opts \\ []), do: :ok
  end

  setup do
    keys = [:meetings_enabled, :inbox_module, :notifications_module, :meeting_guest_host]
    prior = for key <- keys, into: %{}, do: {key, Application.fetch_env(:platform, key)}
    Application.put_env(:platform, :meetings_enabled, true)
    Application.put_env(:platform, :inbox_module, Quiet)
    Application.put_env(:platform, :notifications_module, Quiet)
    Application.put_env(:platform, :meeting_guest_host, @guest_host)

    on_exit(fn ->
      for {key, value} <- prior do
        case value do
          {:ok, v} -> Application.put_env(:platform, key, v)
          :error -> Application.delete_env(:platform, key)
        end
      end
    end)

    org_id = Platform.TenancyFixtures.acme_org_id()
    n = System.unique_integer([:positive])

    project =
      Repo.insert!(%Platform.Tasks.Project{
        name: "Native invite #{n}",
        slug: "native-invite-#{n}",
        org_id: org_id
      })

    %{
      org_id: org_id,
      project: project,
      owner: member!(org_id, "Owner"),
      invitee: member!(org_id, "Invitee"),
      newcomer: member!(org_id, "Newcomer")
    }
  end

  # ── fixtures ────────────────────────────────────────────────────────────

  defp member!(org_id, name) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "native-invite-#{n}@example.com",
        name: "#{name} #{n}",
        oidc_sub: "native-invite-#{n}"
      })

    Repo.insert!(%Platform.Tenancy.OrgMembership{
      user_id: user.id,
      org_id: org_id,
      role: "member"
    })

    user
  end

  defp conn_for(user) do
    build_conn()
    |> init_test_session(current_user_id: user.id)
    |> put_connect_params(%{"timezone" => @zone})
  end

  # The organiser saves an event with a call and one invitee through the
  # editor's own write path, two days out at 15:00 local.
  defp call_event!(ctx) do
    day = DateTime.utc_now() |> DateTime.shift_zone!(@zone) |> DateTime.to_date() |> Date.add(2)
    start = DateTime.new!(day, ~T[15:00:00], @zone)
    scope = Scope.for_user(ctx.owner)

    {:ok, %{event: event, meeting: %Meeting{} = meeting}} =
      Authoring.save(scope, Authoring.new_draft(scope), %{
        "title" => "Design review",
        "starts_at" => DateTime.to_iso8601(start),
        "ends_at" => DateTime.to_iso8601(DateTime.add(start, 3600)),
        "time_zone" => @zone,
        "project_id" => ctx.project.id,
        "add_invitees" => [%{"kind" => "user", "user_id" => ctx.invitee.id}]
      })

    %{event: event, meeting: meeting}
  end

  defp calendar(user, query) do
    {:ok, view, _} = live(conn_for(user), "/calendar" <> query)
    view
  end

  defp add_people(view),
    do: view |> element("#{@details} [data-role=meeting-invite-add-people]") |> render_click()

  defp search(view, query),
    do:
      view
      |> element("#{@details} [data-role=meeting-invite-search]")
      |> render_hook("meeting_invite_search", %{"value" => query})

  defp forged_stage(view) do
    catch_exit(
      render_hook(view, "meeting_invite_stage", %{"kind" => "guest", "name" => "Forged guest"})
    )
  end

  # ── (a) the organiser has an Add people control ─────────────────────────

  test "(a) the organiser's selected call event has Add people and the live list", ctx do
    %{meeting: meeting} = call_event!(ctx)
    view = calendar(ctx.owner, "?meeting=#{meeting.id}")

    assert has_element?(view, "#{@details}[data-kind=native]")
    assert has_element?(view, "#{@details} [data-role=meeting-invite-add-people]", "Add people")
    assert has_element?(view, @header, "Invited · 1")
    assert has_element?(view, "#{@details} [data-role=meeting-invite-list]", ctx.invitee.name)
    refute has_element?(view, "#{@details} [data-role=calendar-detail-people]")
    refute has_element?(view, "#{@details} [data-role=calendar-detail-people-refusal]")
    # Closed until Add people is pressed.
    refute has_element?(view, "[data-role=calendar-detail-invite-expansion]")
  end

  # ── (b) adding writes the invite and the panel shows it at once ─────────

  test "(b) Add people, search, pick: the invite is written and listed without a reload", ctx do
    %{meeting: meeting} = call_event!(ctx)
    view = calendar(ctx.owner, "?meeting=#{meeting.id}")

    add_people(view)
    assert has_element?(view, "#{@details} [data-role=calendar-detail-invite-expansion]")
    search(view, ctx.newcomer.name)

    view
    |> element(
      "#{@details} [data-role=meeting-invite-candidate][data-user-id='#{ctx.newcomer.id}']"
    )
    |> render_click()

    user_ids = meeting.id |> Meetings.list_invites() |> Enum.map(& &1.user_id)
    assert ctx.newcomer.id in user_ids
    assert ctx.invitee.id in user_ids

    # The same socket, no remount: the native details rebuilt from the rows.
    assert has_element?(view, "#{@details}[data-kind=native]")
    assert has_element?(view, @header, "Invited · 2")
    assert has_element?(view, "#{@details} [data-role=meeting-invite-list]", ctx.newcomer.name)
  end

  # ── (c) an invitee sees the refusal, not a control ──────────────────────

  test "(c) an invited non-organiser sees the refusal line and no search box", ctx do
    %{meeting: meeting} = call_event!(ctx)
    view = calendar(ctx.invitee, "?meeting=#{meeting.id}")

    assert has_element?(view, "#{@details}[data-kind=meeting]")
    assert has_element?(view, "#{@details} [data-role=calendar-detail-people]", "1 invited")

    assert has_element?(
             view,
             "#{@details} p[data-role=calendar-detail-people-refusal]",
             ~r/^\s*Only the organiser can add people\.\s*$/
           )

    refute has_element?(view, "#{@details} [data-role=meeting-invite-add-people]")
    refute has_element?(view, "#{@details} [data-role=meeting-invite-search]")
  end

  test "(c, control) the organiser sees no refusal line", ctx do
    %{meeting: meeting} = call_event!(ctx)
    view = calendar(ctx.owner, "?meeting=#{meeting.id}")
    refute has_element?(view, "[data-role=calendar-detail-people-refusal]")
  end

  # ── (d) forged stages write nothing ─────────────────────────────────────

  test "(d) a forged stage on a call the viewer can no longer edit raises and writes nothing",
       ctx do
    %{meeting: meeting} = call_event!(ctx)
    view = calendar(ctx.owner, "?meeting=#{meeting.id}")
    assert has_element?(view, "#{@details} [data-role=meeting-invite-add-people]")

    # The call is handed to another organiser while the details are open:
    # the viewer still owns the native event, but may no longer edit the call.
    other = member!(ctx.org_id, "Other organiser")

    meeting
    |> Ecto.Changeset.change(created_by_user_id: other.id)
    |> Repo.update!()

    refute Meetings.can_edit_meeting?(Repo.get!(Meeting, meeting.id), ctx.owner)

    Process.flag(:trap_exit, true)
    before = Repo.aggregate(Invite, :count)

    assert {{%ArgumentError{message: message}, _stacktrace}, _from} = forged_stage(view)
    assert message =~ "only the organiser can add people"
    assert Repo.aggregate(Invite, :count) == before
    assert [%Invite{user_id: id}] = Meetings.list_invites(meeting.id)
    assert id == ctx.invitee.id
  end

  test "(d) a viewer who cannot edit the call gets the read-only row, not Add people", ctx do
    %{meeting: meeting} = call_event!(ctx)
    other = member!(ctx.org_id, "Other organiser")

    meeting
    |> Ecto.Changeset.change(created_by_user_id: other.id)
    |> Repo.update!()

    view = calendar(ctx.owner, "?meeting=#{meeting.id}")

    assert has_element?(view, "#{@details}[data-kind=native]")
    assert has_element?(view, "#{@details} [data-role=calendar-detail-people]", "1 invited")
    refute has_element?(view, "#{@details} [data-role=meeting-invite-add-people]")
  end

  test "(d) a forged stage on a selected event with no call raises and writes nothing", ctx do
    day = DateTime.utc_now() |> DateTime.shift_zone!(@zone) |> DateTime.to_date() |> Date.add(2)
    start = DateTime.new!(day, ~T[12:00:00], @zone)

    {:ok, event} =
      Calendar.create_event(Scope.for_user(ctx.owner), %{
        title: "Plain event",
        starts_at: start,
        ends_at: DateTime.add(start, 1800),
        time_zone: @zone
      })

    view = calendar(ctx.owner, "?date=#{Date.to_iso8601(day)}")
    render_click(view, "select", %{"id" => event.id, "kind" => "event"})
    assert has_element?(view, "#{@details}[data-kind=native]", "Plain event")
    refute has_element?(view, "#{@details} [data-role=meeting-invite-list]")

    Process.flag(:trap_exit, true)
    before = Repo.aggregate(Invite, :count)

    assert {{%ArgumentError{}, _stacktrace}, _from} = forged_stage(view)
    assert Repo.aggregate(Invite, :count) == before
  end
end
