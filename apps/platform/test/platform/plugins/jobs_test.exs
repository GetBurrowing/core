defmodule Platform.Plugins.JobsTest do
  @moduledoc """
  Scheduled jobs of runtime plugins (`Platform.Plugins.Jobs`,
  `Platform.Plugins.Jobs.Ticker`; task 01a25b38 stage 2). The generic
  `digest` fixture declares `nightly_digest` and `fails`, both at 02:00
  daily; each run calls the test's hook, which records the call and returns
  what the test chose.

  Tickers here are started with `tick_ms: :manual` and ticked with an
  explicit `now:` days ahead of the real clock, so every scheduled time is
  after the plugin came on (`:on_since`).

  Mutations this file is built to kill:

    1. a per-node scheduler that runs whatever is due without the database
       claim (ignore `Jobs.claim/4`'s answer and run anyway): "two tickers on
       the same due time run it once" fails with two invocations;
    2. running every missed time after a restart instead of only the most
       recent: "after a restart only the most recent missed time runs, late"
       fails;
    3. dropping the `:on_since` bound in `Jobs.due/4`: "while off nothing
       runs, and back on the gap is counted, not replayed" fails (the gap's
       last time runs);
    4. a stale sweep that ignores the job's own timeout: "a running row
       older than its timeout plus 60 seconds is timed out" fails on the
       control row.

  NOT async: the plugin registry and the hook are node-wide.
  """
  use Platform.DataCase, async: false

  alias Platform.PluginFixtures
  alias Platform.Plugins.{JobRun, Jobs, Loader, Registry}
  alias Platform.Plugins.Jobs.Ticker
  alias Platform.Responsibilities.Cron

  @tasks __MODULE__.Tasks

  setup do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "digest")
    {:ok, Plugins.Digest.Extension} = Loader.load(root, "digest")

    {:ok, calls} = Agent.start_link(fn -> %{calls: [], modes: %{}} end)

    Application.put_env(:platform, :digest_fixture_hook, fn job, ctx ->
      mode =
        Agent.get_and_update(calls, fn state ->
          {Map.get(state.modes, job, :ok), %{state | calls: [{job, ctx} | state.calls]}}
        end)

      case mode do
        :ok -> :ok
        {:error, message} -> {:error, message}
        :raise -> raise "the digest broke"
        :exit -> exit(:boom)
        :sleep -> Process.sleep(3_000)
      end
    end)

    on_exit(fn -> Application.delete_env(:platform, :digest_fixture_hook) end)
    start_supervised!({Task.Supervisor, name: @tasks})

    %{root: root, calls: calls, day: Date.add(Date.utc_today(), 2)}
  end

  defp ticker(id, opts \\ []) do
    start_supervised!(
      {Ticker, [name: id, tick_ms: :manual, task_supervisor: @tasks] ++ opts},
      id: id
    )
  end

  defp at(day, hour, minute, second \\ 0) do
    DateTime.new!(day, Time.new!(hour, minute, second), "Etc/UTC")
    |> Map.put(:microsecond, {0, 6})
  end

  defp set_mode(calls, job, mode),
    do: Agent.update(calls, &put_in(&1, [:modes, job], mode))

  defp calls(calls, job),
    do: calls |> Agent.get(& &1.calls) |> Enum.filter(&(elem(&1, 0) == job))

  defp rows(job), do: Jobs.runs("digest", job)

  defp row_at(job, at), do: Enum.find(rows(job), &(DateTime.compare(&1.scheduled_for, at) == :eq))

  describe "once per install per scheduled time" do
    test "two tickers on the same due time run it once", %{calls: calls, day: day} do
      t1 = ticker(:jobs_ticker_one)
      t2 = ticker(:jobs_ticker_two)
      now = at(day, 2, 0, 20)

      results =
        [t1, t2]
        |> Enum.map(fn t -> Task.async(fn -> Ticker.tick(t, now: now, await: true) end) end)
        |> Enum.flat_map(&Task.await(&1, 30_000))

      assert length(calls(calls, :nightly_digest)) == 1
      assert length(calls(calls, :fails)) == 1
      assert [%JobRun{status: "ok", late: false}] = rows("nightly_digest")
      assert Enum.sort(Enum.map(results, &elem(&1, 1))) == ["fails", "nightly_digest"]

      # The next tick on either ticker finds the time taken.
      assert Ticker.tick(t1, now: DateTime.add(now, 30, :second), await: true) == []
      assert length(calls(calls, :nightly_digest)) == 1
    end

    test "a run broadcasts :job_ran on core's plugins topic", %{day: day} do
      Platform.Plugins.subscribe()
      Ticker.tick(ticker(:jobs_ticker_bc), now: at(day, 2, 0, 5), await: true)
      assert_receive {:plugin_changed, "digest", :job_ran}
    end
  end

  describe "restarts" do
    test "after a restart only the most recent missed time runs, late",
         %{calls: calls, day: day} do
      ticker(:jobs_ticker_restart)
      stop_supervised!(:jobs_ticker_restart)

      next_day = Date.add(day, 1)
      t = ticker(:jobs_ticker_restart, clock: fn -> at(next_day, 3, 0) end)
      Ticker.tick(t, await: true)

      assert [%JobRun{late: true, status: "ok"} = run] = rows("nightly_digest")
      assert DateTime.compare(run.scheduled_for, at(next_day, 2, 0)) == :eq
      assert row_at("nightly_digest", at(day, 2, 0)) == nil

      assert [{:nightly_digest, %{late?: true, scheduled_for: scheduled_for}}] =
               calls(calls, :nightly_digest)

      assert DateTime.compare(scheduled_for, at(next_day, 2, 0)) == :eq
    end
  end

  describe "failures stay with the run" do
    test "error, raise, exit and a timeout are recorded; the ticker and the plugin carry on",
         %{calls: calls, day: day} do
      t = ticker(:jobs_ticker_fail)
      pid = GenServer.whereis(t)

      for {mode, offset} <- [{{:error, "x"}, 0}, {:raise, 1}, {:exit, 2}, {:sleep, 3}] do
        set_mode(calls, :fails, mode)
        Ticker.tick(t, now: at(Date.add(day, offset), 2, 0, 10), await: true)
      end

      fails = for offset <- 0..3, do: row_at("fails", at(Date.add(day, offset), 2, 0))
      assert Enum.map(fails, & &1.status) == ["failed", "failed", "failed", "timed_out"]
      [error, raised, exited, timed_out] = Enum.map(fails, & &1.error)
      assert error == "x"
      assert raised =~ ~r/\A\(RuntimeError\) the digest broke\n/
      assert length(String.split(raised, "\n")) in 2..4
      assert exited =~ ~r/\A\(exit\) :boom/
      assert timed_out == "Stopped after 1 second without finishing"

      # The sibling job ran every time; nothing reached the ticker or the plugin.
      assert length(rows("nightly_digest")) == 4
      assert Enum.all?(rows("nightly_digest"), &(&1.status == "ok"))
      assert GenServer.whereis(t) == pid
      assert Process.alive?(pid)
      assert Registry.status("digest").status == :on

      now = at(Date.add(day, 3), 2, 1)
      [failed, ok] = Jobs.summary("digest", now)
      assert %{name: "fails", state: :failed, failed_in_a_row: 4} = failed
      assert DateTime.compare(failed.failing_since, at(day, 2, 0)) == :eq
      assert failed.error == "Stopped after 1 second without finishing"
      assert DateTime.compare(failed.next_run, at(Date.add(day, 4), 2, 0)) == :eq
      assert %{name: "nightly_digest", state: :ok, failed_in_a_row: 0, error: nil} = ok

      # Only the job whose LAST run failed counts, and a removed plugin drops out.
      assert Jobs.failed_count() == 1
      Loader.unload("digest")
      Registry.forget("digest")
      assert Jobs.failed_count() == 0
    end

    test "a running row older than its timeout plus 60 seconds is timed out", %{day: day} do
      started = at(day, 2, 0)
      {:ok, _} = Jobs.claim("digest", "fails", started, now: started)
      {:ok, _} = Jobs.claim("digest", "nightly_digest", started, now: started)

      # 62 s later: past `fails`' 1 s timeout + 60 s, well inside nightly's 5 minutes.
      Ticker.tick(ticker(:jobs_ticker_stale), now: at(day, 2, 1, 2), await: true)

      assert %{status: "timed_out", error: "Stopped after 1 second without finishing"} =
               row_at("fails", started)

      assert %{status: "running"} = row_at("nightly_digest", started)
    end
  end

  describe "a plugin that is off" do
    test "while off nothing runs, and back on the gap is counted, not replayed",
         %{root: root, calls: calls, day: day} do
      t = ticker(:jobs_ticker_off)
      Ticker.tick(t, now: at(day, 2, 0, 10), await: true)
      assert length(rows("nightly_digest")) == 1

      Loader.unload("digest")
      assert Ticker.tick(t, now: at(Date.add(day, 1), 2, 0, 10), await: true) == []
      assert length(rows("nightly_digest")) == 1

      # Back on three days later, at 03:00.
      {:ok, _} = Loader.load(root, "digest")
      back_on = at(Date.add(day, 3), 3, 0)
      Registry.put_status("digest", Map.put(Registry.status("digest"), :on_since, back_on))

      assert Ticker.tick(t, now: DateTime.add(back_on, 10, :second), await: true) == []
      assert length(rows("nightly_digest")) == 1
      assert length(calls(calls, :nightly_digest)) == 1

      [_, _] = summary = Jobs.summary("digest", DateTime.add(back_on, 20, :second))
      nightly = Enum.find(summary, &(&1.name == "nightly_digest"))
      assert nightly.missed_while_off == 3
      assert nightly.state == :ok

      # The next scheduled time runs normally and clears the count.
      Ticker.tick(t, now: at(Date.add(day, 4), 2, 0, 10), await: true)

      nightly =
        Enum.find(
          Jobs.summary("digest", at(Date.add(day, 4), 2, 1)),
          &(&1.name == "nightly_digest")
        )

      assert nightly.missed_while_off == 0
    end
  end

  describe "declarations" do
    test "a bad job declaration refuses the load", %{root: root} do
      PluginFixtures.write_plugin!(root, "digest_bad", [
        {"lib/digest_bad/extension.ex",
         """
         defmodule Plugins.DigestBad.Extension do
           @moduledoc false
           @behaviour Platform.Extension

           @impl true
           def jobs do
             [%{name: "fails", schedule: "nope", label: "every day at 02:00", run: fn _ -> :ok end}]
           end

           @impl true
           def canvas_kinds, do: []
           @impl true
           def mcp_tool_bundles, do: []
           @impl true
           def runtime_channel_events, do: []
           @impl true
           def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
           @impl true
           def runtime_disconnected(_runtime_id), do: :ok
           @impl true
           def live_hooks, do: []
           @impl true
           def experiment_surfaces, do: []
           @impl true
           def experiment_metrics, do: %{}
           @impl true
           def migrations_path, do: nil
         end
         """}
      ])

      assert {:error, "Invalid job declaration: fails: schedule is not a 5-field cron expression",
              text} = Loader.load(root, "digest_bad")

      assert text =~ "Plugins.DigestBad.Extension.jobs/0"
      assert Registry.status("digest_bad").status == :off
    end
  end

  describe "Cron.previous_fire_at_or_before/3" do
    test "is the latest matching minute at or before now" do
      {:ok, spec} = Cron.parse("0 2 * * *")

      assert {:ok, ~U[2026-03-10 02:00:00.000000Z]} =
               Cron.previous_fire_at_or_before(~U[2026-03-10 02:00:40Z], spec)

      assert {:ok, ~U[2026-03-09 02:00:00.000000Z]} =
               Cron.previous_fire_at_or_before(~U[2026-03-10 01:59:59Z], spec)
    end

    test "reads the schedule in a named zone across a daylight-saving change" do
      {:ok, spec} = Cron.parse("30 23 * * *")
      # 2026-03-09 02:00Z is 22:00 on the 8th in New York, the day it springs
      # forward (23 hours long). The latest 23:30 is the 7th's, still EST: 04:30Z.
      assert {:ok, ~U[2026-03-08 04:30:00.000000Z]} =
               Cron.previous_fire_at_or_before(~U[2026-03-09 02:00:00Z], spec,
                 timezone: "America/New_York"
               )
    end
  end
end
