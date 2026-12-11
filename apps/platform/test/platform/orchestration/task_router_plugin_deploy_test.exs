defmodule Platform.Orchestration.TaskRouterPluginDeployTest do
  @moduledoc """
  A failed plugin publish bounces the task (task 01a26674 stage 4). There is
  no plugin-specific bounce code: the publisher fails `test_pass`, the plan
  engine fails the deploy stage, and the existing `TaskRouter` arm moves the
  task from `deploying` back to `in_progress`. This proves that chain end to
  end with a plugin that defines a module outside its namespace.
  """

  use Platform.DataCase, async: false

  alias Platform.Deploy.Plugin, as: PluginDeploy
  alias Platform.Deploy.Plugin.LocalGitSource
  alias Platform.Orchestration.{ExecutionSpace, LeaseManager, TaskRouter}
  alias Platform.Plugins.Directory
  alias Platform.Plugins.Directory.Publisher
  alias Platform.Tasks
  alias Platform.Tasks.{StackDeployer, Validation}

  @slug "example/plugins"

  setup do
    repo = Platform.TestTemp.mkdir!("plugin-bounce")
    git!(repo, ["init", "-q"])

    previous = Application.get_env(:platform, LocalGitSource)
    Application.put_env(:platform, LocalGitSource, repos: %{@slug => repo})
    previous_enabled = Application.get_env(:platform, :plugin_publisher_enabled)
    Application.put_env(:platform, :plugin_publisher_enabled, true)

    {:ok, project} =
      Tasks.create_project(%{
        name: "Plugin bounce #{System.unique_integer([:positive])}",
        repo_url: "https://github.com/#{@slug}"
      })

    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "Publish the broken plugin",
        deploy_target: "production",
        deploy_target_config: %{"strategy" => "plugin", "name" => "broken"}
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved", version: 1})

    {:ok, stage} =
      Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "coding", description: "Code"})

    {:ok, _} = Tasks.create_validation(%{stage_id: stage.id, kind: "test_pass"})

    assignee = %{type: :federated, id: "runtime-plugin-#{System.unique_integer([:positive])}"}
    Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})

    on_exit(fn ->
      case Registry.lookup(Platform.Orchestration.Registry, task.id) do
        [{pid, _}] ->
          try do
            GenServer.stop(pid, :normal, 1_000)
          catch
            :exit, _ -> :ok
          end

        [] ->
          :ok
      end

      case :ets.info(:orchestration_lease_manager) do
        :undefined -> :ok
        _ -> LeaseManager.clear(task.id)
      end

      Application.put_env(:platform, :plugin_publisher_enabled, previous_enabled)

      if previous,
        do: Application.put_env(:platform, LocalGitSource, previous),
        else: Application.delete_env(:platform, LocalGitSource)

      File.rm_rf!(repo)
    end)

    %{repo: repo, task: task, plan: plan, assignee: assignee}
  end

  defp git!(repo, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", repo, "-c", "user.email=test@example.com", "-c", "user.name=test" | args],
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  defp write!(repo, rel, content) do
    path = Path.join(repo, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  test "a plugin publish refused by the namespace guard bounces deploying back to in_progress",
       %{repo: repo, task: task, plan: plan, assignee: assignee} do
    write!(repo, "plugins/broken/lib/broken/extension.ex", """
    defmodule Plugins.Broken.Extension do
      @behaviour Platform.Extension
      def version, do: "0.1.0"
    end
    """)

    write!(repo, "plugins/broken/lib/broken/helper.ex", "defmodule Broken.Helper do\nend\n")
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "-m", "broken"])
    git!(repo, ["branch", "-f", StackDeployer.member_branch_for(task), "HEAD"])

    {:ok, _pid} = TaskRouter.start_link(task_id: task.id, assignee: assignee)
    :ok = sync_router(task.id)

    {:ok, task} = Tasks.transition_task(task, "planning")
    {:ok, task} = Tasks.transition_task(task, "in_progress")
    {:ok, task} = Tasks.transition_task(task, "deploying")

    {:ok, deploy_stage} =
      Tasks.create_stage(%{plan_id: plan.id, position: 2, name: "Deploy: Plugin publish"})

    {:ok, test_pass} = Tasks.create_validation(%{stage_id: deploy_stage.id, kind: "test_pass"})

    deploy_stage =
      deploy_stage
      |> Ecto.Changeset.change(%{status: "running", started_at: DateTime.utc_now()})
      |> Repo.update!()

    strategy = %{
      "type" => "plugin",
      "repos" => [%{"slug" => @slug, "role" => "primary", "repo_url" => "", "ci" => "none"}]
    }

    {:ok, _publish} = PluginDeploy.enqueue(task, strategy, deploy_stage)
    assert [%{status: "failed", reason: "outside_namespace"}] = Publisher.run_once()

    assert %Validation{status: "failed", evidence: %{"reason" => "outside_namespace"}} =
             Repo.get!(Validation, test_pass.id)

    assert Repo.get!(Platform.Tasks.Stage, deploy_stage.id).status == "failed"

    :ok = sync_router(task.id)

    assert Tasks.get_task_detail(task.id).status == "in_progress"

    space = ExecutionSpace.find_by_task_id(task.id)
    messages = ExecutionSpace.list_messages_with_participants(space.id)

    assert Enum.any?(
             messages,
             &String.contains?(&1.content, "Stage failure bounced task back to in_progress")
           )

    assert Directory.list_versions("broken") == []
    assert Directory.current("broken") == nil
  end

  test "with the publisher off, a plugin deploy fails publisher_disabled and bounces",
       %{task: task, plan: plan, assignee: assignee} do
    Application.put_env(:platform, :plugin_publisher_enabled, false)

    {:ok, _pid} = TaskRouter.start_link(task_id: task.id, assignee: assignee)
    :ok = sync_router(task.id)

    {:ok, task} = Tasks.transition_task(task, "planning")
    {:ok, task} = Tasks.transition_task(task, "in_progress")
    {:ok, task} = Tasks.transition_task(task, "deploying")

    {:ok, deploy_stage} =
      Tasks.create_stage(%{plan_id: plan.id, position: 2, name: "Deploy: Plugin publish"})

    {:ok, test_pass} = Tasks.create_validation(%{stage_id: deploy_stage.id, kind: "test_pass"})

    deploy_stage =
      deploy_stage
      |> Ecto.Changeset.change(%{status: "running", started_at: DateTime.utc_now()})
      |> Repo.update!()

    strategy = %{"type" => "plugin", "repos" => [%{"slug" => @slug, "role" => "primary"}]}

    assert {:error, :publisher_disabled} = PluginDeploy.enqueue(task, strategy, deploy_stage)

    assert %Validation{status: "failed", evidence: %{"reason" => "publisher_disabled"}} =
             Repo.get!(Validation, test_pass.id)

    assert Repo.all(from(p in Platform.Plugins.Directory.Publish, where: p.task_id == ^task.id)) ==
             []

    :ok = sync_router(task.id)
    assert Tasks.get_task_detail(task.id).status == "in_progress"
  end
end
