defmodule Mix.Tasks.Platform.Tasks.PhaseSlotReportTest do
  @moduledoc """
  The `mix platform.tasks.phase_slot_report` wrapper (task 01a2350b stage 3):
  table and `--json` output over `Platform.Tasks.PhaseSlotReport`.
  Async: false because `Mix.shell/0` is process-global.
  """
  use Platform.DataCase, async: false

  alias Mix.Tasks.Platform.Tasks.PhaseSlotReport, as: ReportTask
  alias Platform.Repo
  alias Platform.Tasks

  @a "01900000-0000-7000-8000-0000000000a1"

  setup do
    {:ok, project} = Tasks.create_project(%{name: "PSRM #{System.unique_integer([:positive])}"})

    {:ok, task} = Tasks.create_task(%{project_id: project.id, title: "PSRM task"})

    task =
      task
      |> Ecto.Changeset.change(%{
        status: "blocked",
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{"planning" => %{"assignee_id" => @a, "assignee_type" => "agent"}}
      })
      |> Repo.update!()

    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)

    %{project: project, task: task}
  end

  test "prints a table and a count", %{project: project, task: task} do
    ReportTask.run(["--project-id", project.id])

    assert_received {:mix_shell, :info, [out]}
    assert out =~ task.id
    assert out =~ "execution,review"
    assert out =~ "open tasks with absent phase slots: 1"
  end

  test "--json emits machine output", %{project: project, task: task} do
    ReportTask.run(["--json", "--project-id", project.id])

    assert_received {:mix_shell, :info, [out]}
    decoded = Jason.decode!(out)

    assert decoded["count"] == 1
    assert [row] = decoded["tasks"]
    assert row["task_id"] == task.id
    assert row["absent_phases"] == ["execution", "review"]
    assert row["top_level"] == %{"assignee_id" => @a, "assignee_type" => "agent"}

    assert row["effective"]["review"] == %{
             "assignee_id" => @a,
             "assignee_type" => "agent",
             "source" => "task"
           }
  end

  # Review case 4 (task 01a2350b stage 4): `app.start` booted the whole
  # tree next to a running dev server and its task routers rewrote rows.
  test "starts only the Repo and its OTP deps, never the :platform application",
       %{project: project, task: task} do
    parent = self()
    recorder = fn step -> send(parent, {:started, step}) end

    ReportTask.run(["--project-id", project.id], recorder)

    started = collect_started([])

    assert started ==
             Enum.map(ReportTask.required_apps(), &{:app, &1}) ++ [{:repo, Platform.Repo}]

    refute {:app, :platform} in started
    refute Enum.any?(ReportTask.required_apps(), &(&1 in [:platform, :phoenix]))

    # The report still runs against the Repo alone.
    assert_received {:mix_shell, :info, [out]}
    assert out =~ task.id
  end

  test "the module source names no app.start (the full-tree boot it replaced)" do
    source = File.read!(ReportTask.module_info(:compile)[:source] |> to_string())
    refute source =~ ~s|Mix.Task.run("app.start")|
    refute source =~ "ensure_all_started(:platform)"
    refute source =~ ~s|@requirements ["app.start"]|
  end

  defp collect_started(acc) do
    receive do
      {:started, step} -> collect_started([step | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
