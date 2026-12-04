defmodule PlatformWeb.CalendarLiveMoveMeetingTest do
  @moduledoc """
  The Project row and Move dialog in Calendar's meeting details (task
  01a23c2b stage 3). The fixtures are minimal copies of
  `calendar_live_cancel_meeting_test.exs`'s. Every refusal is paired with a
  permitted viewer, and assertions key on `data-role`.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Meetings
  alias Platform.Meetings.Meeting
  alias Platform.Repo

  setup do
    org_id = Platform.TenancyFixtures.acme_org_id()
    zone = midday_zone()

    ctx = %{
      org_id: org_id,
      alpha: project!(org_id, "Alpha"),
      beta: project!(org_id, "Beta"),
      creator: member!(org_id, "Creator"),
      plain: member!(org_id, "Plain"),
      zone: zone,
      today: local_today(zone)
    }

    Map.put(ctx, :meeting, meeting!(ctx))
  end

  # A zone where it is midday now, so "today" cannot roll over mid-test.
  defp midday_zone do
    offset = 12 - DateTime.utc_now().hour

    cond do
      offset == 0 -> "Etc/UTC"
      offset > 0 -> "Etc/GMT-#{offset}"
      true -> "Etc/GMT+#{-offset}"
    end
  end

  defp local_today(zone),
    do: DateTime.utc_now() |> DateTime.shift_zone!(zone) |> DateTime.to_date()

  defp project!(org_id, name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Platform.Tasks.Project{
      name: "#{name} #{n}",
      slug: "calendar-move-#{String.downcase(name)}-#{n}",
      org_id: org_id
    })
  end

  defp member!(org_id, name) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "calendar-move-#{n}@example.com",
        name: "#{name} #{n}",
        oidc_sub: "calendar-move-#{n}"
      })

    Repo.insert!(%Platform.Tenancy.OrgMembership{
      user_id: user.id,
      org_id: org_id,
      role: "member"
    })

    user
  end

  defp meeting!(ctx) do
    start =
      ctx.today
      |> DateTime.new!(~T[14:00:00], ctx.zone)
      |> DateTime.shift_zone!("Etc/UTC")

    {:ok, meeting} =
      Meetings.create_meeting(%{
        project_id: ctx.alpha.id,
        name: "Weekly sync",
        created_by_user_id: ctx.creator.id,
        scheduled_start_at: start,
        scheduled_end_at: DateTime.add(start, 3600)
      })

    meeting
  end

  defp conn_for(user, zone) do
    build_conn()
    |> init_test_session(current_user_id: user.id)
    |> put_connect_params(%{"timezone" => zone})
  end

  defp open_chip(view, meeting) do
    view
    |> element(
      "[data-role=calendar-week] .cal-ev[data-kind=meeting][phx-value-id='#{meeting.id}']"
    )
    |> render_click()
  end

  @row "[data-role=calendar-details] [data-role=meeting-project-row]"

  test "the creator gets Project with Move…; a same-org member gets the row alone", ctx do
    {:ok, view, _} = live(conn_for(ctx.creator, ctx.zone), "/calendar")
    open_chip(view, ctx.meeting)
    assert has_element?(view, @row <> " [data-role=meeting-project-name]", ctx.alpha.name)
    assert has_element?(view, @row <> " [data-role=meeting-move-open]", "Move…")

    {:ok, plain_view, _} = live(conn_for(ctx.plain, ctx.zone), "/calendar")
    open_chip(plain_view, ctx.meeting)
    assert has_element?(plain_view, @row <> " [data-role=meeting-project-name]", ctx.alpha.name)
    refute has_element?(plain_view, "[data-role=meeting-move-open]")

    # A forged move from the member changes nothing.
    render_click(plain_view, "move_meeting", %{"project_id" => ctx.beta.id})
    render_async(plain_view)
    assert Repo.get!(Meeting, ctx.meeting.id).project_id == ctx.alpha.id
  end

  test "Move from the details: m5 line in place; Escape closes the dialog before the details",
       ctx do
    {:ok, view, _} = live(conn_for(ctx.creator, ctx.zone), "/calendar")
    open_chip(view, ctx.meeting)

    view |> element(@row <> " [data-role=meeting-move-open]") |> render_click()
    assert has_element?(view, "[data-role=meeting-move-dialog]")

    # Escape is the page's one binding: it closes the dialog, not the details.
    view |> element("[data-page=calendar]") |> render_keydown(%{"key" => "Escape"})
    refute has_element?(view, "[data-role=meeting-move-dialog]")
    assert has_element?(view, "[data-role=calendar-details]")

    view |> element(@row <> " [data-role=meeting-move-open]") |> render_click()
    view |> form("#meeting-move-form", %{project_id: ctx.beta.id}) |> render_change()
    view |> form("#meeting-move-form", %{project_id: ctx.beta.id}) |> render_submit()
    render_async(view)

    assert Repo.get!(Meeting, ctx.meeting.id).project_id == ctx.beta.id
    refute has_element?(view, "[data-role=meeting-move-dialog]")
    assert has_element?(view, @row <> " [data-role=meeting-project-name]", ctx.beta.name)

    assert has_element?(
             view,
             @row <> " [data-role=meeting-moved-note]",
             "Moved from #{ctx.alpha.name}."
           )
  end
end
