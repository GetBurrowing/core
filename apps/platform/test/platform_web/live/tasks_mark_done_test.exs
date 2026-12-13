defmodule PlatformWeb.TasksMarkDoneTest do
  @moduledoc """
  The task panel's Mark Done on an `in_review` task and its confirm
  (task 01a23eab stage 3): who sees the button, the copy the dialog shows,
  the write through `Tasks.complete_task/3` with via "task_panel", and the
  task leaving review under the open dialog (state 7).
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Platform.Access.Grants
  alias Platform.Accounts.User
  alias Platform.Orchestration.ExecutionLease
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{PhaseTransition, PhaseTransitions, Task, Validation}

  @button ~s([data-role="mark-done-in-review-button"])

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "mark-done-#{n}@example.com",
      name: "Mark Done Tester #{n}",
      oidc_sub: "mark-done-#{n}"
    })
    |> Platform.TenancyFixtures.member_of_all_orgs!()
  end

  defp conn_for(conn, user), do: init_test_session(conn, current_user_id: user.id)

  setup %{conn: conn} do
    {:ok, project} =
      Tasks.create_project(%{name: "Mark Done #{System.unique_integer([:positive])}"})

    writer = user!()
    %{conn: conn_for(conn, writer), raw_conn: conn, writer: writer, project: project}
  end

  # An in_review task whose current plan has test_pass passed, pr_merged
  # pending and ci_passed failed.
  defp in_review!(project, gates \\ :mixed) do
    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "Mark Done Task #{System.unique_integer([:positive])}",
        deploy_target: "production"
      })

    {:ok, task} = Tasks.transition_task_status(task, "in_progress")
    {:ok, task} = Tasks.transition_task_status(task, "in_review")
    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved", version: 1})

    {:ok, s1} =
      Tasks.create_stage(%{plan_id: plan.id, name: "Build", position: 1, status: "passed"})

    {:ok, s2} =
      Tasks.create_stage(%{plan_id: plan.id, name: "Ship", position: 2, status: "running"})

    validation!(s1, "test_pass", "passed")

    if gates in [:mixed, :with_e2e] do
      validation!(s1, "pr_merged", "pending")
      validation!(s2, "ci_passed", "failed")
    end

    if gates == :with_e2e do
      {:ok, _} =
        Tasks.create_validation(%{
          stage_id: s2.id,
          kind: "e2e_behavior",
          status: "running",
          evaluation_payload: %{
            "setup" => "seed a task",
            "actions" => "open it",
            "expected" => "it renders"
          }
        })
    end

    Repo.get!(Task, task.id)
  end

  defp validation!(stage, kind, status) do
    {:ok, v} = Tasks.create_validation(%{stage_id: stage.id, kind: kind, status: status})
    v
  end

  defp set_status!(task, status),
    do: task |> Ecto.Changeset.change(status: status) |> Repo.update!()

  defp review_lease!(task) do
    now = DateTime.utc_now()

    Repo.insert!(%ExecutionLease{
      task_id: task.id,
      phase: "review",
      runtime_id: "runtime-review-#{System.unique_integer([:positive])}",
      status: "active",
      started_at: now,
      expires_at: DateTime.add(now, 3600, :second)
    })
  end

  defp transitions(task_id),
    do: Repo.all(from(t in PhaseTransition, where: t.task_id == ^task_id, select: t.id))

  defp validations(task_id) do
    plan = Tasks.current_plan(task_id)
    stage_ids = Enum.map(plan.stages, & &1.id)

    from(v in Validation, where: v.stage_id in ^stage_ids, order_by: v.id)
    |> Repo.all()
    |> Enum.map(&{&1.id, &1.status, &1.evidence})
  end

  defp open_dialog(view) do
    view |> element(@button) |> render_click()
    render(view)
  end

  defp confirm(view) do
    view |> element(~s([data-role="mark-done-confirm"])) |> render_click()
    render_async(view)
    render(view)
  end

  describe "the button" do
    test "renders for a writer on an in_review task, first in the row, styled as Mark Done",
         %{conn: conn, project: project} do
      task = in_review!(project)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render(view)
      nodes = html |> LazyHTML.from_fragment() |> LazyHTML.query(@button)
      [attrs] = nodes |> LazyHTML.attributes() |> Enum.map(&Map.new/1)

      assert nodes |> LazyHTML.text() |> String.trim() == "Mark Done"
      assert attrs["phx-click"] == "mark_done_open"
      assert attrs["phx-target"] == "#tasks-mark-done"
      assert attrs["class"] =~ "btn btn-sm btn-success"
      # No tick, no icon of any kind.
      assert nodes |> LazyHTML.query("span") |> Enum.count() == 0

      {mark_done_at, _} = :binary.match(html, "mark-done-in-review-button")
      {supersede_at, _} = :binary.match(html, "supersede-plan-button")
      assert mark_done_at < supersede_at
    end

    for status <- ~w(in_progress deploying done blocked) do
      test "is absent on a #{status} task", %{conn: conn, project: project} do
        task = project |> in_review!() |> set_status!(unquote(status))
        {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

        refute has_element?(view, @button)
        # Positive control: the panel rendered this task.
        assert render(view) =~ task.title
      end
    end

    test "is absent for a viewer who may read but not write the task, never disabled",
         %{raw_conn: raw_conn, project: project} do
      task = in_review!(project)
      reader = user!()
      {:ok, _} = Grants.deny(%{principal: reader, permission: "tasks.write", resource: project})

      {:ok, view, _html} = live(conn_for(raw_conn, reader), ~p"/tasks/#{task.id}")

      refute render(view) =~ "mark-done-in-review-button"
      # Positive control: the reader does see this task's panel and today's row.
      assert has_element?(view, ~s([data-role="supersede-plan-button"]))
    end
  end

  defp badge(html, kind) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-role="stage-validation-badge"][data-validation-kind="#{kind}"]))
  end

  defp chip_after(html, kind) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(
      ~s([data-role="stage-validation-badge"][data-validation-kind="#{kind}"] + [data-role="left-chip"])
    )
    |> LazyHTML.attributes()
    |> Enum.map(&Map.new/1)
  end

  defp chip_attrs(node) do
    node
    |> LazyHTML.query(~s([data-role="left-chip"]))
    |> LazyHTML.attributes()
    |> Enum.map(&Map.new/1)
  end

  describe "after Mark Done (stage 4)" do
    test "unpassed gates carry Left chips, are never green or ticked; a passed gate has none",
         %{conn: conn, project: project} do
      task = in_review!(project, :with_e2e)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      _ = open_dialog(view)
      html = confirm(view)

      assert [%{"data-left-as" => "pending"} = pending] = chip_after(html, "pr_merged")
      assert [%{"data-left-as" => "failed"}] = chip_after(html, "ci_passed")
      assert [] = chip_after(html, "test_pass")
      refute pending["class"] =~ "bg-warning"
      refute Map.has_key?(pending, "tabindex")

      for kind <- ~w(pr_merged ci_passed) do
        b = badge(html, kind)
        [attrs] = b |> LazyHTML.attributes() |> Enum.map(&Map.new/1)
        refute attrs["class"] =~ "badge-success"
        assert b |> LazyHTML.query(".hero-check-circle") |> Enum.count() == 0
      end

      # The E2E row (running when left) carries a Left pending chip too.
      e2e_chips =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-role="e2e-behavior-validation"] [data-role="left-chip"]))
        |> LazyHTML.attributes()
        |> Enum.map(&Map.new/1)

      assert [%{"data-left-as" => "pending"}] = e2e_chips
      assert html =~ "Left pending"
      assert html =~ "Left failed"
    end

    test "the history line names the person and the task panel",
         %{conn: conn, writer: writer, project: project} do
      task = in_review!(project)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      _ = open_dialog(view)
      _ = confirm(view)

      [line] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-role="mark-done-history"]))
        |> Enum.map(&LazyHTML.text/1)

      assert line =~ "Marked done from the task panel by #{writer.name} · "
    end

    test "focus goes to the remounted Done badge (state 5)", %{conn: conn, project: project} do
      task = in_review!(project)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      refute has_element?(view, ~s(#task-status-badge-#{task.id}-in_review[phx-mounted]))
      _ = open_dialog(view)
      _ = confirm(view)

      done_badge = ~s(#task-status-badge-#{task.id}-done-focus[tabindex="-1"][phx-mounted])
      assert has_element?(view, done_badge)
    end

    test "a task completed through task_complete shows chips but no panel history line",
         %{conn: conn, project: project} do
      task = in_review!(project)
      agent_id = Ecto.UUID.generate()

      {:ok, _, _} = Tasks.complete_task(task, {:agent, agent_id}, via: "mcp_task_complete")
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      html = render(view)

      assert [%{"data-left-as" => "pending"}] = chip_after(html, "pr_merged")
      refute html =~ "mark-done-history"
      refute html =~ "Marked done from the task panel"
    end
  end

  describe "word names, wrapping and focus on close (stage 5)" do
    test "panel checks read as words and E2E rows as E2E case N",
         %{conn: conn, project: project} do
      task = in_review!(project, :with_e2e)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      labels =
        for kind <- ~w(test_pass pr_merged ci_passed) do
          view |> render() |> badge(kind) |> LazyHTML.text() |> String.trim()
        end

      assert labels == ["Tests", "Merge gate", "CI"]

      [e2e] =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-role="e2e-case-label"]))
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      assert e2e == "E2E case 1"
    end

    test "each Left chip sits inside its own check's wrapper", %{conn: conn, project: project} do
      task = in_review!(project)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      _ = open_dialog(view)
      html = confirm(view)

      for {kind, as} <- [{"pr_merged", "pending"}, {"ci_passed", "failed"}] do
        wrapper =
          html
          |> LazyHTML.from_fragment()
          |> LazyHTML.query(~s([data-role="stage-validation"]))
          |> Enum.filter(fn w ->
            Enum.count(LazyHTML.query(w, ~s([data-validation-kind="#{kind}"]))) == 1
          end)

        assert [w] = wrapper
        assert [%{"data-left-as" => ^as}] = chip_attrs(w)
      end
    end

    test "Keep, Close, Escape and the backdrop send focus back; marking does not",
         %{conn: conn, project: project} do
      task = in_review!(project)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      _ = open_dialog(view)

      keep = view |> element(~s([data-role="mark-done-keep"])) |> render()
      assert keep =~ "[data-role=mark-done-in-review-button]"
      assert keep =~ "[data-role=task-status-badge]"
      assert keep =~ "mark_done_close"

      assert has_element?(view, ~s(#mark-done-modal[phx-key="Escape"]))

      modal = view |> element("#mark-done-modal") |> render()
      [window_js] = Regex.run(~r/phx-window-keydown="([^"]*)"/, modal, capture: :all_but_first)
      assert window_js =~ "mark-done-in-review-button"
    end
  end

  describe "the confirm" do
    test "names each unpassed check, with Keep in review first and focused",
         %{conn: conn, project: project} do
      task = in_review!(project)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      html = open_dialog(view)

      assert html =~ "Mark done without finishing review?"

      assert html =~
               "Merge gate (pending) and CI (failed) haven&#39;t passed; they will show as Left pending or Left failed, marked by you."

      assert has_element?(view, ~s([role="dialog"][aria-modal="true"]))
      assert has_element?(view, ~s(#mark-done-keep[phx-mounted]))
      refute html =~ "The agent reviewing this task will be stopped."

      {keep_at, _} = :binary.match(html, "mark-done-keep")
      {confirm_at, _} = :binary.match(html, "mark-done-confirm")
      assert keep_at < confirm_at
    end

    test "says the reviewing agent will be stopped only while a review lease is live",
         %{conn: conn, project: project} do
      task = in_review!(project)
      review_lease!(task)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert open_dialog(view) =~ "The agent reviewing this task will be stopped."
    end

    test "with every check passed it asks plainly", %{conn: conn, project: project} do
      task = in_review!(project, :all_passed)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      html = open_dialog(view)

      assert html =~ "Mark this task done?"
      assert html =~ "All checks have passed."
    end

    test "Keep in review closes with nothing written", %{conn: conn, project: project} do
      task = in_review!(project)
      before = {transitions(task.id), validations(task.id)}
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      _ = open_dialog(view)

      view |> element(~s([data-role="mark-done-keep"])) |> render_click()

      refute has_element?(view, ~s([data-role="mark-done-dialog"]))
      assert {transitions(task.id), validations(task.id)} == before
      assert Repo.get!(Task, task.id).status == "in_review"
    end

    test "Mark Done completes the task with a task_panel row for the signed-in user",
         %{conn: conn, writer: writer, project: project} do
      task = in_review!(project)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      _ = open_dialog(view)
      _ = confirm(view)

      assert Repo.get!(Task, task.id).status == "done"

      row =
        task.id |> PhaseTransitions.list_for_task() |> Enum.find(&(&1.to_status == "done"))

      assert row.from_status == "in_review"
      assert row.via == "task_panel"
      assert row.actor_kind == "user"
      assert row.actor_id == writer.id

      # Gates are left, never passed.
      statuses = task.id |> validations() |> Enum.map(&elem(&1, 1)) |> Enum.sort()
      assert statuses == ~w(failed passed pending)

      refute has_element?(view, ~s([data-role="mark-done-dialog"]))
      refute has_element?(view, @button)
      assert :sys.get_state(view.pid).socket.assigns.flash["info"] == "Task marked done."
    end

    test "write permission lost under the open dialog: state 6, nothing written",
         %{conn: conn, writer: writer, project: project} do
      task = in_review!(project)
      before = {transitions(task.id), validations(task.id)}
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      _ = open_dialog(view)

      {:ok, _} = Grants.deny(%{principal: writer, permission: "tasks.write", resource: project})
      send(view.pid, {:access_changed, Ecto.UUID.generate()})
      _ = render(view)

      html = confirm(view)

      assert html =~ "Couldn&#39;t mark this task done. Nothing changed."
      assert has_element?(view, ~s([data-role="mark-done-dialog"]))
      assert has_element?(view, ~s(#mark-done-confirm-1[phx-mounted]))
      assert {transitions(task.id), validations(task.id)} == before
      assert Repo.get!(Task, task.id).status == "in_review"
    end

    test "a task that left review under the open dialog: state 7, nothing written",
         %{conn: conn, project: project} do
      task = in_review!(project)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      _ = open_dialog(view)

      # An agent returns the task while the dialog is open.
      set_status!(task, "in_progress")
      before = {transitions(task.id), validations(task.id)}

      html = confirm(view)

      assert html =~ "This task is no longer in review. It&#39;s now In Progress."
      assert has_element?(view, ~s([data-role="mark-done-status-changed"][tabindex="-1"]))
      assert has_element?(view, ~s([data-role="mark-done-close"]))
      refute has_element?(view, ~s([data-role="mark-done-confirm"]))
      assert {transitions(task.id), validations(task.id)} == before
      assert Repo.get!(Task, task.id).status == "in_progress"

      view |> element(~s([data-role="mark-done-close"])) |> render_click()
      refute has_element?(view, ~s([data-role="mark-done-dialog"]))
    end
  end
end
