defmodule Platform.Orchestration.ExecutionStatusTest do
  use Platform.DataCase, async: true
  alias Platform.{Repo, Tasks}
  alias Platform.Orchestration.{ExecutionLease, ExecutionStatus, RuntimeEvent}

  setup do
    {:ok, p} = Tasks.create_project(%{name: "Activity #{System.unique_integer([:positive])}"})

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "owner#{Ecto.UUID.generate()}@example.com",
        name: "Owner",
        oidc_sub: Ecto.UUID.generate()
      })

    runtime =
      Repo.insert!(%Platform.Agents.AgentRuntime{
        runtime_id: "owner-#{Ecto.UUID.generate()}",
        owner_user_id: user.id,
        display_name: "Status owner"
      })

    agent =
      Repo.insert!(%Platform.Agents.Agent{
        slug: "status-#{Ecto.UUID.generate()}",
        name: "Status owner",
        status: "active",
        runtime_id: runtime.id
      })

    task =
      Repo.insert!(%Tasks.Task{
        project_id: p.id,
        title: "Current task",
        status: "in_progress",
        assignee_id: agent.id,
        assignee_type: "agent"
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved", version: 1})

    {:ok, stage} =
      Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Build", status: "running"})

    now = ~U[2026-10-29 01:00:00.000000Z]
    %{task: task, stage: stage, now: now, runtime: runtime}
  end

  defp lease(ctx, attrs \\ %{}) do
    Repo.insert!(
      struct!(
        ExecutionLease,
        Map.merge(
          %{
            task_id: ctx.task.id,
            stage_id: ctx.stage.id,
            phase: "execution",
            runtime_id: ctx.runtime.runtime_id,
            status: "active",
            runtime_worker_ref: "worker1",
            started_at: ctx.now,
            last_progress_at: ctx.now,
            expires_at: DateTime.add(ctx.now, 600)
          },
          attrs
        )
      )
    )
  end

  test "ack alone and missing ownership never claim running", c do
    assert ExecutionStatus.load([c.task], c.now)[c.task.id].state == :unknown
    l = lease(c, %{last_progress_at: nil})

    Repo.insert!(%RuntimeEvent{
      task_id: c.task.id,
      lease_id: l.id,
      phase: "execution",
      runtime_id: c.runtime.runtime_id,
      event_type: "execution.acked",
      occurred_at: c.now,
      idempotency_key: Ecto.UUID.generate(),
      payload: %{"stage_id" => c.stage.id, "subagent_id" => "worker1"}
    })

    status = ExecutionStatus.load([c.task], c.now)[c.task.id]
    assert status.state == :unknown
    refute status.pulse?
  end

  test "120 second progress boundary and future progress fail closed", c do
    l = lease(c)
    assert ExecutionStatus.load([c.task], DateTime.add(c.now, 120))[c.task.id].state == :running
    assert ExecutionStatus.load([c.task], DateTime.add(c.now, 121))[c.task.id].state == :unknown
    assert ExecutionStatus.load([c.task], DateTime.add(c.now, -1))[c.task.id].state == :unknown
    Repo.update!(Ecto.Changeset.change(l, runtime_worker_ref: nil))
    assert ExecutionStatus.load([c.task], c.now)[c.task.id].state == :unknown
  end

  test "legacy human hold outranks fresh progress, ack and expired TTL", c do
    lease(c, %{
      status: "blocked",
      expires_at: DateTime.add(c.now, -100),
      block_reason: "approve plan",
      metadata: %{
        "needs_human" => true,
        "blocked_at" => DateTime.to_iso8601(DateTime.add(c.now, -50400))
      }
    })

    s = ExecutionStatus.load([c.task], c.now)[c.task.id]
    assert s.state == :human
    assert s.label == "Needs you: approve plan"
    assert s.elapsed == "14h"
    refute s.can_recheck?
    refute s.pulse?
  end

  test "typed dependency wait names dependency and stays waiting after completion", c do
    dep =
      Repo.insert!(%Tasks.Task{
        project_id: c.task.project_id,
        title: "Headline contract",
        status: "done"
      })

    lease(c, %{
      status: "blocked",
      metadata: %{
        "needs_human" => true,
        "wait_kind" => "dependency",
        "dependency_wait" => %{
          "dependencies" => [%{"task_id" => dep.id}],
          "state" => "exhausted",
          "reason" => "verification_failed"
        }
      }
    })

    s = ExecutionStatus.load([c.task], c.now)[c.task.id]
    assert s.state == :waiting
    assert s.label == "Waiting on: Headline contract"
    assert s.reason == "verification_failed"
    assert s.can_recheck?
  end

  test "old stage and wrong runtime signals are ignored", c do
    lease(c, %{
      stage_id: Ecto.UUID.generate(),
      status: "blocked",
      metadata: %{"needs_human" => true}
    })

    assert ExecutionStatus.load([c.task], c.now)[c.task.id].state == :unknown
  end

  test "unassigned active lease does not prove ownership", c do
    lease(c)
    task = Repo.update!(Ecto.Changeset.change(c.task, assignee_id: nil, assignee_type: nil))
    assert ExecutionStatus.load([task], c.now)[task.id].state == :unknown
  end

  test "matching terminal wins over recent lease progress", c do
    l = lease(c)

    Repo.insert!(%RuntimeEvent{
      task_id: c.task.id,
      lease_id: l.id,
      phase: "execution",
      runtime_id: c.runtime.runtime_id,
      event_type: "execution.finished",
      occurred_at: c.now,
      idempotency_key: Ecto.UUID.generate(),
      payload: %{"stage_id" => c.stage.id, "runtime_worker_ref" => "worker1"}
    })

    assert ExecutionStatus.load([c.task], c.now)[c.task.id].state == :unknown
  end

  describe "calculate/2" do
    test "works the state out from the rows and the clock, without the database", c do
      lease(c)
      snapshot = ExecutionStatus.read([c.task])
      Repo.delete_all(ExecutionLease)

      at = fn seconds ->
        ExecutionStatus.calculate(snapshot, DateTime.add(c.now, seconds))[c.task.id]
      end

      assert %{state: :running, elapsed: "12s", pulse?: true} = at.(12)
      assert %{state: :running, elapsed: "2m"} = at.(120)
      assert %{state: :unknown, label: "No activity", pulse?: false} = at.(121)
    end

    test "a lease past its time has ended, before anything writes that down", c do
      for status <- ~w(active blocked) do
        l = lease(c, %{status: status, block_reason: "waiting for a build"})
        snapshot = ExecutionStatus.read([c.task])

        reason = fn seconds ->
          ExecutionStatus.calculate(snapshot, DateTime.add(c.now, seconds))[c.task.id].reason
        end

        refute reason.(599) =~ "Worker ended"
        assert reason.(600) =~ "Worker ended"
        Repo.delete!(l)
      end
    end

    test "a task that isn't in progress has no entry", c do
      assert ExecutionStatus.read([%{c.task | status: "done"}]) == %{}
      assert ExecutionStatus.calculate(%{}, c.now) == %{}
    end
  end
end
