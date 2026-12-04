defmodule PlatformWeb.MeetingLiveMoveMeetingTest do
  @moduledoc """
  The Project row and the Move dialog in the room and in the /meetings
  detail (task 01a23c2b stage 3, design canvas 01a23c30 rev 3 part 2,
  states m1-m8), rendering `PlatformWeb.Components.Meetings.MoveMeeting`
  over `Platform.Meetings.move_meeting_for_user/3` (stage 2).

  Every refusal is paired with a permitted viewer on the same fixture, so a
  row that never offers Move…, or a dialog that never moves, fails a named
  test instead of passing the negatives vacuously. Assertions key on the
  component's `data-role` contract, never on classes.

  Users get `@example.com` addresses: an `@acme.test` address derives an
  admin role and would make every viewer here permitted.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Meetings
  alias Platform.Meetings.Meeting
  alias Platform.Repo
  alias PlatformWeb.Components.Meetings.MoveMeeting

  setup do
    org_id = Platform.TenancyFixtures.acme_org_id()

    alpha = project!(org_id, "Alpha")
    beta = project!(org_id, "Beta")
    creator = member!(org_id, "Creator")

    %{
      org_id: org_id,
      alpha: alpha,
      beta: beta,
      creator: creator,
      plain: member!(org_id, "Plain"),
      meeting: meeting!(alpha, creator)
    }
  end

  # ── Fixtures ──────────────────────────────────────────────────────────────

  defp project!(org_id, name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Platform.Tasks.Project{
      name: "#{name} #{n}",
      slug: "move-ui-#{String.downcase(name)}-#{n}",
      org_id: org_id
    })
  end

  defp member!(org_id, name, role \\ "member") do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "move-ui-#{n}@example.com",
        name: "#{name} #{n}",
        oidc_sub: "move-ui-#{n}"
      })

    Repo.insert!(%Platform.Tenancy.OrgMembership{user_id: user.id, org_id: org_id, role: role})
    user
  end

  defp meeting!(project, creator, attrs \\ %{}) do
    {:ok, meeting} =
      Meetings.create_meeting(
        Map.merge(
          %{project_id: project.id, name: "Kickoff", created_by_user_id: creator.id},
          attrs
        )
      )

    meeting
  end

  defp conn_for(user) do
    build_conn()
    |> init_test_session(current_user_id: user.id)
    |> put_connect_params(%{"timezone" => "Etc/UTC"})
  end

  defp room(user, meeting) do
    {:ok, view, _html} = live(conn_for(user), "/meetings/#{meeting.slug}?no_autojoin=true")
    view
  end

  # The listing survives on the `meet.` host's member surface only.
  defp detail(user, meeting) do
    conn = %{conn_for(user) | host: "meet.example.com"}
    {:ok, view, _html} = live(conn, "/meetings?" <> URI.encode_query(%{meeting: meeting.id}))
    view
  end

  defp reload(meeting), do: Repo.get!(Meeting, meeting.id)

  @popover "#meeting-details-popover"
  @row "#meeting-details-popover [data-role=meeting-project-row]"
  @dialog "[data-role=meeting-move-dialog]"

  defp open_dialog(view) do
    view |> element(@popover <> " [data-role=meeting-move-open]") |> render_click()
  end

  defp pick(view, project),
    do: view |> form("#meeting-move-form", %{project_id: project.id}) |> render_change()

  # ── The room ──────────────────────────────────────────────────────────────

  describe "the room's title details" do
    test "a live room: the title opens a popover with Project and Move… for the creator", ctx do
      {:ok, live} = Meetings.start_meeting(ctx.meeting)
      assert live.status == "live"
      view = room(ctx.creator, live)

      assert has_element?(
               view,
               "h1 [data-role=meeting-title-button][aria-haspopup=dialog]",
               "Kickoff"
             )

      assert has_element?(view, @row <> " [data-role=meeting-project-name]", ctx.alpha.name)
      assert has_element?(view, @row <> " [data-role=meeting-move-open]", "Move…")
      refute has_element?(view, @dialog)
    end

    test "a same-org member who may not move it sees the row without Move…; a forged move changes nothing",
         ctx do
      view = room(ctx.plain, ctx.meeting)

      # The row rendered (positive control) and carries no action, although
      # this member HAS targets: the gate is `can_move`, not visibility.
      assert Meetings.move_targets_for_user(ctx.meeting, ctx.plain) != []
      assert has_element?(view, @row <> " [data-role=meeting-project-name]", ctx.alpha.name)
      refute has_element?(view, "[data-role=meeting-move-open]")

      render_click(view, "move_meeting_open", %{})
      refute has_element?(view, @dialog)

      Meetings.subscribe_to_project_meetings(ctx.alpha.id)
      render_click(view, "move_meeting", %{"project_id" => ctx.beta.id})
      render_async(view)

      assert reload(ctx.meeting).project_id == ctx.alpha.id
      refute_receive {:meeting_moved, _, _}, 100
      assert has_element?(view, "[data-role=meeting-move-error]", "You can't move this meeting.")
    end
  end

  # ── The dialog ────────────────────────────────────────────────────────────

  describe "the Move dialog" do
    test "m3: starts on Choose a project, current listed disabled, Move meeting disabled until a pick",
         ctx do
      {:ok, live} = Meetings.start_meeting(ctx.meeting)
      view = room(ctx.creator, live)
      open_dialog(view)

      assert has_element?(view, @dialog <> " h2", "Move meeting to another project")

      assert has_element?(
               view,
               "#meeting-move-select option[value=''][selected]",
               "Choose a project"
             )

      assert has_element?(view, "#meeting-move-select option[value='#{ctx.alpha.id}'][disabled]")

      assert has_element?(
               view,
               "#meeting-move-select option[value='#{ctx.beta.id}']",
               ctx.beta.name
             )

      assert has_element?(
               view,
               "[data-role=meeting-move-submit][aria-disabled=true]",
               "Move meeting"
             )

      refute has_element?(view, "[data-role=meeting-move-changes]")

      # Submitting with nothing picked does nothing.
      view |> form("#meeting-move-form", %{project_id: ""}) |> render_submit()
      assert reload(ctx.meeting).project_id == ctx.alpha.id

      pick(view, ctx.beta)

      assert has_element?(
               view,
               "[data-role=meeting-move-submit][aria-disabled=false]",
               "Move meeting"
             )

      changes = "[data-role=meeting-move-changes]"
      assert has_element?(view, changes, "Moving to #{ctx.beta.name}:")
      assert has_element?(view, changes, "Everyone who can see it now still can.")

      assert has_element?(
               view,
               changes,
               "The meeting link stays the same, and guests' links keep working."
             )

      assert has_element?(view, changes, "Transcript, summary and chat move with it.")

      tasks_line =
        "Tasks already made from it stay in #{ctx.alpha.name}, and its briefing can't undo them while it's in #{ctx.beta.name}."

      assert has_element?(view, changes <> " li[data-cost=true]", tasks_line)
      # m7: the meeting is live, so the call line is there; only one line costs.
      assert has_element?(view, changes, "The call keeps going; nobody is disconnected.")
      assert length(Regex.scan(~r/data-cost="true"/, render(view))) == 1
      refute render(view) =~ "Move anyway"
    end

    test "m7 follows the meeting going live after mount: the call line shows", ctx do
      view = room(ctx.creator, ctx.meeting)
      assert reload(ctx.meeting).status == "scheduled"

      # Before it goes live: no call line.
      open_dialog(view)
      pick(view, ctx.beta)
      refute has_element?(view, "[data-role=meeting-move-changes]", "The call keeps going")
      render_click(view, "move_meeting_close", %{})

      # Goes live without this page re-reading the meeting (the join path).
      {:ok, _} = Meetings.start_meeting(reload(ctx.meeting))

      open_dialog(view)
      pick(view, ctx.beta)

      assert has_element?(
               view,
               "[data-role=meeting-move-changes]",
               "The call keeps going; nobody is disconnected."
             )
    end

    test "m4 then m5: Moving…, then the dialog closes in place and the row reads the new project",
         ctx do
      view = room(ctx.creator, ctx.meeting)
      open_dialog(view)
      pick(view, ctx.beta)

      html = view |> form("#meeting-move-form", %{project_id: ctx.beta.id}) |> render_submit()
      assert html =~ "Moving…"
      render_async(view)

      moved = reload(ctx.meeting)
      assert moved.project_id == ctx.beta.id
      assert moved.slug == ctx.meeting.slug

      # No navigation: the same LiveView, the dialog gone, the row updated.
      refute has_element?(view, @dialog)
      assert has_element?(view, @row <> " [data-role=meeting-project-name]", ctx.beta.name)

      assert has_element?(
               view,
               @row <> " [data-role=meeting-moved-note][role=status]",
               "Moved from #{ctx.alpha.name}."
             )

      # The current project is now Beta, and Alpha is offered back.
      open_dialog(view)
      assert has_element?(view, "#meeting-move-select option[value='#{ctx.beta.id}'][disabled]")
      assert has_element?(view, "#meeting-move-select option[value='#{ctx.alpha.id}']")
    end

    test "m6: the link is taken in the target, the dialog stays open with the reason", ctx do
      gamma = project!(ctx.org_id, "Gamma")
      # Soft-deleted: a live same-slug row in the org would make the room's
      # own URL ambiguous. The unique index is not partial, so it still
      # takes the link.
      clash = meeting!(gamma, ctx.creator, %{slug: ctx.meeting.slug})
      Repo.update!(Ecto.Changeset.change(clash, deleted_at: DateTime.utc_now()))

      view = room(ctx.creator, ctx.meeting)
      open_dialog(view)
      pick(view, gamma)
      view |> form("#meeting-move-form", %{project_id: gamma.id}) |> render_submit()
      render_async(view)

      assert reload(ctx.meeting).project_id == ctx.alpha.id
      assert has_element?(view, @dialog)

      assert has_element?(
               view,
               "[data-role=meeting-move-error][role=alert]",
               "Couldn't move the meeting. #{gamma.name} already has a meeting with this link."
             )

      # Focus goes to the line when it mounts, so it stays in the dialog.
      assert has_element?(view, "#meeting-move-error[tabindex='-1'][phx-mounted*='focus']")

      # A new pick clears the line; Escape closes the dialog.
      pick(view, ctx.beta)
      refute has_element?(view, "[data-role=meeting-move-error]")
      view |> element("#meeting-move-dialog") |> render_keydown(%{"key" => "Escape"})
      refute has_element?(view, @dialog)
    end

    test "m8: another viewer's page names who moved it", ctx do
      admin = member!(ctx.org_id, "Admin", "admin")
      watcher = room(admin, ctx.meeting)
      assert has_element?(watcher, @row <> " [data-role=meeting-project-name]", ctx.alpha.name)

      assert {:ok, _} = Meetings.move_meeting_for_user(ctx.meeting.id, ctx.beta.id, ctx.creator)

      assert has_element?(watcher, @row <> " [data-role=meeting-project-name]", ctx.beta.name)

      assert has_element?(
               watcher,
               @row <> " [data-role=meeting-moved-note]",
               "Moved to #{ctx.beta.name} by #{ctx.creator.name}."
             )

      # The room took the new project's topic: a second move still reaches it.
      gamma = project!(ctx.org_id, "Gamma")
      assert {:ok, _} = Meetings.move_meeting_for_user(ctx.meeting.id, gamma.id, ctx.creator)
      assert has_element?(watcher, @row <> " [data-role=meeting-project-name]", gamma.name)
      assert has_element?(watcher, @row, "Moved to #{gamma.name} by #{ctx.creator.name}.")
    end
  end

  # ── In the call: the shell owns the project subscription ─────────────────

  describe "a viewer in the meeting's call" do
    # The in-call shape: ShellLive's `MeetingPresenceEvents` took the project
    # topic first, so the page's own subscribe was skipped and every project
    # event reaches the page only through the shell's hook, which halts the
    # ones it owns. Built inside the page process (`:sys.replace_state/2`
    # runs its function there): drop the page's own subscription, then take
    # the topic the way `MeetingPresenceEvents.subscribe/1` does.
    defp in_call_shell_owned!(page, meeting) do
      topic = Meetings.project_meetings_topic(meeting.project_id)

      :sys.replace_state(page.pid, fn state ->
        Phoenix.PubSub.unsubscribe(Platform.PubSub, topic)
        Meetings.subscribe_to_project_meetings(meeting.project_id)

        assigns = %{
          meeting_active: true,
          meeting_id: meeting.id,
          meeting_project_id: meeting.project_id,
          meeting_project_sub: {meeting.project_id, true}
        }

        update_in(state.socket.assigns, &Map.merge(&1, assigns))
      end)

      socket = :sys.get_state(page.pid).socket
      assert PlatformWeb.MeetingPresenceEvents.owns_update?(socket)
      assert PlatformWeb.MeetingPresenceEvents.current_meeting?(socket, meeting)
      assert Registry.keys(Platform.PubSub, page.pid) |> Enum.count(&(&1 == topic)) == 1
    end

    test "a move by someone else reaches the page, and a later rename still does", ctx do
      # Scheduled, so the creator may still rename it afterwards
      # (`can_edit_meeting?/3` is scheduled-only); the shell's in-call state
      # is what this case is about, and it is set below.
      start = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.truncate(:second)

      live =
        meeting!(ctx.alpha, ctx.creator, %{
          scheduled_start_at: start,
          scheduled_end_at: DateTime.add(start, 3600)
        })

      admin = member!(ctx.org_id, "Admin", "admin")
      page = room(ctx.creator, live)
      in_call_shell_owned!(page, live)

      assert {:ok, _} = Meetings.move_meeting_for_user(live.id, ctx.beta.id, admin)

      assert has_element?(page, @row <> " [data-role=meeting-project-name]", ctx.beta.name)

      assert has_element?(
               page,
               @row <> " [data-role=meeting-moved-note]",
               "Moved to #{ctx.beta.name} by #{admin.name}."
             )

      # The shell followed the meeting to Beta's topic and still owns it, once.
      socket = :sys.get_state(page.pid).socket
      assert socket.assigns.meeting_project_sub == {ctx.beta.id, true}
      beta_topic = Meetings.project_meetings_topic(ctx.beta.id)
      assert Registry.keys(Platform.PubSub, page.pid) |> Enum.count(&(&1 == beta_topic)) == 1

      # A rename after the move is broadcast on Beta's topic only.
      Meetings.subscribe_to_project_meetings(ctx.beta.id)

      assert {:ok, _} =
               Meetings.update_meeting_for_user(live.id, %{name: "Kickoff renamed"}, ctx.creator)

      assert_receive {:meeting_updated, %Meeting{}, _}
      assert has_element?(page, "h1 [data-role=meeting-title-button]", "Kickoff renamed")
    end
  end

  # ── The /meetings detail ──────────────────────────────────────────────────

  describe "the /meetings detail" do
    test "the creator gets the row with Move…, a same-org member the row alone", ctx do
      creator_view = detail(ctx.creator, ctx.meeting)
      row = "[data-role=meetings-detail] [data-role=meeting-project-row]"

      assert has_element?(
               creator_view,
               row <> " [data-role=meeting-project-name]",
               ctx.alpha.name
             )

      assert has_element?(creator_view, row <> " [data-role=meeting-move-open]")

      plain_view = detail(ctx.plain, ctx.meeting)
      assert has_element?(plain_view, row <> " [data-role=meeting-project-name]", ctx.alpha.name)
      refute has_element?(plain_view, "[data-role=meeting-move-open]")
    end

    test "the detail's Move moves the selected meeting, never one named in the payload", ctx do
      other = meeting!(ctx.alpha, ctx.creator, %{name: "Other"})
      view = detail(ctx.creator, ctx.meeting)

      view
      |> element("[data-role=meetings-detail] [data-role=meeting-move-open]")
      |> render_click()

      pick(view, ctx.beta)

      view
      |> form("#meeting-move-form", %{project_id: ctx.beta.id})
      |> render_submit(%{"meeting_id" => other.id, "id" => other.id})

      render_async(view)

      assert reload(ctx.meeting).project_id == ctx.beta.id
      assert reload(other).project_id == ctx.alpha.id

      assert has_element?(
               view,
               "[data-role=meetings-detail] [data-role=meeting-moved-note]",
               "Moved from #{ctx.alpha.name}."
             )
    end
  end

  # ── The component's gate ──────────────────────────────────────────────────

  describe "project_row/1" do
    defp row_move(attrs),
      do:
        Map.merge(
          %{
            meeting_id: Ecto.UUID.generate(),
            project_id: Ecto.UUID.generate(),
            project_name: "Alpha",
            can_move: true,
            targets: [%{id: Ecto.UUID.generate(), name: "Beta"}],
            live?: false,
            state: :closed,
            selected_id: nil,
            error: nil,
            moved: nil,
            from_name: nil
          },
          attrs
        )

    test "m1 with a mover and targets; m2 without targets or without can_move" do
      m1 = render_component(&MoveMeeting.project_row/1, move: row_move(%{}), id_prefix: "t")
      assert m1 =~ "Move…"
      assert m1 =~ "Alpha"

      no_targets =
        render_component(&MoveMeeting.project_row/1,
          move: row_move(%{targets: []}),
          id_prefix: "t"
        )

      assert no_targets =~ "Alpha"
      refute no_targets =~ "Move…"

      not_allowed =
        render_component(&MoveMeeting.project_row/1,
          move: row_move(%{can_move: false}),
          id_prefix: "t"
        )

      assert not_allowed =~ "Alpha"
      refute not_allowed =~ "Move…"
    end

    test "the m6 lines per reason" do
      assert MoveMeeting.error_text(:link_taken, "Gamma") ==
               "Couldn't move the meeting. Gamma already has a meeting with this link."

      assert MoveMeeting.error_text(:forbidden, nil) ==
               "Couldn't move the meeting. You can't move this meeting."

      assert MoveMeeting.error_text(:not_a_target, "Beta") ==
               "Couldn't move the meeting. You can't move it to that project."

      assert MoveMeeting.error_text(:conflict, "Beta") ==
               "Couldn't move the meeting. Someone else moved it. Close this and check where it is."

      assert MoveMeeting.error_text(:project_archived, "Beta") ==
               "Couldn't move the meeting. Something went wrong. Try again."
    end

    test "the call line only for a live meeting" do
      refute Enum.any?(MoveMeeting.what_changes("A", "B", false), &(&1.text =~ "call"))
      assert Enum.any?(MoveMeeting.what_changes("A", "B", true), &(&1.text =~ "call"))
      assert Enum.count(MoveMeeting.what_changes("A", "B", true), & &1.cost?) == 1
    end
  end
end
