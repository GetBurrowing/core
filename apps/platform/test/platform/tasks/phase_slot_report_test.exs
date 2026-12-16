defmodule Platform.Tasks.PhaseSlotReportTest do
  @moduledoc """
  `Platform.Tasks.PhaseSlotReport` is the read-only list of open tasks with
  absent phase slots (task 01a2350b stage 3). Fixtures are written with a
  bare changeset, bypassing the task writers, so each row holds exactly the
  `phase_assignees` shape under test (the writers would fill slots since
  stage 1).
  """
  use Platform.DataCase, async: true

  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.PhaseSlotReport
  alias Platform.Tasks.Task, as: TaskSchema

  @a "01900000-0000-7000-8000-0000000000a1"
  @b "01900000-0000-7000-8000-0000000000b2"

  defp entry(id), do: %{"assignee_id" => id, "assignee_type" => "agent"}

  defp project! do
    {:ok, project} = Tasks.create_project(%{name: "PSR #{System.unique_integer([:positive])}"})
    project
  end

  defp task!(project, fields) do
    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "PSR task #{System.unique_integer([:positive])}"
      })

    task
    |> Ecto.Changeset.change(fields)
    |> Repo.update!()
  end

  setup do
    project = project!()

    only_planning =
      task!(project, %{
        status: "in_progress",
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(@a)}
      })

    all_three =
      task!(project, %{
        status: "planning",
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{
          "planning" => entry(@a),
          "execution" => entry(@a),
          "review" => entry(@b)
        }
      })

    done_only_planning =
      task!(project, %{
        status: "done",
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(@a)}
      })

    cleared_review =
      task!(project, %{
        status: "in_review",
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{
          "planning" => entry(@a),
          "execution" => entry(@b),
          "review" => %{}
        }
      })

    deleted_only_planning =
      task!(project, %{
        status: "in_progress",
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(@a)},
        deleted_at: DateTime.utc_now()
      })

    %{
      project: project,
      only_planning: only_planning,
      deleted_only_planning: deleted_only_planning,
      all_three: all_three,
      done_only_planning: done_only_planning,
      cleared_review: cleared_review
    }
  end

  defp report(project), do: PhaseSlotReport.open_tasks_with_absent_slots(project_id: project.id)

  defp row_for(rows, task), do: Enum.find(rows, &(&1.task_id == task.id))

  test "open task with only planning is listed: absent [execution, review], effective = top-level",
       %{project: project, only_planning: task} do
    row = report(project) |> row_for(task)

    assert row.status == "in_progress"
    assert row.top_level == {@a, "agent"}
    assert row.absent_phases == ["execution", "review"]

    assert row.effective == %{
             "execution" => %{assignee_id: @a, assignee_type: "agent", source: :task},
             "review" => %{assignee_id: @a, assignee_type: "agent", source: :task}
           }

    for phase <- row.absent_phases do
      assert Tasks.assignee_for_phase(task, phase) == {@a, "agent"}
    end
  end

  test "open task with all three slots is not listed", %{project: project, all_three: task} do
    refute report(project) |> row_for(task)
  end

  test "done task with only planning is not listed",
       %{project: project, done_only_planning: task} do
    refute report(project) |> row_for(task)
  end

  test "soft-deleted open task with only planning is not listed",
       %{project: project, deleted_only_planning: task} do
    refute report(project) |> row_for(task)
  end

  test "open task with a %{} review slot is listed with review absent",
       %{project: project, cleared_review: task} do
    row = report(project) |> row_for(task)

    assert row.absent_phases == ["review"]

    assert row.effective == %{
             "review" => %{assignee_id: @a, assignee_type: "agent", source: :task}
           }
  end

  test "exactly the two expected rows are listed for the project", %{
    project: project,
    only_planning: only_planning,
    cleared_review: cleared_review
  } do
    assert report(project) |> Enum.map(& &1.task_id) |> Enum.sort() ==
             Enum.sort([only_planning.id, cleared_review.id])
  end

  test "the report performs no writes", %{project: project} do
    before = snapshot(project)
    _ = report(project)
    _ = ExUnit.CaptureIO.capture_io(fn -> PhaseSlotReport.print(project_id: project.id) end)
    assert snapshot(project) == before
  end

  test "org_id scopes through the owning project", %{project: project, only_planning: task} do
    assert PhaseSlotReport.open_tasks_with_absent_slots(org_id: project.org_id) |> row_for(task)

    other_org = Ecto.UUID.generate()
    assert PhaseSlotReport.open_tasks_with_absent_slots(org_id: other_org) == []
  end

  test "a nil slot and a slot without a binary assignee_id are absent" do
    assert PhaseSlotReport.absent_phases(%{
             "planning" => entry(@a),
             "execution" => nil,
             "review" => %{"assignee_id" => 7}
           }) == ["execution", "review"]

    assert PhaseSlotReport.absent_phases(nil) == ["planning", "execution", "review"]
  end

  test "print/1 renders a table with the count", %{project: project, only_planning: task} do
    out = ExUnit.CaptureIO.capture_io(fn -> PhaseSlotReport.print(project_id: project.id) end)

    assert out =~ task.id
    assert out =~ "execution=agent:#{@a}(task)"
    assert out =~ "open tasks with absent phase slots: 2"
  end

  defp snapshot(project) do
    import Ecto.Query

    from(t in TaskSchema,
      where: t.project_id == ^project.id,
      order_by: t.id,
      select: {t.id, t.updated_at, t.phase_assignees, t.assignee_id, t.status}
    )
    |> Repo.all()
  end
end
