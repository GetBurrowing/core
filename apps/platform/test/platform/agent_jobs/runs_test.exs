defmodule Platform.AgentJobs.RunsTest do
  @moduledoc """
  Runs of timed jobs and the ticker (task 01a2a5fc stage 1). Every ticker is
  started with `tick_ms: :manual`, every tick names its `now`, and the
  dispatcher and reporter are stand-ins: the dispatcher starts nothing unless
  a test says so, the reporter notes each report and marks it posted.
  """
  use Platform.DataCase, async: false

  import Platform.AgentJobFixtures

  alias Platform.AgentJobs
  alias Platform.AgentJobs.{Job, Run, Runs, Ticker}
  alias Platform.Agents.Agent, as: AgentRow

  # A Monday.
  @now ~U[2027-01-11 12:00:00.000000Z]

  setup do
    ctx = agent_with_space!()
    Map.put(ctx, :me, {:agent, ctx.agent.id})
  end

  defp at(minutes, from \\ @now), do: DateTime.add(from, minutes * 60, :second)

  defp ticker(id \\ :agent_jobs_ticker_test, opts \\ []) do
    test = self()

    reporter = fn run, now ->
      if Runs.reported(run.id, run.space_id, now), do: send(test, {:report, run})
    end

    dispatcher = fn run, _now -> send(test, {:wake, run.id}) end

    start_supervised!(
      {Ticker,
       Keyword.merge(
         [name: id, tick_ms: :manual, dispatcher: dispatcher, reporter: reporter],
         opts
       )},
      id: id
    )
  end

  defp reports do
    receive do
      {:report, run} -> [run | reports()]
    after
      0 -> []
    end
  end

  defp runs(job), do: job.id |> Runs.list(1_000) |> Enum.reverse()
  defp job(job), do: Repo.reload!(job)

  # One due time that the agent starts and ends with `status`.
  defp ended_run!(job, status, attrs \\ %{}) do
    due = job(job).next_due_at
    {:ok, %Run{status: "due"} = run} = Runs.claim(job.id, due)
    {:ok, _} = Runs.start(run.id, due)
    {:ok, run} = Runs.finish(run.id, status, attrs, at(1, due))
    run
  end

  describe "claiming" do
    test "two tickers claim one due time once", ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)
      due = job.next_due_at
      tickers = [ticker(:agent_jobs_one), ticker(:agent_jobs_two)]

      claimed =
        tickers
        |> Enum.map(fn t -> Task.async(fn -> Ticker.tick(t, now: due).claimed end) end)
        |> Enum.flat_map(&Task.await(&1, 30_000))

      assert [%Run{status: "due", late: false} = run] = claimed

      # A ticker that still has the old view of the job.
      Repo.update_all(Job, set: [next_due_at: due])
      assert Runs.claim(job.id, due) == :none

      assert runs(job) == [Repo.reload!(run)]
      assert run.due_at == due
      assert run.start_by == at(30, due)
      assert run.job_name == job.name
      assert run.space_id == ctx.space.id
      assert job(job).next_due_at == at(60, due)
    end

    test "nothing is claimed before the due time, or for a paused job", ctx do
      job = job!(ctx, %{}, @now)
      assert Runs.claim(job.id, at(-1, job.next_due_at)) == :none
      {:ok, _} = AgentJobs.pause(ctx.me, job.id)
      assert Runs.claim(job.id, job.next_due_at) == :none
      assert runs(job) == []
    end

    test "the previous run still going makes the next one missed", ctx do
      job = job!(ctx, %{schedule: "0 * * * *", finish_within_min: 90}, @now)
      {:ok, first} = Runs.claim(job.id, job.next_due_at)
      {:ok, _} = Runs.start(first.id, job.next_due_at)

      assert {:ok, %Run{status: "missed", cause: "previous_run_going"}} =
               Runs.claim(job.id, at(60, job.next_due_at))

      assert %Run{status: "running"} = Repo.reload!(first)
    end
  end

  describe "after core was down" do
    test "after 10 hours down an hourly job has one report owner and no old run is started",
         ctx do
      job = job!(ctx, %{schedule: "0 * * * *", start_within_min: 30}, @now)
      # 13:00 to 22:00 passed.
      now = at(60 + 9 * 60 + 40)
      tick = Ticker.tick(ticker(), now: now)

      assert [%Run{status: "missed", cause: "core_down"} = newest] = tick.claimed
      assert newest.missed_before == 9
      refute_received {:wake, _}

      all = runs(job)
      assert length(all) == 10
      assert Enum.all?(all, &(&1.status == "missed" and &1.cause == "core_down"))
      assert Enum.all?(all, &is_nil(&1.started_at))
      assert Enum.uniq(Enum.map(all, & &1.report_message_id)) == [newest.report_message_id]
      assert Enum.map(all, & &1.report_state) == List.duplicate("carried", 9) ++ ["posted"]
      assert Enum.all?(all, &(&1.reported_at == now))

      assert [%Run{id: id}] = reports()
      assert id == newest.id
      assert job(job).next_due_at == at(11 * 60)
    end

    test "a due time still inside its start window runs once, late", ctx do
      job = job!(ctx, %{schedule: "0 * * * *", start_within_min: 30}, @now)
      now = at(60 + 9 * 60 + 20)
      t = ticker()

      assert [%Run{status: "due", late: true} = run] = Ticker.tick(t, now: now).claimed
      assert run.due_at == at(10 * 60)
      assert_received {:wake, id} when id == run.id
      assert reports() == []
      assert Ticker.tick(t, now: at(1, now)).claimed == []

      {:ok, _} = Runs.start(run.id, at(1, now))
      {:ok, passed} = Runs.finish(run.id, "passed", %{summary: "Done"}, at(2, now))
      assert passed.missed_before == 9
      Ticker.tick(t, now: at(3, now))
      assert [%Run{status: "passed", missed_before: 9}] = reports()
      assert Enum.frequencies_by(runs(job), & &1.status) == %{"missed" => 9, "passed" => 1}
    end

    test "only the newest 50 older times get a row, and the count has them all", ctx do
      job = job!(ctx, %{schedule: "*/15 * * * *", start_within_min: 5}, @now)
      # 192 due times in two days; the newest is 14 minutes old.
      [run] = Ticker.tick(ticker(), now: at(2 * 24 * 60 + 14)).claimed

      assert run.missed_before == 191
      assert [oldest | _] = all = runs(job)
      assert length(all) == 51
      assert oldest.missed_before == 141
      assert [%Run{missed_before: 191}] = reports()
    end
  end

  describe "deadlines" do
    test "a run nobody started becomes missed at start_by", ctx do
      job = job!(ctx, %{}, @now)
      t = ticker()
      [run] = Ticker.tick(t, now: job.next_due_at).claimed

      assert Ticker.tick(t, now: at(29, job.next_due_at)).expired == []

      assert [%Run{status: "missed", cause: "agent_offline", started_at: nil}] =
               Ticker.tick(t, now: run.start_by).expired

      assert Runs.start(run.id, run.start_by) == {:error, :ended}
      assert [%Run{status: "missed", missed_before: 0}] = reports()
    end

    test "a start at or after start_by is refused, also before a tick has seen it", ctx do
      job = job!(ctx, %{}, @now)
      {:ok, run} = Runs.claim(job.id, job.next_due_at)
      assert Runs.start(run.id, run.start_by) == {:error, :too_late}
      assert {:ok, %Run{status: "running"}} = Runs.start(run.id, at(-1, run.start_by))
      assert Runs.start(run.id, at(-1, run.start_by)) == {:error, :already_started}
      assert Runs.start("not-an-id", @now) == {:error, :not_found}
    end

    test "a started run without a result becomes failed at finish_by", ctx do
      job = job!(ctx, %{finish_within_min: 45}, @now)
      t = ticker()
      [run] = Ticker.tick(t, now: job.next_due_at).claimed
      started_at = at(3, job.next_due_at)
      {:ok, %Run{finish_by: finish_by}} = Runs.start(run.id, started_at)
      assert finish_by == at(45, started_at)

      assert Ticker.tick(t, now: at(-1, finish_by)).expired == []
      assert Runs.finish(run.id, "passed", %{}, finish_by) == {:error, :too_late}

      assert [%Run{status: "failed", cause: "no_result"}] =
               Ticker.tick(t, now: finish_by).expired

      assert [%Run{status: "failed"}] = reports()
    end

    test "what a run produced and both verdicts are stored", ctx do
      job = job!(ctx, %{}, @now)

      run =
        ended_run!(job, "failed", %{
          cause: "check",
          summary: "Half a report",
          artifacts: [%{"kind" => "file", "id" => "f1"}],
          agent_check: %{"passed" => true},
          core_check: %{"passed" => false},
          status: "passed"
        })

      assert %Run{
               status: "failed",
               cause: "check",
               summary: "Half a report",
               artifacts: [%{"kind" => "file", "id" => "f1"}],
               agent_check: %{"passed" => true},
               core_check: %{"passed" => false}
             } = Repo.reload!(run)
    end

    test "a status never leaves an end state", ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)
      {:ok, missed} = Runs.claim(job.id, job.next_due_at)
      [missed] = Runs.expire(missed.start_by)
      ended = [missed | for(s <- ~w(passed failed empty), do: ended_run!(job, s))]

      for run <- ended do
        before = Repo.reload!(run)
        late = at(24 * 60, run.due_at)

        assert Runs.start(run.id, run.due_at) == {:error, :ended}
        refute Runs.sent(run, run.due_at)
        refute Runs.sent(%{run | status: "due"}, run.due_at)

        for status <- ~w(passed failed empty),
            do: assert(Runs.finish(run.id, status, %{}, run.due_at) == {:error, :ended})

        assert Runs.expire(late) == []
        assert Repo.reload!(run) == before
      end
    end
  end

  describe "a paused agent" do
    test "a paused agent gives one missed run, then none", ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)
      t = ticker()

      for status <- ["paused", "archived"] do
        Repo.update_all(from(a in AgentRow, where: a.id == ^ctx.agent.id), set: [status: status])
        before = length(runs(job))
        due = job(job).next_due_at

        assert [%Run{status: "missed", cause: "agent_paused"}] = Ticker.tick(t, now: due).claimed
        assert job(job).held_since == due

        for hour <- 1..5, do: assert(Ticker.tick(t, now: at(hour * 60, due)).claimed == [])
        assert length(runs(job)) == before + 1

        Repo.update_all(from(a in AgentRow, where: a.id == ^ctx.agent.id),
          set: [status: "active"]
        )

        assert [%Run{status: "due", late: false} = run] =
                 Ticker.tick(t, now: at(6 * 60, due)).claimed

        assert job(job).held_since == nil
        {:ok, _} = Runs.start(run.id, run.due_at)
        {:ok, _} = Runs.finish(run.id, "passed", %{}, run.due_at)
      end
    end
  end

  describe "pausing after failures" do
    test "five failures pause the job, five misses don't", ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)

      for _ <- 1..5 do
        {:ok, run} = Runs.claim(job.id, job(job).next_due_at)
        [%Run{status: "missed"}] = Runs.expire(run.start_by)
      end

      assert job(job).status == "on"

      # Misses between failures don't break the row either.
      for status <- ~w(failed empty failed empty), do: ended_run!(job, status)
      {:ok, run} = Runs.claim(job.id, job(job).next_due_at)
      Runs.expire(run.start_by)
      assert job(job).status == "on"

      fifth = ended_run!(job, "failed")
      assert %Job{status: "paused", paused_reason: "five_failures", next_due_at: nil} = job(job)
      # The run that paused the job still has its report.
      assert fifth.report_state == "due"
    end

    test "a pass starts the count again, and so does turning the job on", ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)
      for _ <- 1..4, do: ended_run!(job, "failed")
      ended_run!(job, "passed")
      for _ <- 1..4, do: ended_run!(job, "failed")
      assert job(job).status == "on"
      last = ended_run!(job, "failed")
      assert job(job).status == "paused"

      {:ok, _} = AgentJobs.turn_on(ctx.me, job.id, now: at(5, last.due_at))
      for _ <- 1..4, do: ended_run!(job, "failed")
      assert job(job).status == "on"
      ended_run!(job, "failed")
      assert job(job).status == "paused"
    end
  end

  describe "a saved row that no longer makes sense" do
    test "a zone that is no longer known gives one report and a paused job", ctx do
      for {set, cause} <- [
            {[time_zone: "Mars/Olympus"], "unknown_time_zone"},
            {[schedule: "nightly"], "bad_schedule"}
          ] do
        job = job!(ctx, %{}, @now)
        Repo.update_all(from(j in Job, where: j.id == ^job.id), set: set)
        t = ticker(String.to_atom("agent_jobs_#{cause}"))

        Ticker.tick(t, now: job.next_due_at)
        Ticker.tick(t, now: at(24 * 60, job.next_due_at))

        assert [%Run{status: "missed", cause: ^cause, due_at: due}] = reports()
        assert due == job.next_due_at
        assert %Job{status: "paused", paused_reason: ^cause} = job(job)
        assert length(runs(job)) == 1
      end
    end
  end

  describe "one alert, not one per missed run" do
    test "a job every 15 minutes, offline for a day, gives two reports at most until the agent is back, and every run is recorded",
         ctx do
      job = job!(ctx, %{schedule: "*/15 * * * *", start_within_min: 5}, @now)
      t = ticker()
      for step <- 0..(24 * 12), do: Ticker.tick(t, now: at(5 * step))

      # 12:15 to 12:00 the next day; the last one is still in its window.
      all = runs(job)
      assert length(all) == 96
      assert Enum.count(all, &(&1.status == "missed")) == 95

      assert [first, second] = reports()
      assert first.due_at == at(15)
      assert first.missed_before == 0
      # The first missed run at least 20 hours after the first report.
      assert second.due_at == at(15 + 20 * 60)
      assert second.missed_before == 79
      assert Enum.count(all, &(&1.report_state == "held")) == 14
    end

    test "the first run after an outage carries the count once", ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)
      t = ticker()

      for _ <- 1..4 do
        due = job(job).next_due_at
        Ticker.tick(t, now: due)
        Ticker.tick(t, now: at(30, due))
      end

      assert [%Run{status: "missed", missed_before: 0}] = reports()

      back = ended_run!(job, "passed")
      assert back.missed_before == 3
      Ticker.tick(t, now: at(2, back.due_at))
      assert [%Run{status: "passed", missed_before: 3}] = reports()

      carried = Enum.filter(runs(job), &(&1.report_state == "carried"))
      assert length(carried) == 3
      assert Enum.all?(carried, &(&1.report_message_id == back.report_message_id))
      assert Enum.all?(carried, &(&1.reported_at == at(2, back.due_at)))

      assert ended_run!(job, "failed").missed_before == 0
      assert ended_run!(job, "empty").missed_before == 0
    end

    test "a second outage after a passed run reports at once", ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)
      t = ticker()

      miss = fn ->
        due = job(job).next_due_at
        Ticker.tick(t, now: due)
        Ticker.tick(t, now: at(30, due))
      end

      miss.()
      miss.()
      assert [%Run{status: "missed"}] = reports()

      for status <- ~w(passed failed empty) do
        ended = ended_run!(job, status)
        Ticker.tick(t, now: at(2, ended.due_at))
        assert [%Run{status: ^status}] = reports()

        miss.()
        miss.()
        assert [%Run{status: "missed", missed_before: 0}] = reports()
      end
    end

    test "a job that always runs over its interval raises one alert in 20 hours", ctx do
      job = job!(ctx, %{schedule: "0 * * * *", finish_within_min: 90}, @now)
      t = ticker()

      # Each run takes 70 minutes, so every second due time finds one going.
      for _ <- 1..10 do
        due = job(job).next_due_at
        [%Run{status: "due"} = run] = Ticker.tick(t, now: due).claimed
        {:ok, _} = Runs.start(run.id, due)
        assert [%Run{cause: "previous_run_going"}] = Ticker.tick(t, now: at(60, due)).claimed
        {:ok, _} = Runs.finish(run.id, "passed", %{}, at(70, due))
        Ticker.tick(t, now: at(71, due))
      end

      reports = reports()
      assert Enum.count(reports, &(&1.status == "missed")) == 1
      assert Enum.count(reports, &(&1.status == "passed")) == 10
      # The first one was reported itself, each later one by the run it waited for.
      assert reports |> Enum.map(& &1.missed_before) |> Enum.sum() == 9
    end

    test "a pause is reported at once although a missed run was reported an hour ago, and it carries the held count",
         ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)
      t = ticker()

      for _ <- 1..3 do
        due = job(job).next_due_at
        Ticker.tick(t, now: due)
        Ticker.tick(t, now: at(30, due))
      end

      assert [%Run{missed_before: 0}] = reports()
      {:ok, run} = Runs.claim(job.id, job(job).next_due_at)
      assert {:ok, _} = Runs.give_up(run.id, "space_unavailable", run.due_at)
      assert %Job{status: "paused", paused_reason: "space_unavailable"} = job(job)

      Ticker.tick(t, now: at(1, run.due_at))
      assert [%Run{cause: "space_unavailable", missed_before: 2}] = reports()

      # The same for an agent that is paused.
      {:ok, _} = AgentJobs.turn_on(ctx.me, job.id, now: run.due_at)
      Repo.update_all(from(a in AgentRow, where: a.id == ^ctx.agent.id), set: [status: "paused"])
      Ticker.tick(t, now: job(job).next_due_at)
      assert [%Run{cause: "agent_paused", missed_before: 0}] = reports()
    end

    test "a daily job reports each missed run, across a clock change too", ctx do
      job =
        job!(
          ctx,
          %{schedule: "0 8 * * *", time_zone: "Europe/Paris"},
          ~U[2027-03-26 12:00:00.000000Z]
        )

      t = ticker()

      for _ <- 1..4 do
        due = job(job).next_due_at
        Ticker.tick(t, now: due)
        Ticker.tick(t, now: at(30, due))
      end

      assert Enum.map(reports(), &{&1.due_at, &1.missed_before}) == [
               {~U[2027-03-27 07:00:00.000000Z], 0},
               # 23 hours later.
               {~U[2027-03-28 06:00:00.000000Z], 0},
               {~U[2027-03-29 06:00:00.000000Z], 0},
               {~U[2027-03-30 06:00:00.000000Z], 0}
             ]
    end

    test "a restart doesn't post a run that is held back", ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)
      t = ticker()

      # The tick that ends the second run dies before it reads anything else.
      for _ <- 1..2 do
        due = job(job).next_due_at
        Ticker.tick(t, now: due)
        Runs.expire(at(30, due))
      end

      stop_supervised!(:agent_jobs_ticker_test)
      assert [_first, %Run{status: "missed", report_state: "held", reported_at: nil}] = runs(job)

      Ticker.tick(ticker(), now: at(40, List.last(runs(job)).due_at))
      assert [%Run{} = only] = reports()
      assert only.id == hd(runs(job)).id
      assert %Run{report_state: "held", report_message_id: nil} = List.last(runs(job))
    end

    test "pausing the job drops what was held; later runs don't count it", ctx do
      job = job!(ctx, %{schedule: "0 * * * *"}, @now)

      for _ <- 1..3 do
        {:ok, run} = Runs.claim(job.id, job(job).next_due_at)
        Runs.expire(run.start_by)
      end

      {:ok, waiting} = Runs.claim(job.id, job(job).next_due_at)
      {:ok, _} = AgentJobs.pause(ctx.me, job.id, now: at(1, waiting.due_at))

      # The run that was already due is not started any more.
      assert Runs.start(waiting.id, at(2, waiting.due_at)) == {:error, :job_paused}
      Ticker.tick(ticker(), now: waiting.start_by)

      assert Enum.map(runs(job), &{&1.status, &1.cause, &1.report_state}) == [
               {"missed", "agent_offline", "posted"},
               {"missed", "agent_offline", "dropped"},
               {"missed", "agent_offline", "dropped"},
               {"missed", "job_paused", "dropped"}
             ]

      assert [_only_the_first] = reports()

      {:ok, _} = AgentJobs.turn_on(ctx.me, job.id, now: waiting.start_by)
      assert ended_run!(job, "passed").missed_before == 0
    end

    test "the database refuses an ended run without a report state", ctx do
      job = job!(ctx, %{}, @now)
      {:ok, run} = Runs.claim(job.id, job.next_due_at)

      assert_raise Postgrex.Error, ~r/agent_job_runs_report_state_check/, fn ->
        Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [status: "missed"])
      end
    end
  end

  describe "the ticker" do
    test "hands a waiting run to the dispatcher on every tick until it starts", ctx do
      job = job!(ctx, %{}, @now)
      t = ticker()
      [run] = Ticker.tick(t, now: job.next_due_at).claimed
      Ticker.tick(t, now: at(1, job.next_due_at))
      assert_received {:wake, _}
      assert_received {:wake, _}

      assert Runs.sent(run, job.next_due_at)
      # Another node with the same view of the run.
      refute Runs.sent(run, job.next_due_at)
      assert Runs.sent(Repo.reload!(run), at(1, job.next_due_at))
      assert %Run{send_count: 2, sent_at: sent_at} = Repo.reload!(run)
      assert sent_at == at(1, job.next_due_at)

      {:ok, _} = Runs.start(run.id, at(2, job.next_due_at))
      Ticker.tick(t, now: at(3, job.next_due_at))
      refute_received {:wake, _}
    end

    test "a dispatcher or a reporter that fails doesn't stop the others", ctx do
      jobs = for _ <- 1..2, do: job!(ctx, %{}, @now)
      due = hd(jobs).next_due_at
      test = self()

      t =
        ticker(:agent_jobs_failing,
          dispatcher: fn run, _ ->
            send(test, {:tried, run.id})
            raise "no agent"
          end,
          reporter: fn run, _ ->
            send(test, {:tried_report, run.id})
            exit(:no_space)
          end
        )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert length(Ticker.tick(t, now: due).claimed) == 2
          assert length(Ticker.tick(t, now: at(30, due)).expired) == 2
        end)

      assert log =~ "no agent"
      for _ <- 1..2, do: assert_received({:tried, _})
      for _ <- 1..2, do: assert_received({:tried_report, _})
      # Not posted, so the next tick has them again.
      assert length(Runs.unreported(nil, 10)) == 2
    end

    test "one healthy run behind a full batch of blocked ones gets its turn, waking and reporting",
         ctx do
      job = job!(ctx, %{}, @now)

      blocked = fn status, extra ->
        rows =
          for i <- 1..100 do
            Map.merge(
              %{
                id: Platform.Types.UUIDv7.generate(),
                job_id: job.id,
                agent_id: ctx.agent.id,
                job_name: "blocked",
                due_at: at(-i),
                start_by: at(60),
                status: status,
                inserted_at: @now,
                updated_at: @now
              },
              extra
            )
          end

        Repo.insert_all(Run, rows)
      end

      blocked.("due", %{})
      healthy = job!(ctx, %{}, @now)
      {:ok, run} = Runs.claim(healthy.id, healthy.next_due_at)
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [start_by: at(60)])
      test = self()

      t =
        ticker(:agent_jobs_blocked,
          dispatcher: fn run, _ ->
            if run.job_name == "blocked", do: raise("away"), else: send(test, {:wake, run.id})
          end,
          reporter: fn run, _ ->
            if run.job_name == "blocked", do: raise("no space"), else: send(test, {:report, run})
          end
        )

      ExUnit.CaptureLog.capture_log(fn -> Ticker.tick(t, now: at(1)) end)
      assert_received {:wake, id} when id == run.id

      Repo.update_all(from(r in Run, where: r.job_name == "blocked"),
        set: [status: "passed", finished_at: @now, report_state: "due", report_message_id: run.id]
      )

      {:ok, _} = Runs.start(run.id, at(2))
      {:ok, _} = Runs.finish(run.id, "passed", %{}, at(3))
      ExUnit.CaptureLog.capture_log(fn -> Ticker.tick(t, now: at(4)) end)
      assert [%Run{id: id}] = reports()
      assert id == run.id
    end

    test "jobs that can't be claimed don't hold up the ones behind them", ctx do
      job = job!(ctx, %{}, @now)
      assert Runs.due_job_ids(job.next_due_at, 1) == [job.id]
      assert Runs.due_job_ids(job.next_due_at, 1, [job.id]) == []
    end

    test "takes at most 100 jobs per pass, the longest waiting first" do
      jobs =
        for _ <- 1..6 do
          owner = agent_with_space!()
          for _ <- 1..20, do: job!(owner, %{}, @now)
        end
        |> List.flatten()

      due = hd(jobs).next_due_at
      t = ticker()
      assert length(Ticker.tick(t, now: due).claimed) == 100
      assert length(Ticker.tick(t, now: due).claimed) == 20
    end
  end

  describe "history" do
    test "the newest 200 runs stay, and any that is not reported", ctx do
      job = job!(ctx, %{}, @now)

      rows =
        for day <- 1..205 do
          due = at(-day * 24 * 60)

          %{
            id: Platform.Types.UUIDv7.generate(),
            job_id: job.id,
            agent_id: ctx.agent.id,
            job_name: job.name,
            due_at: due,
            start_by: due,
            status: "passed",
            report_state: if(day == 205, do: "due", else: "posted"),
            report_message_id: Platform.Types.UUIDv7.generate(),
            reported_at: if(day == 205, do: nil, else: due),
            inserted_at: due,
            updated_at: due
          }
        end

      Repo.insert_all(Run, rows)
      ended_run!(job, "passed")

      all = runs(job)
      assert length(all) == 201
      assert hd(all).due_at == at(-205 * 24 * 60)
      assert hd(all).report_state == "due"
    end
  end
end
