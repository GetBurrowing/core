defmodule Platform.AgentJobs.LockTest do
  @moduledoc """
  The row lock on a job, on real connections (task 01a2a5fc stage 2). In the
  SQL sandbox every process shares one connection, so nothing there can wait
  for a lock and the suite stays green without it.

  One side is held at the critical point: its transaction has ended a run and
  not committed. The other side then has to wait for it. Without the lock it
  reads the state from before, and holds back a report that nobody will post.

  Everything is committed for real, so the test deletes its rows, also when it
  fails.
  """
  use Platform.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.AgentJobs.{Job, Report, Run, Runs}
  alias Platform.Agents.Agent, as: AgentRow
  alias Platform.Chat.{Message, Space}
  alias Platform.Types.UUIDv7

  @now ~U[2027-01-11 12:00:00.000000Z]

  setup do
    n = System.unique_integer([:positive])
    ids = %{agent: UUIDv7.generate(), space: UUIDv7.generate(), job: UUIDv7.generate()}

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(a in AgentRow, where: a.id == ^ids.agent))
        Repo.delete_all(from(m in Message, where: m.space_id == ^ids.space))
        Repo.delete_all(from(s in Space, where: s.id == ^ids.space))
        # A posted message is audited, and other tests count the audit.
        Repo.delete_all(from(e in Platform.Audit.Event, where: e.resource_id == ^ids.space))
      end)
    end)

    unboxed(fn ->
      Repo.insert!(%AgentRow{id: ids.agent, slug: "lock-#{n}", name: "Lock #{n}"})
      Repo.insert!(%Space{id: ids.space, kind: "channel", name: "Lock #{n}", slug: "lock-#{n}"})

      Repo.insert!(%Job{
        id: ids.job,
        agent_id: ids.agent,
        space_id: ids.space,
        name: "Hourly",
        instructions: "Work",
        schedule: "0 * * * *",
        time_zone: "Etc/UTC",
        check_text: "Check",
        next_due_at: at(600)
      })
    end)

    ids
  end

  # A fresh process: the test process is allowed on the sandbox owner, so
  # `unboxed_run/2` from it would silently run inside the sandbox.
  defp unboxed(fun), do: fun |> unboxed_task() |> Task.await(30_000)
  defp unboxed_task(fun), do: Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end)

  defp at(minutes), do: DateTime.add(@now, minutes * 60, :second)

  defp run!(ids, minutes, fields) do
    run =
      struct!(
        %Run{
          id: UUIDv7.generate(),
          job_id: ids.job,
          agent_id: ids.agent,
          space_id: ids.space,
          job_name: "Hourly",
          due_at: at(minutes),
          start_by: at(minutes + 5)
        },
        fields
      )

    unboxed(fn -> Repo.insert!(run) end)
  end

  defp missed_an_hour_ago!(ids) do
    run!(ids, -60,
      status: "missed",
      finished_at: at(-55),
      report_state: "posted",
      report_message_id: UUIDv7.generate(),
      reported_at: at(-55)
    )
  end

  test "a run that ends while another is being ended waits for it, and sees its report", ids do
    missed_an_hour_ago!(ids)

    going =
      run!(ids, 0, status: "running", started_at: at(0), finish_by: at(60))

    overdue = run!(ids, 1, status: "due")
    test = self()

    # The pass has ended its run, and its transaction is open.
    passing =
      unboxed_task(fn ->
        Repo.transaction(fn ->
          {:ok, _} = Runs.finish(going.id, "passed", %{}, at(10))
          send(test, :ended)
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive :ended, 5_000

    # Ends only `overdue`. `now` is before every other deadline.
    missing = unboxed_task(fn -> Runs.expire(at(10)) end)
    assert Task.yield(missing, 700) == nil, "the second run did not wait for the job's lock"

    send(passing.pid, :commit)
    Task.await(passing, 5_000)
    assert [%Run{id: id} = ended] = Task.await(missing, 5_000)

    # The latest report is a passed one now, so this miss reports at once.
    assert id == overdue.id
    assert ended.report_state == "due"
  end

  test "a run whose window ends while the agent's other run is ending waits, and is not missed",
       ids do
    other = UUIDv7.generate()

    unboxed(fn ->
      Repo.insert!(%Job{
        id: other,
        agent_id: ids.agent,
        space_id: ids.space,
        name: "Daily",
        instructions: "Work",
        schedule: "0 2 * * *",
        time_zone: "Etc/UTC",
        check_text: "Check",
        next_due_at: at(600)
      })
    end)

    going = run!(ids, 0, status: "running", started_at: at(0), finish_by: at(60))
    waits = run!(ids, 0, job_id: other, status: "due", start_by: at(30))
    test = self()

    finishing =
      unboxed_task(fn ->
        Repo.transaction(fn ->
          {:ok, _} = Runs.finish(going.id, "passed", %{}, at(30))
          send(test, :ended)
          receive do: (:commit -> :ok)
        end)
      end)

    assert_receive :ended, 5_000
    expiring = unboxed_task(fn -> Runs.expire(at(30)) end)
    assert Task.yield(expiring, 700) == nil, "it did not wait for the run that is ending"

    send(finishing.pid, :commit)
    Task.await(finishing, 5_000)
    assert Task.await(expiring, 5_000) == []
    now = unboxed(fn -> Repo.get!(Run, waits.id) end)
    assert now.status == "due"
    assert now.start_by == at(60)
  end

  test "two nodes that post one report at the same moment leave one message", ids do
    for minutes <- 1..5 do
      run =
        run!(ids, minutes,
          status: "missed",
          cause: "not_known",
          finished_at: at(minutes),
          report_state: "due",
          report_message_id: UUIDv7.generate()
        )

      results =
        1..4
        |> Enum.map(fn _ -> unboxed_task(fn -> Report.post(run, at(minutes)) end) end)
        |> Task.await_many(30_000)

      assert Enum.uniq(results) == [{:ok, ids.space}]

      assert unboxed(fn ->
               Repo.aggregate(from(m in Message, where: m.space_id == ^ids.space), :count)
             end) == minutes
    end
  end
end
