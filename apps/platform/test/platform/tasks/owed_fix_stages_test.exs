defmodule Platform.Tasks.OwedFixStagesTest do
  @moduledoc """
  Task 01a19f54 stage 3: `Platform.Tasks.OwedFixStages`, the read-only
  selection and the boot sweep built on it.

  The driven cases (status exits, hold releases, watcher boots) live in
  `test/platform/orchestration/owed_fix_stage_catch_up_trigger_test.exs`.
  This file names the module, so it covers what only a direct call can show:
  what the selection lists, the sweep's log lines and double run, the
  sweep-acts-only-on-the-selection guarantee, and the SQL the assignee runs
  against a live install.

  ## Nothing-listed cases are paired

  Every "not listed" case flips ONE condition on a row that IS listed (U4),
  and where the condition can be flipped back with a raw write the test does
  so and shows the row listed again.
  """

  use Platform.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Platform.OwedFixStageFixtures

  alias Platform.Orchestration.{ExecutionLease, LeaseManager}
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.{BlockKind, OwedFixStages, Plan, ReviewFailureSettlement, Stage}

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Platform.Repo, {:shared, self()})

    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)

    context!()
  end

  # ── the selection ──────────────────────────────────────────────────────

  describe "selection: what is listed" do
    test "a stranded in_progress row, with every column the assignee's query prints", ctx do
      f = ctx |> stranded!(rounds_spent: 1) |> rewrite!(:in_progress) |> track()

      assert [row] = listed(f)

      assert row == %{
               task_id: f.task.id,
               title: f.task.title,
               status: "in_progress",
               blocked_cause_kind: nil,
               gate_stage_id: f.gate.id,
               review_round_count: 1,
               plan_id: f.plan.id,
               plan_version: Repo.get!(Plan, f.plan.id).version
             }
    end

    test "a stranded safety-net-blocked row", ctx do
      f = ctx |> stranded!() |> rewrite!(:safety_net) |> track()

      assert [row] = listed(f)
      assert row.status == "blocked"
      assert row.blocked_cause_kind == BlockKind.safety_net_kind()
      assert row.gate_stage_id == f.gate.id
    end

    test "the selection is a SELECT: listing changes nothing", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      before = {snapshot(f), Tasks.get_task_record(f.task.id).updated_at, leases(f)}

      assert [_] = listed(f)
      assert [_] = listed(f)

      assert {snapshot(f), Tasks.get_task_record(f.task.id).updated_at, leases(f)} == before
    end
  end

  describe "U7: selection never lists" do
    test "the 01a18d0a shape: 4 stages ending in a failed gate, closed as delivered", ctx do
      f = ctx |> stranded!(impl_stages: 3) |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f), "control: the same row IS listed while it is in_progress"

      rewrite!(f, status: "blocked")
      admin = Platform.TenancyFixtures.root_admin!()
      assert {:ok, %{status: "done"}} = Tasks.close_as_delivered(f.task.id, "abc1234", admin)
      before = snapshot(f)
      assert length(before.stages) == 4

      assert listed(f) == []
      assert_sweep_leaves!(f, before)
    end

    test "cancelled", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      rewrite!(f, status: "cancelled")
      before = snapshot(f)

      assert listed(f) == []
      assert_sweep_leaves!(f, before)
    end

    test "soft-deleted", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      rewrite!(f, deleted_at: DateTime.utc_now())
      before = snapshot(f)

      assert listed(f) == []
      assert_sweep_leaves!(f, before)
    end

    test "a failed gate on a superseded plan while the current plan is clean", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      set_plan_status!(f, "superseded")
      {:ok, current} = Tasks.create_plan(%{task_id: f.task.id, status: "approved", version: 2})
      {:ok, stage} = Tasks.create_stage(%{plan_id: current.id, position: 1, name: "Rebuild"})
      {:ok, running} = Tasks.transition_stage(stage, "running")
      {:ok, _passed} = Tasks.transition_stage(running, "passed")
      assert Tasks.current_plan(f.task.id).id == current.id

      before = snapshot(f)
      assert listed(f) == []
      assert_sweep_leaves!(f, before)

      # Flip it back: with the failed gate's plan current again, it is listed.
      Repo.delete_all(from(s in Stage, where: s.plan_id == ^current.id))
      Repo.delete_all(from(p in Plan, where: p.id == ^current.id))
      set_plan_status!(f, "approved")
      assert [_] = listed(f)
    end

    test "a failed gate on an OLDER approved plan under a newer approved plan", ctx do
      # The superseded case above is excluded by the plan's status alone.
      # This one has two approved plans, so only "the current plan is the
      # highest version" keeps the older gate out.
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      {:ok, newer} = Tasks.create_plan(%{task_id: f.task.id, status: "approved", version: 2})
      {:ok, stage} = Tasks.create_stage(%{plan_id: newer.id, position: 1, name: "Rebuild"})
      {:ok, running} = Tasks.transition_stage(stage, "running")
      {:ok, _passed} = Tasks.transition_stage(running, "passed")

      assert Repo.get!(Plan, f.plan.id).status == "approved"
      assert Tasks.current_plan(f.task.id).id == newer.id

      before = snapshot(f)
      assert listed(f) == []
      assert_sweep_leaves!(f, before)

      Repo.update_all(from(p in Plan, where: p.id == ^newer.id), set: [status: "draft"])
      assert [_] = listed(f)
    end

    test "every other status", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      for status <- ~w(backlog planning in_review deploying done cancelled stack_pending) do
        rewrite!(f, status: status)
        assert listed(f) == [], "a #{status} task must not be listed"
      end

      rewrite!(f, :in_progress)
      assert [_] = listed(f)
    end
  end

  describe "U8: selection skips" do
    test "blocked with no cause, and blocked with another cause", ctx do
      f = ctx |> stranded!() |> track()
      assert listed(f) == []

      rewrite!(f, :safety_net)
      assert [_] = listed(f), "control: the same row with a safety-net cause IS listed"

      cause = %{"kind" => "execution.no_ack_timeout", "stage_id" => f.gate.id}
      rewrite!(f, metadata: %{"blocked_cause" => cause})
      assert listed(f) == []
    end

    test "safety-net blocked with an open needs_human hold on the gate", ctx do
      f = ctx |> build!(block: :safety_net, hold: true) |> track()
      fail_gate!(f, genuine())
      before = snapshot(f)

      assert listed(f) == []
      assert_sweep_leaves!(f, before)
      assert open_hold?(f)

      # Flip it: with the hold row gone, the same row is listed.
      Repo.delete_all(from(l in ExecutionLease, where: l.task_id == ^f.task.id))
      assert [_] = listed(f)
    end

    test "a dispatch-paused project", ctx do
      {:ok, paused} = Tasks.create_project(%{name: "Paused #{System.unique_integer()}"})
      f = ctx |> stranded!(project: paused) |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      {:ok, paused} = Tasks.update_project(paused, %{dispatch_paused: true})
      assert listed(f) == []

      {:ok, _} = Tasks.update_project(paused, %{dispatch_paused: false})
      assert [_] = listed(f)
    end

    test "a task that is not assigned to an agent, and a quarantined task", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      rewrite!(f, assignee_type: "user")
      assert listed(f) == []

      rewrite!(f, assignee_type: "agent", assignee_id: nil)
      assert listed(f) == []

      rewrite!(f, assignee_id: ctx.agent.id, trust: "quarantined")
      assert listed(f) == []

      rewrite!(f, trust: "trusted")
      assert [_] = listed(f)
    end

    test "a task with a pending or a running stage", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      {:ok, queued} =
        Tasks.create_stage(%{plan_id: f.plan.id, position: 3, name: "Already queued"})

      assert listed(f) == []

      {:ok, _running} = Tasks.transition_stage(queued, "running")
      assert listed(f) == []
    end

    test "a fix stage positioned after the failed gate", ctx do
      f = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      {:ok, later} =
        Tasks.create_stage(%{
          plan_id: f.plan.id,
          position: 3,
          name: Tasks.PlanEngine.remediation_stage_name()
        })

      {:ok, running} = Tasks.transition_stage(later, "running")
      {:ok, _passed} = Tasks.transition_stage(running, "passed")

      assert listed(f) == []
    end

    test "a task whose gate passed, and a failed stage that hosts no behavioural case", ctx do
      f = ctx |> build!(block: :none) |> track()

      for v <- f.validations do
        {:ok, _} =
          Tasks.PlanEngine.evaluate_validation(v.id, %{
            status: "passed",
            evaluated_by: "test",
            evidence: %{"observed" => "held"}
          })
      end

      assert Repo.get!(Stage, f.gate.id).status == "passed"
      assert listed(f) == []

      g = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      assert [_] = listed(g)

      Repo.update_all(
        from(v in Platform.Tasks.Validation, where: v.stage_id == ^g.gate.id),
        set: [kind: "test_pass"]
      )

      assert listed(g) == []
    end
  end

  # ── U4: the sweep ──────────────────────────────────────────────────────

  describe "U4: sweep" do
    test "settles a listed row once, logs it, and a second sweep acts on zero", ctx do
      f = ctx |> stranded!(rounds_spent: 1) |> rewrite!(:in_progress) |> track()
      assert [_] = listed(f)

      {result, log} = with_log(fn -> OwedFixStages.sweep() end)

      assert f.task.id in result.task_ids
      assert [%{status: "running"}] = remediation_stages(f)
      assert rounds(f) == 2

      assert log =~
               "[OwedFixStages] boot sweep: task #{f.task.id} gate #{f.gate.id} " <>
                 "review_round_count 1 -> 2"

      assert log =~
               ~r/\[OwedFixStages\] boot sweep: acted on #{result.acted} task\(s\), \d+ listed/

      assert result.acted >= 1
      assert listed(f) == []

      {second, log} = with_log(fn -> OwedFixStages.sweep() end)

      assert second == %{listed: 0, acted: 0, task_ids: []}
      assert log =~ "[OwedFixStages] boot sweep: acted on 0 task(s), 0 listed"
      refute log =~ "review_round_count"

      assert [%{status: "running"}] = remediation_stages(f)
      assert rounds(f) == 2
    end

    test "a safety-net-blocked row: unblocked, one fix stage, one round", ctx do
      f = ctx |> stranded!() |> rewrite!(:safety_net) |> track()

      result = OwedFixStages.sweep()

      assert f.task.id in result.task_ids
      assert status(f) == "in_progress"
      assert [%{status: "running"}] = remediation_stages(f)
      assert rounds(f) == 1
      assert OwedFixStages.sweep().acted == 0
    end

    test "at the bound it re-plans, and logs the count before and after", ctx do
      bound = Tasks.max_review_rounds()
      f = ctx |> stranded!(rounds_spent: bound - 1) |> rewrite!(:in_progress) |> track()

      {result, log} = with_log(fn -> OwedFixStages.sweep() end)

      assert f.task.id in result.task_ids
      assert status(f) == "planning"
      assert remediation_stages(f) == []
      assert Repo.get!(Plan, f.plan.id).status == "superseded"
      assert log =~ "gate #{f.gate.id} review_round_count #{bound - 1} -> #{bound}"
      assert OwedFixStages.sweep().acted == 0
    end
  end

  # ── U5 ─────────────────────────────────────────────────────────────────

  describe "U5: every failed case could_not_evaluate" do
    test "not listed, and the sweep and a direct catch-up write nothing", ctx do
      f =
        ctx
        |> stranded!(evidence: unrunnable(), fail: :all)
        |> rewrite!(:in_progress)
        |> track()

      before = snapshot(f)
      updated_at = Tasks.get_task_record(f.task.id).updated_at

      assert listed(f) == []
      assert OwedFixStages.sweep().acted == 0
      assert [{:unrunnable, _reason}] = OwedFixStages.catch_up_task(f.task.id)
      assert {:unrunnable, _} = ReviewFailureSettlement.settle(f.gate.id, trigger: :catch_up)

      assert snapshot(f) == before
      assert Tasks.get_task_record(f.task.id).updated_at == updated_at
      assert blocked_events(f) == []

      # CONTROL: the same row with one genuine verdict IS listed.
      [first | _] = f.validations

      Repo.update_all(
        from(v in Platform.Tasks.Validation, where: v.id == ^first.id),
        set: [evidence: genuine()]
      )

      assert [_] = listed(f)
    end
  end

  # ── U3 ─────────────────────────────────────────────────────────────────

  describe "U3: two triggers for one task" do
    test "in sequence: the unblock, then the sweep, then a direct call", ctx do
      f = ctx |> stranded!() |> track()

      assert {:ok, _} =
               Tasks.transition_task(
                 Tasks.get_task_record(f.task.id),
                 "in_progress",
                 {:agent, ctx.agent.id}
               )

      assert [%{status: "running"}] = remediation_stages(f)
      assert rounds(f) == 1

      assert OwedFixStages.sweep().acted == 0
      assert OwedFixStages.catch_up_task(f.task.id) == []
      assert {:noop, _} = ReviewFailureSettlement.settle(f.gate.id, trigger: :catch_up)

      assert [%{status: "running"}] = remediation_stages(f)
      assert rounds(f) == 1
    end

    test "concurrently: the unblock, the sweep and two direct calls, released together", ctx do
      for round <- 1..5 do
        f = ctx |> stranded!() |> track()
        record = Tasks.get_task_record(f.task.id)

        jobs = [
          fn -> Tasks.transition_task(record, "in_progress", {:agent, ctx.agent.id}) end,
          fn -> OwedFixStages.sweep() end,
          fn -> ReviewFailureSettlement.settle(f.gate.id, trigger: :catch_up) end,
          fn -> OwedFixStages.catch_up_task(f.task.id) end
        ]

        tasks =
          for job <- Enum.shuffle(jobs) do
            Elixir.Task.async(fn ->
              receive do
                :go -> job.()
              end
            end)
          end

        Enum.each(tasks, &send(&1.pid, :go))
        _ = Elixir.Task.await_many(tasks, 15_000)

        # Whatever the interleaving left behind, one more sweep finishes it.
        _ = OwedFixStages.sweep()

        assert length(remediation_stages(f)) == 1, "round #{round}"
        assert rounds(f) == 1, "round #{round}"
        assert status(f) == "in_progress", "round #{round}"
      end
    end
  end

  # ── U9 ─────────────────────────────────────────────────────────────────

  describe "U9: the sweep acts only on what the selection returned" do
    test "a row the settlement WOULD settle, but the selection does not list, is untouched",
         ctx do
      {:ok, paused} = Tasks.create_project(%{name: "Paused #{System.unique_integer()}"})
      excluded = ctx |> stranded!(project: paused) |> rewrite!(:in_progress) |> track()
      {:ok, _} = Tasks.update_project(paused, %{dispatch_paused: true})

      included = ctx |> stranded!() |> rewrite!(:in_progress) |> track()

      listed_ids = MapSet.new(OwedFixStages.list(), & &1.task_id)
      assert included.task.id in listed_ids
      refute excluded.task.id in listed_ids

      before = snapshot(excluded)
      result = OwedFixStages.sweep()

      assert MapSet.subset?(MapSet.new(result.task_ids), listed_ids),
             "the sweep acted on a task the selection did not return"

      assert included.task.id in result.task_ids
      assert snapshot(excluded) == before

      # The selection, not the settlement, is what kept the sweep off it:
      # called directly, the settlement settles this row.
      assert {:remediated, _stage, 1} =
               ReviewFailureSettlement.settle(excluded.gate.id, trigger: :catch_up)
    end
  end

  # ── E ──────────────────────────────────────────────────────────────────

  describe "E: an OLDER needs_human hold with a NEWER live lease on the same gate stage" do
    test "PINNED: the selection skips it (any open hold); a direct settle bypasses it", ctx do
      f = ctx |> build!(block: :safety_net, hold: true) |> track()
      fail_gate!(f, genuine())
      assert_nothing_opened!(f)

      newer_active_lease!(f)

      assert hold_row_open?(f)

      refute BlockKind.needs_human_hold?(f.task.id, f.gate.id),
             "BlockKind reads the newest live lease on the stage, which is not the hold"

      # The sweep's selection excludes a task with ANY open hold row.
      before = snapshot(f)
      assert listed(f) == []
      assert_sweep_leaves!(f, before)

      # The settlement reads only the newest lease, so it does not see the
      # hold: the task leaves `blocked` and the fix stage opens while the
      # needs_human hold row is still open.
      assert {:remediated, _stage, 1} =
               ReviewFailureSettlement.settle(f.gate.id, trigger: :catch_up)

      assert hold_row_open?(f)
      assert status(f) == "in_progress"
    end
  end

  # ── the SQL the assignee runs against a live install ───────────────────

  describe "the self-contained query" do
    test "SQL generated from selection_query/0 returns the same rows as the function", ctx do
      in_progress = ctx |> stranded!() |> rewrite!(:in_progress) |> track()
      safety_net = ctx |> stranded!() |> rewrite!(:safety_net) |> track()
      _person_blocked = ctx |> stranded!() |> track()
      held = ctx |> build!(block: :safety_net, hold: true) |> track()
      fail_gate!(held, genuine())

      unrunnable =
        ctx
        |> stranded!(evidence: unrunnable(), fail: :all)
        |> rewrite!(:in_progress)
        |> track()

      {sql, params} = Ecto.Adapters.SQL.to_sql(:all, Repo, OwedFixStages.selection_query())

      IO.puts("\n[01a19f54 SQL BEGIN]\n#{sql}\n[01a19f54 SQL PARAMS] #{inspect(params)}")
      IO.puts("[01a19f54 SQL END]")

      refute sql =~ ~r/\b(insert|update|delete)\b/i

      %{columns: columns, rows: rows} = Repo.query!(sql, params)
      IO.puts("[01a19f54 SQL COLUMNS] #{inspect(columns)}")
      assert length(columns) == 8

      from_sql = MapSet.new(rows, fn [task_id | _] -> Ecto.UUID.load!(task_id) end)
      from_query = MapSet.new(Repo.all(OwedFixStages.selection_query()), & &1.task_id)
      assert from_sql == from_query

      # The query lists the could-not-evaluate row; `list/0` drops it.
      assert MapSet.subset?(
               MapSet.new([in_progress.task.id, safety_net.task.id, unrunnable.task.id]),
               from_query
             )

      listed_ids = MapSet.new(OwedFixStages.list(), & &1.task_id)
      assert in_progress.task.id in listed_ids
      assert safety_net.task.id in listed_ids
      refute unrunnable.task.id in listed_ids
      refute held.task.id in from_query
    end
  end

  # The two pasteable rpc snippets the assignee runs against a live install
  # live in `test/support/fixtures/owed_fix_stages/`. They are evaluated here
  # exactly as posted, so what was posted is what was tested.
  describe "the pasteable snippets" do
    @snippets Path.expand("../../support/fixtures/owed_fix_stages", __DIR__)

    test "both print the same rows and total, and the embedded SQL is the function's", ctx do
      in_progress = ctx |> stranded!(rounds_spent: 1) |> rewrite!(:in_progress) |> track()
      safety_net = ctx |> stranded!() |> rewrite!(:safety_net) |> track()
      _person_blocked = ctx |> stranded!() |> track()

      unrunnable =
        ctx
        |> stranded!(evidence: unrunnable(), fail: :all)
        |> rewrite!(:in_progress)
        |> track()

      self_contained = File.read!(Path.join(@snippets, "list_self_contained.exs"))
      via_function = File.read!(Path.join(@snippets, "list_via_function.exs"))

      {sql, params} = Ecto.Adapters.SQL.to_sql(:all, Repo, OwedFixStages.selection_query())
      assert self_contained =~ sql, "the posted SQL is stale: regenerate it from the function"
      assert self_contained =~ inspect(params)
      refute self_contained =~ "OwedFixStages"

      from_function = ExUnit.CaptureIO.capture_io(fn -> Code.eval_string(via_function) end)

      # LAST: the snippet turns the enclosing transaction read-only, which
      # under the sandbox is the whole test.
      from_sql = ExUnit.CaptureIO.capture_io(fn -> Code.eval_string(self_contained) end)

      assert from_sql == from_function
      assert from_function =~ "TOTAL: 2"
      assert from_function =~ "#{in_progress.task.id} | Owed fix"
      assert from_function =~ "| in_progress | - | #{in_progress.gate.id} | 1 | v"

      assert from_function =~
               "| blocked | execution.safety_net_fired | #{safety_net.gate.id} | 0 | v"

      refute from_function =~ unrunnable.task.id
    end
  end

  # ── helpers ────────────────────────────────────────────────────────────

  # The rows the selection lists for this fixture's task. Other tests' rows
  # cannot be here (sandbox), but filtering keeps each assertion about ONE row.
  defp listed(f), do: Enum.filter(OwedFixStages.list(), &(&1.task_id == f.task.id))

  defp assert_sweep_leaves!(f, before) do
    result = OwedFixStages.sweep()
    refute f.task.id in result.task_ids
    assert snapshot(f) == before
  end

  defp set_plan_status!(f, status) do
    {1, _} = Repo.update_all(from(p in Plan, where: p.id == ^f.plan.id), set: [status: status])
    :ok
  end

  defp leases(f) do
    Repo.all(
      from(l in ExecutionLease,
        where: l.task_id == ^f.task.id,
        order_by: l.inserted_at,
        select: {l.id, l.status, l.updated_at}
      )
    )
  end

  defp track(f) do
    task_id = f.task.id

    on_exit(fn ->
      stop_router(task_id)

      case :ets.info(:orchestration_lease_manager) do
        :undefined -> :ok
        _ -> LeaseManager.clear(task_id)
      end
    end)

    f
  end
end
