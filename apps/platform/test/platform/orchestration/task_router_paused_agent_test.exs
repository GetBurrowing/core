defmodule Platform.Orchestration.TaskRouterPausedAgentTest do
  @moduledoc """
  An agent the spending guard has paused can't react, so neither the no-ack alarm nor the
  safety net goes off during the pause (task 01a2ad97). Every "no alarm" here is followed
  by the same alarm going off once the agent has had its time again.
  """
  use Platform.DataCase, async: false

  import Platform.AgentGuardFixtures, only: [forget!: 1]
  import Platform.AgentUsageFixtures

  alias Platform.Hosting.{AgentGuard, AgentPause}
  alias Platform.Orchestration.{LeaseManager, TaskRouter}
  alias Platform.{Repo, Tasks, TenancyFixtures}

  @alarms ["execution.no_ack_timeout", "execution.safety_net_fired"]

  setup do
    previous = Application.fetch_env(:platform, AgentGuard)
    Application.delete_env(:platform, AgentGuard)
    link!()
    {agent, runtime} = metered_agent!(user!("owner"), "Ada")

    {:ok, project} =
      Tasks.create_project(%{name: "Paused #{System.unique_integer([:positive])}"})

    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "A big job",
        description: "Work of its own",
        deploy_target: "production"
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved", version: 1})

    {:ok, stage} =
      Tasks.create_stage(%{
        plan_id: plan.id,
        position: 1,
        name: "stage",
        description: "coding",
        status: "running",
        started_at: DateTime.utc_now()
      })

    {:ok, _} = Tasks.create_validation(%{stage_id: stage.id, kind: "test_pass"})
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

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

      LeaseManager.clear(task.id)
      forget!(agent)

      with {:ok, value} <- previous, do: Application.put_env(:platform, AgentGuard, value)
    end)

    Phoenix.PubSub.subscribe(Platform.PubSub, "tasks:board")
    assignee = %{type: :federated, id: runtime.runtime_id}
    {:ok, router} = TaskRouter.start_link(task_id: task.id, assignee: assignee)
    :ok = sync_router(task.id)
    %{agent: agent, task: task, router: router}
  end

  # The lease as if its work had been sent `minutes` ago, with both deadlines just past.
  defp overdue!(task, minutes) do
    now = DateTime.utc_now()

    lease = %{
      LeaseManager.get(task.id)
      | dispatched_at: DateTime.add(now, -minutes, :minute),
        no_ack_at: DateTime.add(now, -1, :second),
        safety_net_at: DateTime.add(now, -1, :second)
    }

    :ets.insert(:orchestration_lease_manager, {task.id, lease})
  end

  defp check(%{router: router, task: task}, timer) do
    send(router, timer)
    :ok = sync_router(task.id)
    alarms()
  end

  defp alarms(seen \\ []) do
    receive do
      {:runtime_event, %{event_type: type}} when type in @alarms -> alarms([type | seen])
      _ -> alarms(seen)
    after
      0 -> Enum.reverse(seen)
    end
  end

  # As if the pause had begun `minutes` ago.
  defp paused_since!(agent, minutes) do
    now = System.system_time(:millisecond)
    Application.put_env(:platform, AgentGuard, now_ms: fn -> now - minutes * 60_000 end)
    {:ok, _} = AgentGuard.trip(agent, "requests")
    Application.delete_env(:platform, AgentGuard)
    forget!(agent)
  end

  for {timer, alarm} <- [
        check_no_ack: "execution.no_ack_timeout",
        check_safety_net: "execution.safety_net_fired"
      ] do
    test "#{alarm}: not during a pause, nor right after it, and then as always", ctx do
      paused_since!(ctx.agent, 5)
      overdue!(ctx.task, 5)
      assert check(ctx, unquote(timer)) == []

      # Over a minute ago: the agent has only just gone on.
      {:ok, _} = AgentPause.resume(ctx.agent)
      paused_since!(ctx.agent, 11)
      :ok = AgentPause.finish(ctx.agent.id)
      assert check(ctx, unquote(timer)) == []

      {:ok, _} = AgentPause.resume(Repo.reload!(ctx.agent))
      metadata = Repo.reload!(ctx.agent).metadata
      usage = Map.delete(metadata["usage"], "last_pause")

      Repo.reload!(ctx.agent)
      |> Platform.Agents.Agent.changeset(%{metadata: Map.put(metadata, "usage", usage)})
      |> Repo.update!()

      assert check(ctx, unquote(timer)) == [unquote(alarm)]
    end

    test "#{alarm}: not while an admin has to act, nor right after the admin did", ctx do
      for minutes <- [170, 105] do
        paused_since!(ctx.agent, minutes)
        :ok = AgentPause.finish(ctx.agent.id)
        # Measured by a clock the next step does not use.
        forget!(ctx.agent)
      end

      {:ok, _} = AgentGuard.trip(ctx.agent, "requests")
      assert Repo.reload!(ctx.agent).metadata["usage"]["pause"]["step"] == 3
      overdue!(ctx.task, 90)
      Process.sleep(5)
      assert check(ctx, unquote(timer)) == []

      {:ok, _} = AgentGuard.resume(TenancyFixtures.root_admin!(), Repo.reload!(ctx.agent))
      assert check(ctx, unquote(timer)) == []
    end
  end
end
