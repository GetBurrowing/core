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

  ## What it starts

  Only what the query needs: `app.config` (compile-time and runtime
  config), the `#{inspect(~w(crypto ssl postgrex ecto_sql)a)}` OTP apps and
  `Platform.Repo` (pool of 2). It does NOT start the `:platform`
  application, so no task router, lease manager or other supervisor boots
  next to a running server. The first version used `app.start`; on a dev
  node that booted the whole tree beside the live server and its routers
  rewrote planning-step fields on 4 rows (`updated_at` moved), although the
  report itself wrote nothing. Against a running node, the RPC form above
  remains the safest choice: it boots nothing.
  """

  use Mix.Task

  alias Platform.Tasks.PhaseSlotReport

  @shortdoc "Report open tasks with absent phase assignee slots (read-only; starts only the Repo)"

  @required_apps [:crypto, :ssl, :postgrex, :ecto_sql]

  @switches [json: :boolean, project_id: :string, org_id: :string]

  @impl Mix.Task
  def run(args), do: run(args, &start/1)

  @doc false
  # `starter` receives `{:app, app}` for each OTP app and `{:repo, repo}`
  # once; the test injects a recorder to pin that `:platform` never starts.
  def run(args, starter) when is_function(starter, 1) do
    {parsed, _rest, _invalid} = OptionParser.parse(args, strict: @switches)

    Mix.Task.run("app.config")
    Enum.each(@required_apps, &starter.({:app, &1}))
    starter.({:repo, Platform.Repo})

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

  @doc false
  def required_apps, do: @required_apps

  defp start({:app, app}) do
    {:ok, _} = Application.ensure_all_started(app)
    :ok
  end

  # Already running (a test, or a caller that started it) is fine.
  defp start({:repo, repo}) do
    case repo.start_link(pool_size: 2) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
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
