defmodule Platform.Tasks.PhaseSlotReport do
  @moduledoc """
  One-off, READ-ONLY report of open tasks whose per-phase assignee slots
  are absent (task 01a2350b stage 3).

  Since task 01a2350b stage 1, an agent flat assignee fills every absent
  slot on create and update. Rows written before that hold only the slot
  for the phase they were created in, so the task page and an operator
  reading `phase_assignees` saw nobody on execution and review while
  dispatch resolved the top-level assignee. This report lists those rows
  and, for each absent phase, who dispatch would use, so an operator can
  decide whether to fill them. It writes nothing: no fill, no backfill,
  no dispatch change.

  ## Definitions

    * **Open** — `status` in #{inspect(~w(planning in_progress in_review deploying blocked))}
      and not soft-deleted (`deleted_at` is nil).
    * **Absent** — for each of `planning`, `execution`, `review`: the key
      is missing from `phase_assignees`, or its value carries no binary
      `"assignee_id"` (a `nil` or a cleared `%{}` slot counts as absent).
    * **Effective** — `Platform.Tasks.resolve_phase_assignee/3` without a
      stack, the same resolution dispatch reads through
      `Platform.Tasks.assignee_for_phase/2`.

  ## Usage

  From a source checkout:

      mix platform.tasks.phase_slot_report
      mix platform.tasks.phase_slot_report --json
      mix platform.tasks.phase_slot_report --project-id <uuid> --org-id <uuid>

  A release has no Mix, so call the module through RPC:

      bin/platform rpc 'Platform.Tasks.PhaseSlotReport.print()'
      bin/platform rpc 'Platform.Tasks.PhaseSlotReport.print(project_id: "<uuid>")'

  Why not an MCP tool or a backfill: the ticket asks for a one-off report
  and forbids an automatic rewrite; a Mix task plus an RPC entry point adds
  no permanent surface.
  """

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{Project, Task}

  @open_statuses ~w(planning in_progress in_review deploying blocked)
  @phases ~w(planning execution review)

  @type row :: %{
          task_id: String.t(),
          title: String.t(),
          status: String.t(),
          project_id: String.t(),
          top_level: {String.t() | nil, String.t() | nil},
          absent_phases: [String.t()],
          effective: %{String.t() => map()}
        }

  @doc "The statuses this report treats as open."
  @spec open_statuses() :: [String.t()]
  def open_statuses, do: @open_statuses

  @doc """
  Returns one row per open task with at least one absent phase slot,
  oldest first. `opts`: `:org_id` (the owning project's org) and
  `:project_id`. Reads only.
  """
  @spec open_tasks_with_absent_slots(keyword()) :: [row()]
  def open_tasks_with_absent_slots(opts \\ []) do
    opts
    |> open_tasks_query()
    |> Repo.all()
    |> Enum.flat_map(fn task ->
      case absent_phases(task.phase_assignees) do
        [] -> []
        absent -> [to_row(task, absent)]
      end
    end)
  end

  @doc """
  Prints the report as a table followed by a count. Mix-free so it is
  callable from a release: `bin/platform rpc 'Platform.Tasks.PhaseSlotReport.print()'`.
  Takes the same opts as `open_tasks_with_absent_slots/1`.
  """
  @spec print(keyword()) :: :ok
  def print(opts \\ []) do
    opts |> open_tasks_with_absent_slots() |> format_table() |> IO.puts()
  end

  @doc "Renders rows as a plain-text table followed by a count line."
  @spec format_table([row()]) :: String.t()
  def format_table([]), do: "open tasks with absent phase slots: 0"

  def format_table(rows) do
    header = ["TASK", "STATUS", "TOP-LEVEL", "ABSENT", "EFFECTIVE", "TITLE"]

    cells =
      Enum.map(rows, fn row ->
        [
          row.task_id,
          row.status,
          format_assignee(row.top_level),
          Enum.join(row.absent_phases, ","),
          format_effective(row),
          row.title
        ]
      end)

    widths =
      [header | cells]
      |> Enum.map(fn line -> Enum.map(line, &String.length/1) end)
      |> Enum.zip_with(&Enum.max/1)
      |> Enum.map(&(&1 + 2))

    lines =
      Enum.map([header | cells], fn line ->
        line
        |> Enum.zip(widths)
        |> Enum.map_join(fn {value, width} -> String.pad_trailing(value, width) end)
        |> String.trim_trailing()
      end)

    Enum.join(lines ++ ["", "open tasks with absent phase slots: #{length(rows)}"], "\n")
  end

  @doc "A JSON-encodable projection of a row (tuples become maps)."
  @spec to_json_map(row()) :: map()
  def to_json_map(row) do
    {id, type} = row.top_level

    %{
      task_id: row.task_id,
      title: row.title,
      status: row.status,
      project_id: row.project_id,
      top_level: %{assignee_id: id, assignee_type: type},
      absent_phases: row.absent_phases,
      effective:
        Map.new(row.effective, fn {phase, eff} ->
          {phase, %{eff | source: Atom.to_string(eff.source)}}
        end)
    }
  end

  @doc false
  @spec absent_phases(term()) :: [String.t()]
  def absent_phases(phase_assignees) do
    slots = if is_map(phase_assignees), do: phase_assignees, else: %{}
    Enum.reject(@phases, fn phase -> present?(Map.get(slots, phase)) end)
  end

  defp present?(%{"assignee_id" => id}) when is_binary(id), do: true
  defp present?(_), do: false

  defp open_tasks_query(opts) do
    query =
      from(t in Task,
        where: t.status in ^@open_statuses,
        where: is_nil(t.deleted_at),
        order_by: [asc: t.inserted_at, asc: t.id]
      )

    query
    |> maybe_project(opts[:project_id])
    |> maybe_org(opts[:org_id])
  end

  defp maybe_project(query, nil), do: query
  defp maybe_project(query, project_id), do: where(query, [t], t.project_id == ^project_id)

  defp maybe_org(query, nil), do: query

  defp maybe_org(query, org_id) do
    from(t in query, join: p in Project, on: p.id == t.project_id, where: p.org_id == ^org_id)
  end

  defp to_row(%Task{} = task, absent) do
    %{
      task_id: task.id,
      title: task.title,
      status: task.status,
      project_id: task.project_id,
      top_level: {task.assignee_id, task.assignee_type},
      absent_phases: absent,
      effective: Map.new(absent, &{&1, Tasks.resolve_phase_assignee(task, &1)})
    }
  end

  defp format_assignee({nil, _}), do: "-"
  defp format_assignee({id, type}), do: "#{type || "agent"}:#{id}"

  defp format_effective(row) do
    Enum.map_join(row.absent_phases, " ", fn phase ->
      eff = Map.fetch!(row.effective, phase)
      "#{phase}=#{format_assignee({eff.assignee_id, eff.assignee_type})}(#{eff.source})"
    end)
  end
end
