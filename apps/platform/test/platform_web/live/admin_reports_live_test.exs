defmodule PlatformWeb.AdminReportsLiveTest do
  @moduledoc """
  `/admin/reports` (task 01a1934d stage 3, App Store guideline 1.2): the
  reported messages, and the admin's four actions on each. Admin-only by the
  `:admin` live_session, and `Platform.Chat.Moderation.resolve_report/3`
  re-checks install admin.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.InsightFixtures
  import Platform.TenancyFixtures

  alias Platform.Chat
  alias Platform.Chat.Moderation
  alias Platform.Repo

  defp conn_for(conn, user), do: init_test_session(conn, %{"current_user_id" => user.id})

  setup do
    admin = root_admin!()
    reporter = person!("member")
    reported = person!("member")
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "Rep #{n}", slug: "rep-#{n}", kind: "channel"})

    for u <- [reporter, reported] do
      {:ok, _} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: u.id,
          display_name: u.name,
          joined_at: DateTime.utc_now()
        })
    end

    author = Repo.get_by!(Chat.Participant, space_id: space.id, participant_id: reported.id)

    {:ok, msg} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: author.id,
        content_type: "text",
        content: "the offending line"
      })

    {:ok, %{report: report}} =
      Moderation.report_message(reporter, msg, %{reason: "harassment", note: "please look"})

    %{
      admin: admin,
      reporter: reporter,
      reported: reported,
      msg: msg,
      report: report,
      space: space
    }
  end

  test "a non-admin is refused by the route gate; an admin mounts", %{conn: conn} do
    assert {:error, {_, %{to: "/access-denied?module=admin"}}} =
             conn |> conn_for(person!("member")) |> live(~p"/admin/reports")

    {:ok, _view, html} = conn |> conn_for(root_admin!()) |> live(~p"/admin/reports")
    assert html =~ "Admin · Reports"
  end

  test "an open report names the reason, the people, the message and its link",
       %{conn: conn, admin: admin, reporter: reporter, reported: reported, msg: msg, space: space} do
    {:ok, view, _html} = conn |> conn_for(admin) |> live(~p"/admin/reports")

    assert has_element?(view, ~s([data-role="admin-report-reason"]), "Harassment or bullying")

    assert has_element?(
             view,
             ~s([data-role="admin-report-people"]),
             "#{reporter.name} reported a message from #{reported.name}"
           )

    assert has_element?(view, ~s([data-role="admin-report-excerpt"]), "the offending line")
    assert has_element?(view, ~s([data-role="admin-report-note"]), "please look")

    href = "/chat/#{Chat.space_path_segment(space)}?message=#{msg.id}"
    assert has_element?(view, ~s(a[data-role="admin-report-message-link"][href="#{href}"]))
  end

  test "Delete message deletes it and moves the report to Resolved",
       %{conn: conn, admin: admin, msg: msg, report: report} do
    {:ok, view, _html} = conn |> conn_for(admin) |> live(~p"/admin/reports")

    view
    |> element(~s(#report-#{report.id} [data-role="admin-report-delete-message"]))
    |> render_click()

    refute is_nil(Repo.reload!(msg).deleted_at)
    assert has_element?(view, ~s([data-role="admin-reports-empty"]), "No open reports.")

    {:ok, view, _html} = conn |> conn_for(admin) |> live(~p"/admin/reports?status=resolved")
    assert has_element?(view, ~s([data-role="admin-report-resolution"]), "message deleted")
  end

  test "Remove from install archives the reported person",
       %{conn: conn, admin: admin, reported: reported, report: report} do
    {:ok, view, _html} = conn |> conn_for(admin) |> live(~p"/admin/reports")

    view
    |> element(~s(#report-#{report.id} [data-role="admin-report-remove-from-install"]))
    |> render_click()

    refute is_nil(Repo.reload!(reported).archived_at)
  end

  test "Remove from space removes the reported person from the space",
       %{conn: conn, admin: admin, reported: reported, report: report, space: space} do
    {:ok, view, _html} = conn |> conn_for(admin) |> live(~p"/admin/reports")

    view
    |> element(~s(#report-#{report.id} [data-role="admin-report-remove-from-space"]))
    |> render_click()

    assert is_nil(Repo.get_by(Chat.Participant, space_id: space.id, participant_id: reported.id))
  end

  test "the admin index links here", %{conn: conn, admin: admin} do
    {:ok, view, _html} = conn |> conn_for(admin) |> live(~p"/admin")
    assert has_element?(view, ~s(a[data-admin-card="reports"][href="/admin/reports"]))
  end
end
