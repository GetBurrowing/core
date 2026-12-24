defmodule Platform.AgentJobs.SeveralJobsTest do
  @moduledoc """
  Several timed jobs of one agent at the same time (task 01a2a5fc): a due run
  waits while another one runs, gets a whole new start window when that one
  ends, and is missed after 6 hours or at its job's next due time.

  `live/4` lets the time go by minute by minute, with the real ticker, dispatcher
  and reporter. Its agent does what it is woken for, one after the other.

  NOT async: runtime presence and the agent host's state are node-wide.
  """
  use Platform.DataCase, async: false

  import Platform.AgentJobFixtures

  alias Platform.AgentHost.State
  alias Platform.{AgentJobs, Chat}
  alias Platform.AgentJobs.{Dispatch, Job, Report, Run, Runs, Ticker}
  alias Platform.Chat.Message

  @now ~U[2027-01-11 12:00:00.000000Z]
  @due ~U[2027-01-12 02:00:00.000000Z]
  @busy "Reason: Ada was still busy with another timed job."

  setup do
    on_exit(fn -> State.clear() end)
    ctx = agent_with_space!(%{name: "Ada"})
    online!(ctx)
    PlatformWeb.Endpoint.subscribe("runtime:#{ctx.runtime.runtime_id}")
    Map.put(ctx, :me, {:agent, ctx.agent.id})
  end

  defp at(minutes, from \\ @due), do: DateTime.add(from, minutes * 60, :second)

  defp jobs!(ctx, count, attrs \\ %{}),
    do: for(n <- 1..count, do: job!(ctx, Map.put(attrs, :name, "Job #{n}"), @now))

  defp ticker! do
    start_supervised!(
      {Ticker,
       name: :agent_jobs_several_test,
       tick_ms: :manual,
       dispatcher: &Dispatch.wake/2,
       reporter: &Report.post/2}
    )
  end

  # `work`: the minutes a run of a job takes, by the job's name, or `:hangs`,
  # when the agent is stuck until the run's own finish time.
  defp live(agent, ticker, minutes, work) do
    Enum.reduce(minutes, agent, fn minute, agent ->
      now = at(minute)
      Ticker.tick(ticker, now: now)
      %{agent | told: agent.told ++ wakes()} |> done(now) |> take(now, work)
    end)
  end

  defp idle, do: %{told: [], doing: nil, started: []}

  # Jobs due at the same moment run in any order.
  defp names(agent), do: Enum.map(agent.started, &elem(&1, 0))
  defp minutes(agent), do: Enum.map(agent.started, &elem(&1, 1))

  defp done(%{doing: {run, :hangs}} = agent, now) do
    if DateTime.compare(now, run.finish_by) == :lt, do: agent, else: %{agent | doing: nil}
  end

  defp done(%{doing: {run, until}} = agent, now) do
    if DateTime.compare(now, until) == :lt do
      agent
    else
      {:ok, _} = Runs.finish(run.id, "passed", %{summary: "Done"}, now)
      %{agent | doing: nil}
    end
  end

  defp done(agent, _now), do: agent

  defp take(%{doing: nil, told: [run_id | rest]} = agent, now, work) do
    agent = %{agent | told: rest}

    case Runs.start(run_id, now) do
      {:ok, run} ->
        minutes = work.(run.job_name)
        doing = {run, if(minutes == :hangs, do: :hangs, else: at(minutes, now))}
        started = {run.job_name, DateTime.diff(now, @due, :minute)}
        %{agent | doing: doing, started: agent.started ++ [started]}

      {:error, _over} ->
        take(agent, now, work)
    end
  end

  defp take(agent, _now, _work), do: agent

  defp wakes do
    receive do
      %{event: "attention", payload: %{signal: %{prompt: "run_id " <> prompt}}} ->
        [String.slice(prompt, 0, 36) | wakes()]
    after
      0 -> []
    end
  end

  defp runs(due \\ @due),
    do:
      Repo.all(from(r in Run, where: r.due_at == ^due, order_by: [asc: r.started_at, asc: r.id]))

  defp reports(ctx) do
    from(m in Message, where: m.space_id == ^ctx.space.id, order_by: m.id, select: m.content)
    |> Repo.all()
  end

  # The first job runs, the others are due; both since the due time.
  defp one_runs!(ctx, attrs \\ %{}) do
    [first, second] = jobs!(ctx, 2, Map.merge(%{finish_within_min: 720}, attrs))
    {:ok, going} = Runs.claim(first.id, @due)
    {:ok, waits} = Runs.claim(second.id, @due)
    {:ok, going} = Runs.start(going.id, @due)
    %{first: first, second: second, going: going, waits: waits}
  end

  describe "in the course of a day" do
    test "five jobs of 40 minutes: all run, one after the other, on both days", ctx do
      jobs!(ctx, 5)
      t = ticker!()
      day = 24 * 60
      agent = live(idle(), t, 0..230, fn _ -> 40 end)
      agent = live(agent, t, day..(day + 230), fn _ -> 40 end)

      one_day = [0, 40, 80, 120, 160]
      assert minutes(agent) == one_day ++ Enum.map(one_day, &(&1 + day))
      five = for n <- 1..5, do: "Job #{n}"
      assert for(half <- Enum.chunk_every(names(agent), 5), do: Enum.sort(half)) == [five, five]

      for due <- [@due, at(day)] do
        assert Enum.map(runs(due), & &1.status) == List.duplicate("passed", 5)
      end

      assert length(reports(ctx)) == 10
      assert Enum.all?(reports(ctx), &(&1 =~ "Passed"))
    end

    test "eleven jobs: what can't start within 6 hours is missed, with one report each", ctx do
      jobs!(ctx, 11)
      agent = live(idle(), ticker!(), 0..420, fn _ -> 40 end)

      assert minutes(agent) == for(n <- 0..8, do: n * 40)
      assert Enum.uniq(names(agent)) == names(agent)
      {passed, missed} = Enum.split_with(runs(), &(&1.status == "passed"))
      assert length(passed) == 9

      assert Enum.map(missed, &{&1.status, &1.cause, &1.finished_at}) ==
               List.duplicate({"missed", "agent_busy", at(360)}, 2)

      assert length(reports(ctx)) == 11
      assert Enum.count(reports(ctx), &(&1 =~ @busy)) == 2
    end

    test "a job that never reports back ends at its own finish time, and the next starts", ctx do
      job!(ctx, %{name: "Silent"}, @now)
      jobs!(ctx, 2, %{schedule: "10 2 * * *"})
      agent = live(idle(), ticker!(), 0..160, &if(&1 == "Silent", do: :hangs, else: 40))

      assert ["Silent" | _] = names(agent)
      assert minutes(agent) == [0, 60, 100]
      assert [%Run{status: "failed", cause: "no_result"}] = runs()
      assert Enum.map(runs(at(10)), & &1.status) == ["passed", "passed"]
    end

    test "core restarts while runs wait: nothing is lost and nothing starts twice", ctx do
      jobs!(ctx, 4)
      agent = live(idle(), ticker!(), 0..34, fn _ -> 40 end)
      stop_supervised!(Ticker)
      agent = live(agent, ticker!(), 35..60, fn _ -> 40 end)
      stop_supervised!(Ticker)
      # Down for 35 minutes: the second job ends in that time, and the start
      # window the others had got when the first one ended.
      agent = live(agent, ticker!(), 95..230, fn _ -> 40 end)

      assert minutes(agent) == [0, 40, 95, 135]
      assert Enum.uniq(names(agent)) == names(agent)
      assert Enum.map(runs(), & &1.status) == List.duplicate("passed", 4)
      assert length(reports(ctx)) == 4
    end

    test "an hourly job beside one of 3 hours: no burst afterwards", ctx do
      job!(ctx, %{name: "Long", finish_within_min: 240}, @now)
      hourly = job!(ctx, %{name: "Hourly", schedule: "0 * * * *"}, at(1))
      work = &if(&1 == "Long", do: 180, else: 5)
      agent = live(idle(), ticker!(), 0..230, work)

      # The long one ends at 180, when the hourly job's newest time has come.
      assert agent.started == [{"Long", 0}, {"Hourly", 181}]
      assert agent.told == []

      assert [passed | missed] = Runs.list(hourly.id, 10)
      assert {passed.due_at, passed.status} == {at(180), "passed"}

      assert Enum.map(missed, &{&1.due_at, &1.cause, &1.finished_at}) ==
               for(n <- [2, 1], do: {at(n * 60), "agent_busy", at(n * 60 + 60)})

      # One about the first missed run, one that counts the other.
      assert [first, second] = Enum.filter(reports(ctx), &(&1 =~ "Hourly"))
      assert first =~ @busy
      assert second =~ "1 earlier run was missed."
    end
  end

  describe "a report says that the run started late" do
    test "when it waited for another job, not when it started on time", ctx do
      jobs!(ctx, 2)
      live(idle(), ticker!(), 0..90, fn _ -> 40 end)

      assert [on_time, waited] = reports(ctx)
      refute on_time =~ "Started late"
      assert waited =~ "\nStarted late, at 02:40.\n"
    end

    test "also when it started while the other one still ran, after its own window", ctx do
      %{waits: waits} = one_runs!(ctx)
      assert {:ok, %Run{late: true}} = Runs.start(waits.id, at(31))
    end

    test "also when the other one ended before the window did", ctx do
      %{going: going, waits: waits} = one_runs!(ctx)
      {:ok, _} = Runs.finish(going.id, "passed", %{}, at(20))
      assert {:ok, %Run{late: true}} = Runs.start(waits.id, at(20))
    end

    test "not when the other one ended within a moment", ctx do
      %{going: going, waits: waits} = one_runs!(ctx)
      {:ok, _} = Runs.finish(going.id, "passed", %{}, at(1))
      assert {:ok, %Run{late: false}} = Runs.start(waits.id, at(1))
    end
  end

  describe "the time a run may start until is in its row" do
    test "while another job runs: 6 hours after the due time", ctx do
      %{waits: waits} = one_runs!(ctx)
      assert waits.start_by == at(30)
      assert Runs.expire(at(29)) == []
      assert Repo.reload!(waits).start_by == at(30)
      assert Runs.expire(at(30)) == []
      assert Repo.reload!(waits).start_by == at(360)
      assert Runs.expire(at(359)) == []
      assert [%Run{cause: "agent_busy"}] = Runs.expire(at(360))
    end

    test "or the job's next due time, when that comes first", ctx do
      %{waits: waits} = one_runs!(ctx, %{schedule: "0 2,4 * * *"})
      Runs.expire(at(30))
      assert Repo.reload!(waits).start_by == at(120)
    end

    for how <- ["finishes", "fails", "runs out", "is deleted"] do
      test "when the other one #{how}: a whole new window", ctx do
        now = at(100)
        %{waits: waits} = all = one_runs!(ctx, %{finish_within_min: 100})
        Runs.expire(at(30))
        end!(unquote(how), ctx, all, now)
        assert %Run{status: "due", start_by: until} = Repo.reload!(waits)
        assert until == at(130)
        # Used in the last minute, and not a minute later.
        assert {:error, :too_late} = Runs.start(waits.id, at(130))
        assert {:ok, %Run{status: "running"}} = Runs.start(waits.id, at(129))
      end
    end

    defp end!("finishes", _ctx, all, _now),
      do: {:ok, _} = Runs.finish(all.going.id, "passed", %{}, at(99)) |> then(&later(&1, all))

    defp end!("fails", _ctx, all, _now),
      do: {:ok, _} = Runs.finish(all.going.id, "failed", %{}, at(99)) |> then(&later(&1, all))

    defp end!("runs out", _ctx, _all, now), do: [%Run{cause: "no_result"}] = Runs.expire(now)

    defp end!("is deleted", ctx, all, now),
      do: :ok = AgentJobs.delete(ctx.me, all.first.id, now: now)

    # `finish/4` is refused from `finish_by` on, so those two end a minute
    # earlier; the window is counted from there.
    defp later(result, all) do
      assert Repo.reload!(all.waits).start_by == at(129)
      Repo.update_all(from(r in Run, where: r.id == ^all.waits.id), set: [start_by: at(130)])
      result
    end

    test "the new window ends at the latest time, too", ctx do
      %{going: going, waits: waits} = one_runs!(ctx)
      Runs.expire(at(30))
      {:ok, _} = Runs.finish(going.id, "passed", %{}, at(350))
      assert Repo.reload!(waits).start_by == at(360)
      # Nothing was running when it ran out.
      assert [%Run{status: "missed", cause: "not_known"}] = Runs.expire(at(360))
    end

    test "a job with a longer window of its own keeps it", ctx do
      %{going: going, waits: waits} = one_runs!(ctx, %{start_within_min: 600})
      {:ok, _} = Runs.finish(going.id, "passed", %{}, at(300))
      assert Repo.reload!(waits).start_by == at(600)
    end

    test "a start after the window, before the next tick, is not refused while another runs",
         ctx do
      %{waits: waits} = one_runs!(ctx)
      assert {:ok, %Run{status: "running"}} = Runs.start(waits.id, at(31))
    end

    test "model calls are noted in the longer window", ctx do
      %{waits: waits} = one_runs!(ctx)
      Runs.expire(at(30))
      Runs.model_call(ctx.agent.id, :no_answer, at(200))
      assert Repo.reload!(waits).core_check == %{"model" => "no_answer"}
    end
  end

  describe "what does not count" do
    test "another run that is only due", ctx do
      for job <- jobs!(ctx, 2), do: {:ok, _} = Runs.claim(job.id, @due)
      assert [%Run{cause: "not_known"}, %Run{cause: "not_known"}] = Runs.expire(at(30))
    end

    test "a run of another agent", ctx do
      %{space: space} = other = agent_with_space!(%{name: "Otto"})
      {:ok, going} = Runs.claim(job!(other, %{space_id: space.id}, @now).id, @due)
      {:ok, _} = Runs.start(going.id, @due)
      [job] = jobs!(ctx, 1)
      {:ok, _} = Runs.claim(job.id, @due)
      assert [%Run{cause: "not_known"}] = Runs.expire(at(30))
    end

    test "a run that started when the window was over", ctx do
      [first] = jobs!(ctx, 1)
      second = job!(ctx, %{name: "Patient", start_within_min: 60}, @now)
      {:ok, over} = Runs.claim(first.id, @due)
      {:ok, late} = Runs.claim(second.id, @due)
      {:ok, going} = Runs.start(late.id, at(31))
      assert {:error, :too_late} = Runs.start(over.id, at(32))
      {:ok, _} = Runs.finish(going.id, "passed", %{}, at(33))
      assert Repo.reload!(over).start_by == at(30)
      assert [%Run{status: "missed"}] = Runs.expire(at(34))
    end
  end

  describe "sends" do
    defp wake(run, minute), do: Dispatch.wake(Repo.reload!(run), at(minute))

    test "none while another job runs, and three more after it", ctx do
      %{going: going, waits: waits} = one_runs!(ctx)

      Repo.update_all(from(r in Run, where: r.id == ^waits.id),
        set: [send_count: 3, sent_at: at(1)]
      )

      Runs.expire(at(30))
      for minute <- [16, 31, 200], do: assert(wake(waits, minute) == :waiting)

      {:ok, _} = Runs.finish(going.id, "passed", %{}, at(200))
      assert %Run{send_count: 0, sent_at: nil} = Repo.reload!(waits)
      # At once, and at half of the new window.
      assert Enum.map([200, 201, 214, 215, 216], &wake(waits, &1)) ==
               [:sent, :waiting, :waiting, :sent, :waiting]
    end

    test "the oldest due time first", ctx do
      jobs = for h <- [5, 3, 4], do: job!(ctx, %{name: "At #{h}", schedule: "0 #{h} * * *"}, @now)
      # All three wait, claimed in the order they were made.
      for job <- jobs, do: {:ok, _} = Runs.claim(job.id, job.next_due_at)
      Repo.update_all(Run, set: [start_by: at(400)])
      Ticker.tick(ticker!(), now: at(200))

      assert Enum.map(wakes(), &Repo.get!(Run, &1).job_name) == ["At 3", "At 4", "At 5"]
    end
  end

  describe "while a run waits for another one, core still knows better" do
    test "a paused job: nothing is reported", ctx do
      %{going: going, second: second, waits: waits} = one_runs!(ctx)
      Runs.expire(at(30))
      {:ok, %Job{status: "paused"}} = AgentJobs.pause(ctx.me, second.id, now: at(40))
      assert {:error, :job_paused} = Runs.start(waits.id, at(41))
      {:ok, _} = Runs.finish(going.id, "passed", %{}, at(50))

      assert [%Run{cause: "job_paused", report_state: "dropped"}] = Runs.expire(at(80))
    end

    test "a job paused before its window ends: the run doesn't go on waiting", ctx do
      %{second: second} = one_runs!(ctx)
      {:ok, _} = AgentJobs.pause(ctx.me, second.id, now: at(20))
      assert [%Run{cause: "job_paused", report_state: "dropped"}] = Runs.expire(at(30))
    end

    test "a deleted job: its run is gone", ctx do
      %{going: going, second: second, waits: waits} = one_runs!(ctx)
      Runs.expire(at(30))
      :ok = AgentJobs.delete(ctx.me, second.id, now: at(40))
      {:ok, _} = Runs.finish(going.id, "passed", %{}, at(50))
      assert Repo.reload(waits) == nil
      assert Runs.expire(at(400)) == []
    end

    test "an agent that was removed: at the next tick, not after the wait", ctx do
      %{waits: waits} = one_runs!(ctx)
      Runs.expire(at(30))
      Repo.delete!(Chat.get_agent_participant(ctx.space.id, ctx.agent.id))
      Ticker.tick(ticker!(), now: at(40))
      assert %Run{status: "missed", cause: "space_unavailable"} = Repo.reload!(waits)
    end

    for {what, cause} <- [
          {"offline", "agent_offline"},
          {"signed out", "agent_signed_out"},
          {"paused", "agent_was_paused"},
          {"out of credits", "model_unavailable"}
        ] do
      test "#{what}: #{cause}", ctx do
        %{waits: waits} = one_runs!(ctx)
        Runs.expire(at(30))
        put!(unquote(what), ctx)
        Runs.expire(at(360))
        assert %Run{status: "missed", cause: unquote(cause)} = Repo.reload!(waits)
      end
    end

    defp put!("offline", ctx), do: offline!(ctx)
    defp put!("signed out", ctx), do: State.put(ctx.agent.id, :needs_login)
    defp put!("paused", ctx), do: Repo.update!(Ecto.Changeset.change(ctx.agent, status: "paused"))
    defp put!("out of credits", ctx), do: Runs.model_call(ctx.agent.id, :refused, at(40))
  end
end
