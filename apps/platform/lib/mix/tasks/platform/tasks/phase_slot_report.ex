defmodule Mix.Tasks.Platform.Tasks.PhaseSlotReport do
  @moduledoc """
  Read-only report of open tasks whose per-phase assignee slots are absent,
  with who dispatch would use for each absent phase. See
  `Platform.Tasks.PhaseSlotReport` for the definitions.

  ## Usage

      mix platform.tasks.phase_slot_report
      mix platform.tasks.phase_slot_report --json
      mix platform.tasks.phase_slot_report --project-id <uuid> --org-id <uuid>

  A release has no Mix; call the module instead:

      bin/platform rpc 'Platform.Tasks.PhaseSlotReport.print()'

  It writes nothing to any task.
  """

  use Mix.Task

  alias Platform.Tasks.PhaseSlotReport

  @shortdoc "Report open tasks with absent phase assignee slots (read-only)"

  @switches [json: :boolean, project_id: :string, org_id: :string]

  @impl Mix.Task
  def run(args) do
    {parsed, _rest, _invalid} = OptionParser.parse(args, strict: @switches)

    Mix.Task.run("app.start")

    parsed |> report_opts() |> PhaseSlotReport.open_tasks_with_absent_slots() |> emit(parsed)
  end

  @doc false
  def report_opts(parsed) do
    Enum.flat_map([:project_id, :org_id], fn key ->
      case Keyword.get(parsed, key) do
        nil -> []
        value -> [{key, value}]
      end
    end)
  end

  defp emit(rows, parsed) do
    output =
      if parsed[:json] do
        Jason.encode!(
          %{count: length(rows), tasks: Enum.map(rows, &PhaseSlotReport.to_json_map/1)},
          pretty: true
        )
      else
        PhaseSlotReport.format_table(rows)
      end

    Mix.shell().info(output)
  end
end
