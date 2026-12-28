defmodule Platform.AgentJobs.ReportTest do
  @moduledoc """
  One report per run, where it goes, and every sentence in it (task 01a2a5fc
  stage 2). The wording is agreed with the product: a changed string here is a
  changed product.

  NOT async: runtime presence and the agent host's state are node-wide.
  """
  use Platform.DataCase, async: false

  import Platform.AgentJobFixtures

  alias Platform.AgentHost.State
  alias Platform.{AgentJobs, Chat}
  alias Platform.AgentJobs.{Dispatch, Job, Report, Run, Runs, Ticker, Words}
  alias Platform.Agents.Agent
  alias Platform.Chat.{AttentionRouter, Message}

  @now ~U[2027-01-11 12:00:00.000000Z]

  setup do
    on_exit(fn -> State.clear() end)
    ctx = agent_with_space!(%{name: "Ada"})
    job = job!(ctx, %{name: "Nightly review", schedule: "0 2 * * *"}, @now)
    Map.merge(ctx, %{job: job, due: job.next_due_at, me: {:agent, ctx.agent.id}})
  end

  defp at(minutes, from), do: DateTime.add(from, minutes * 60, :second)

  defp missed!(ctx) do
    {:ok, run} = Runs.claim(ctx.job.id, Repo.reload!(ctx.job).next_due_at)
    [ended] = Runs.expire(run.start_by)
    ended
  end

  defp ended!(ctx, status, attrs) do
    due = Repo.reload!(ctx.job).next_due_at
    {:ok, run} = Runs.claim(ctx.job.id, due)
    {:ok, _} = Runs.start(run.id, due)
    {:ok, run} = Runs.finish(run.id, status, attrs, at(14, due))
    run
  end

  defp messages(space \\ nil) do
    query = from(m in Message, where: fragment("?->>'kind'", m.metadata) == "timed_job_report")
    query = if space, do: from(m in query, where: m.space_id == ^space.id), else: query
    Repo.all(from(m in query, order_by: m.id))
  end

  defp post(run), do: Report.post(run, run.finished_at)

  defp lines(run) do
    {:ok, _} = post(run)
    Repo.get!(Message, run.report_message_id).content |> String.split("\n")
  end

  defp ticker! do
    start_supervised!(
      {Ticker,
       name: :agent_jobs_report_test,
       tick_ms: :manual,
       dispatcher: &Dispatch.wake/2,
       reporter: &Report.post/2}
    )
  end

  describe "exactly once" do
    test "a tick posts it, the next one doesn't", ctx do
      t = ticker!()
      Ticker.tick(t, now: ctx.due)
      Ticker.tick(t, now: at(30, ctx.due))
      Ticker.tick(t, now: at(31, ctx.due))

      assert [%Message{content_type: "system"} = message] = messages(ctx.space)
      assert [%Run{report_state: "posted"} = run] = Runs.list(ctx.job.id, 10)
      assert run.report_message_id == message.id
      assert run.report_space_id == ctx.space.id
      assert message.metadata["run_id"] == run.id
      assert message.author_participant_type == "system"
    end

    test "a crash after the insert doesn't post twice", ctx do
      run = missed!(ctx)
      {:ok, _} = post(run)

      # The message is there, the note that it is posted got lost.
      Repo.update_all(Run, set: [report_state: "due", reported_at: nil, report_space_id: nil])
      Ticker.tick(ticker!(), now: at(31, ctx.due))

      assert [_only_one] = messages()
      assert %Run{report_state: "posted", report_space_id: space_id} = Repo.reload!(run)
      assert space_id == ctx.space.id
    end

    test "a crash before the insert still posts", ctx do
      run = missed!(ctx)
      assert messages() == []
      Ticker.tick(ticker!(), now: at(31, ctx.due))
      assert [%Message{id: id}] = messages()
      assert id == run.report_message_id
    end

    test "two nodes post once", ctx do
      run = missed!(ctx)
      # Both hold the run as it was before either posted.
      assert {:ok, space_id} = post(run)
      assert {:ok, ^space_id} = post(run)
      assert [_] = messages()
    end

    test "the second insert under one id is refused", ctx do
      {:ok, system} =
        Platform.Orchestration.ExecutionSpace.ensure_system_participant(ctx.space.id)

      attrs = %{space_id: ctx.space.id, participant_id: system.id, content_type: "system"}
      id = Platform.Types.UUIDv7.generate()

      assert {:ok, %Message{id: ^id}} = Chat.post_message(Map.put(attrs, :content, "a"), id: id)
      assert {:error, changeset} = Chat.post_message(Map.put(attrs, :content, "b"), id: id)
      assert Keyword.has_key?(changeset.errors, :id)
    end

    test "an id sent in the attributes is ignored", ctx do
      participant = Chat.get_agent_participant(ctx.space.id, ctx.agent.id)
      id = Platform.Types.UUIDv7.generate()

      assert {:ok, message} =
               Chat.post_message(%{
                 id: id,
                 space_id: ctx.space.id,
                 participant_id: participant.id,
                 content_type: "text",
                 content: "hello"
               })

      refute message.id == id
    end

    test "a report that covers earlier misses is one message with the count", ctx do
      missed!(ctx)
      due = Repo.reload!(ctx.job).next_due_at
      Repo.update_all(Run, set: [finished_at: at(-60, due)])
      held = missed!(ctx)
      assert held.report_state == "held"

      t = ticker!()
      Ticker.tick(t, now: at(31, due))
      assert length(messages()) == 1

      passed = ended!(ctx, "passed", %{summary: "Done"})
      Ticker.tick(t, now: passed.finished_at)
      assert [_, %Message{id: id, content: content}] = messages()
      assert content =~ "\n1 earlier run was missed."
      assert %Run{report_state: "carried", report_message_id: ^id} = Repo.reload!(held)
    end
  end

  # The rule for held reports is pinned in runs_test; here it is read off the
  # messages people get.
  describe "an outage, in messages" do
    defp only_job!(ctx, attrs, now) do
      :ok = AgentJobs.delete(ctx.me, ctx.job.id)
      job!(ctx, attrs, now)
    end

    # The next due time comes, and its start window passes with nobody there.
    defp miss!(ticker, job) do
      %Job{next_due_at: due, start_within_min: window} = Repo.reload!(job)
      Ticker.tick(ticker, now: due)
      Ticker.tick(ticker, now: at(window, due))
      due
    end

    test "a 15-minute job that is offline for a day posts two reports at most, and the first run after it carries the count once",
         ctx do
      job = only_job!(ctx, %{schedule: "*/15 * * * *", start_within_min: 5}, @now)
      t = ticker!()
      for _ <- 1..96, do: miss!(t, job)

      assert [first, second] = messages(ctx.space)
      refute first.content =~ "earlier"
      # Held for 20 hours after the first one ended.
      assert second.content =~ "\n79 earlier runs were also missed."

      online!(ctx)

      for {summary, line?} <- [{"Back", true}, {"Again", false}] do
        due = Repo.reload!(job).next_due_at
        Ticker.tick(t, now: due)
        [run | _] = Runs.list(job.id, 1)
        {:ok, _} = Runs.start(run.id, due)
        {:ok, _} = Runs.finish(run.id, "passed", %{summary: summary}, at(1, due))
        Ticker.tick(t, now: at(1, due))
        content = List.last(messages(ctx.space)).content
        assert content =~ summary
        assert content =~ "\n15 earlier runs were missed." == line?
      end

      assert length(messages()) == 4
    end

    test "a daily job reports each missed run, across a clock change too", ctx do
      zone = %{schedule: "0 2 * * *", time_zone: "Europe/Paris"}
      job = only_job!(ctx, zone, ~U[2027-03-26 12:00:00.000000Z])
      t = ticker!()
      for _ <- 1..3, do: miss!(t, job)

      assert ["Due 27 Mar, 02:00 CET", "Due 28 Mar, 03:00 CEST", "Due 29 Mar, 02:00 CEST"] ==
               for(m <- messages(), do: m.content |> String.split(["\n", " · "]) |> Enum.at(3))
    end

    test "a restart doesn't post a run that is held back", ctx do
      job = only_job!(ctx, %{schedule: "0 * * * *"}, @now)
      t = ticker!()
      miss!(t, job)
      due = miss!(t, job)
      assert [_] = messages()

      stop_supervised!(Ticker)
      Ticker.tick(ticker!(), now: at(31, due))
      assert [_] = messages()
      assert [%Run{report_state: "held"} | _] = Runs.list(job.id, 1)
    end
  end

  describe "where it goes" do
    test "no agent is routed", ctx do
      other = agent!()
      join!(ctx.space, other)
      run = missed!(ctx)
      {:ok, _} = post(run)
      message = Repo.get!(Message, run.report_message_id)
      assert message.metadata["attention"] == "none"
      assert AttentionRouter.caller_suppressed?(message)
    end

    test "it is unread for the people there", ctx do
      {:ok, _} =
        Chat.add_participant(ctx.space.id, %{
          participant_type: "user",
          participant_id: ctx.owner.id,
          joined_at: DateTime.utc_now()
        })

      unread = fn -> Map.get(Chat.unread_counts_for_user(ctx.owner.id), ctx.space.id, 0) end
      before = unread.()
      {:ok, _} = post(missed!(ctx))
      assert unread.() == before + 1
    end

    test "an archived space falls back to the owner's DM", ctx do
      {:ok, dm} = Chat.find_or_create_dm(ctx.owner.id, "agent", ctx.agent.id)
      run = missed!(ctx)
      {:ok, _} = Chat.archive_space(ctx.space)

      assert post(run) == {:ok, dm.id}
      assert [_] = messages(dm)
      assert messages(ctx.space) == []
      assert Repo.reload!(run).report_space_id == dm.id
    end

    test "without a DM nothing is posted and none is opened; the run is kept", ctx do
      run = missed!(ctx)
      {:ok, _} = Chat.archive_space(ctx.space)
      spaces = Repo.aggregate(Platform.Chat.Space, :count)

      assert post(run) == {:ok, nil}
      assert messages() == []
      assert Repo.aggregate(Platform.Chat.Space, :count) == spaces
      assert %Run{report_state: "posted", report_space_id: nil} = Repo.reload!(run)
    end

    test "an agent removed from a space that is still there: one report in it", ctx do
      online!(ctx)
      Repo.delete!(Chat.get_agent_participant(ctx.space.id, ctx.agent.id))
      t = ticker!()
      for minutes <- [0, 1, 2], do: Ticker.tick(t, now: at(minutes, ctx.due))

      assert [%Message{content: content}] = messages(ctx.space)
      assert content =~ "This job is paused because Ada can no longer post in its space."
      assert Chat.get_agent_participant(ctx.space.id, ctx.agent.id) == nil
    end
  end

  describe "why a run was missed" do
    for {name, sentence} <- [
          {"offline", "Ada was offline."},
          {"signed out", "Ada was not signed in."},
          {"stopped by the host", "Ada was stopped."},
          {"told to stop", "Ada was stopped."},
          {"paused", "Ada was paused."},
          {"paused by the spending guard", "Ada was paused."},
          {"refused model call", "Ada's AI model was not available."},
          {"model call without an answer", "The AI service didn't answer."},
          {"nothing core can see", "Not known."}
        ] do
      test "#{name}: #{sentence}", ctx do
        {:ok, run} = Runs.claim(ctx.job.id, ctx.due)
        online!(ctx)
        cause!(unquote(name), ctx)

        assert [ended] = Runs.expire(run.start_by)

        assert lines(ended) == [
                 "Missed · Nightly review",
                 "Ada · Due 12 Jan, 02:00 UTC · Run did not start",
                 "Reason: " <> unquote(sentence)
               ]
      end
    end

    defp cause!("offline", ctx), do: offline!(ctx)
    defp cause!("signed out", ctx), do: State.put(ctx.agent.id, :needs_login)
    defp cause!("stopped by the host", ctx), do: State.put(ctx.agent.id, :stopped)

    defp cause!("told to stop", ctx) do
      offline!(ctx)
      set = [managed_by: "install", desired_state: "stopped"]

      Repo.update_all(from(r in Platform.Agents.AgentRuntime, where: r.id == ^ctx.runtime.id),
        set: set
      )
    end

    defp cause!("paused", _ctx), do: Repo.update_all(Agent, set: [status: "paused"])

    defp cause!("paused by the spending guard", _ctx),
      do: Repo.update_all(Agent, set: [metadata: %{"usage" => %{"paused_at" => "2027-01-12"}}])

    defp cause!("refused model call", ctx), do: calls!(ctx, [{:refused, 0}])
    defp cause!("model call without an answer", ctx), do: calls!(ctx, [{:no_answer, 0}])
    defp cause!("nothing core can see", _ctx), do: :ok

    test "Ada was still busy with another timed job.", ctx do
      online!(ctx)
      other = job!(ctx, %{schedule: "0 2 * * *", finish_within_min: 720}, @now)
      {:ok, first} = Runs.claim(other.id, ctx.due)
      {:ok, _} = Runs.start(first.id, ctx.due)
      {:ok, run} = Runs.claim(ctx.job.id, ctx.due)
      assert Runs.expire(run.start_by) == []
      assert [ended] = Runs.expire(at(6 * 60, ctx.due))

      assert lines(ended) == [
               "Missed · Nightly review",
               "Ada · Due 12 Jan, 02:00 UTC · Run did not start",
               "Reason: Ada was still busy with another timed job."
             ]
    end

    test "Burrow was not running.", ctx do
      {:ok, run} = Runs.claim(ctx.job.id, at(4 * 60, ctx.due))
      assert "Reason: Burrow was not running." in lines(run)
    end

    test "The run before it was still going.", ctx do
      {:ok, _} = AgentJobs.update(ctx.me, ctx.job.id, %{schedule: "0 * * * *"}, now: @now)
      due = Repo.reload!(ctx.job).next_due_at
      {:ok, first} = Runs.claim(ctx.job.id, due)
      {:ok, _} = Runs.start(first.id, at(29, due))
      {:ok, second} = Runs.claim(ctx.job.id, at(60, due))
      assert "Reason: The run before it was still going." in lines(second)
    end

    # Model calls that ended this many minutes after the due time.
    defp calls!(ctx, calls) do
      for {ended, minutes} <- calls,
          do: assert(Runs.model_call(ctx.agent.id, ended, at(minutes, ctx.due)) == :ok)
    end

    defp cause_after!(ctx, calls) do
      {:ok, run} = Runs.claim(ctx.job.id, ctx.due)
      calls!(ctx, calls)
      assert [%Run{status: "missed", cause: cause}] = Runs.expire(run.start_by)
      cause
    end

    for {calls, cause} <- [
          # The last call counts.
          {[no_answer: 1, answered: 2], "not_known"},
          {[refused: 1, answered: 2], "not_known"},
          {[answered: 1, no_answer: 2], "model_no_answer"},
          {[no_answer: 1, answered: 2, no_answer: 3], "model_no_answer"},
          # A refusal says more than no answer, whichever came first.
          {[refused: 1, no_answer: 2], "model_unavailable"},
          {[no_answer: 1, refused: 2], "model_unavailable"},
          # Not in the start window any more.
          {[no_answer: 30], "not_known"},
          {[refused: 30], "not_known"},
          {[no_answer: 29], "model_no_answer"}
        ] do
      test "model calls #{inspect(calls)}: #{cause}", ctx do
        online!(ctx)
        assert cause_after!(ctx, unquote(calls)) == unquote(cause)
      end
    end

    test "a call before the due time explains nothing", ctx do
      online!(ctx)
      calls!(ctx, no_answer: -1, refused: -1)
      assert cause_after!(ctx, []) == "not_known"
    end

    test "what core knows better stays: the agent was offline", ctx do
      assert cause_after!(ctx, no_answer: 1) == "agent_offline"
    end

    test "another agent's calls say nothing about this one's run", ctx do
      online!(ctx)
      {:ok, run} = Runs.claim(ctx.job.id, ctx.due)
      calls!(%{ctx | agent: agent!()}, no_answer: 1)
      assert Repo.reload!(run).core_check == nil
    end

    test "a started run: only calls from its start to its finish time count", ctx do
      online!(ctx)

      for {calls, sentence} <- [
            {[no_answer: 15], "The AI service didn't answer."},
            {[refused: 15], "Ada's AI model was not available."},
            {[no_answer: 15, answered: 16], "Not known."},
            # From the start window, before it started at 10.
            {[no_answer: 9], "Not known."},
            # It had until 70.
            {[no_answer: 70], "Not known."},
            {[no_answer: 69], "The AI service didn't answer."}
          ] do
        due = Repo.reload!(ctx.job).next_due_at
        ctx = %{ctx | due: due}
        {:ok, run} = Runs.claim(ctx.job.id, due)
        {before, later} = Enum.split_with(calls, fn {_, minutes} -> minutes < 10 end)
        calls!(ctx, before)
        {:ok, run} = Runs.start(run.id, at(10, due))
        calls!(ctx, later)
        assert [%Run{status: "failed", cause: "no_result"} = ended] = Runs.expire(run.finish_by)
        assert Words.reason(ended, "Ada") == "Reason: " <> sentence, inspect(calls)
        {:ok, _} = AgentJobs.turn_on(ctx.me, ctx.job.id, now: at(0, ended.finished_at))
      end
    end

    test "a run that delivered is passed, whatever a call in between came to", ctx do
      for ended <- [:no_answer, :refused] do
        due = Repo.reload!(ctx.job).next_due_at
        {:ok, run} = Runs.claim(ctx.job.id, due)
        calls!(%{ctx | due: due}, [{ended, 0}])
        {:ok, _} = Runs.start(run.id, due)
        calls!(%{ctx | due: due}, [{ended, 1}])
        {:ok, passed} = Runs.finish(run.id, "passed", %{summary: "Done"}, at(2, due))
        assert %Run{status: "passed", cause: nil, core_check: nil} = passed
        assert Words.reason(passed, "Ada") == nil
        # And afterwards nothing is noted on it.
        calls!(%{ctx | due: due}, [{ended, 3}])
        assert Repo.reload!(passed).core_check == nil
      end
    end
  end

  describe "every line, verbatim" do
    test "passed, with the summary and links", ctx do
      canvas = Platform.Types.UUIDv7.generate()
      file = Platform.Types.UUIDv7.generate()

      artifacts = [
        %{"kind" => "canvas", "id" => canvas, "name" => "Find[ings]", "problem" => nil},
        %{"kind" => "file", "id" => file, "name" => "a.txt", "problem" => nil}
      ]

      run = ended!(ctx, "passed", %{summary: "Three findings.\n", artifacts: artifacts})

      assert lines(run) == [
               "Passed · Nightly review",
               "Ada · Due 12 Jan, 02:00 UTC · Finished at 02:14",
               "Three findings.",
               "Output: [Find ings ](/canvases/#{canvas}), [a.txt](/chat/attachments/#{file})"
             ]
    end

    test "failed: the check, the agent, the deadline", ctx do
      check = %{
        cause: "check",
        agent_check: %{"passed" => false, "notes" => "Two links are dead."},
        core_check: %{"passed" => true, "problems" => []}
      }

      assert lines(ended!(ctx, "failed", check)) == [
               "Failed · Nightly review",
               "Ada · Due 12 Jan, 02:00 UTC · The check did not pass",
               "Check: Two links are dead."
             ]

      assert "Ada · Due 13 Jan, 02:00 UTC · Ada could not finish the work" in lines(
               ended!(ctx, "failed", %{cause: "agent_failed"})
             )

      due = Repo.reload!(ctx.job).next_due_at
      {:ok, run} = Runs.claim(ctx.job.id, due)
      {:ok, run} = Runs.start(run.id, due)
      [ended] = Runs.expire(run.finish_by)

      assert lines(ended) == [
               "Failed · Nightly review",
               "Ada · Due 14 Jan, 02:00 UTC · Run started but did not finish by 03:00",
               "Reason: Ada was offline."
             ]
    end

    test "empty: why, before anything the agent wrote", ctx do
      attrs = %{summary: "The file is ready.", artifacts: [empty("file")]}

      assert lines(ended!(ctx, "empty", attrs)) == [
               "Empty · Nightly review",
               "Ada · Due 12 Jan, 02:00 UTC · Run finished without a result",
               "Reason: The file is empty.",
               "The file is ready."
             ]
    end

    test "each way to be empty has its reason", _ctx do
      for {kinds, sentence} <- [
            {[], "There was no text, file or canvas."},
            {["file"], "The file is empty."},
            {["canvas"], "The canvas is empty."},
            {["file", "file"], "The files are empty."},
            {["canvas", "canvas"], "The canvases are empty."},
            {["canvas", "file"], "The file and the canvas are empty."},
            {["canvas", "file", "file"], "The files and the canvas are empty."}
          ] do
        run = %Run{status: "empty", artifacts: Enum.map(kinds, &empty/1)}
        assert Words.reason(run, "Ada") == "Reason: " <> sentence
      end

      assert Words.reason(%Run{status: "empty", artifacts: nil}, "Ada") ==
               "Reason: There was no text, file or canvas."
    end

    defp empty(kind) do
      id = Platform.Types.UUIDv7.generate()
      %{"kind" => kind, "id" => id, "name" => "out", "problem" => "empty"}
    end

    test "started late, and earlier runs also missed", ctx do
      now = at(3 * 24 * 60 + 10, ctx.due)
      {:ok, run} = Runs.claim(ctx.job.id, now)
      {:ok, _} = Runs.start(run.id, at(10, now))
      {:ok, run} = Runs.finish(run.id, "passed", %{}, at(11, now))
      assert ["Started late, at 02:20.", "3 earlier runs were missed."] = Enum.drop(lines(run), 2)

      for {n, line} <- [
            {1, "1 earlier run was also missed."},
            {3, "3 earlier runs were also missed."}
          ] do
        missed = %Run{status: "missed", missed_before: n}
        assert Words.extra_lines(missed, ctx.job, "Ada") == [line]
      end

      one = %Run{status: "failed", missed_before: 1}
      assert Words.extra_lines(one, ctx.job, "Ada") == ["1 earlier run was missed."]
    end

    test "the lines of a job that stops", ctx do
      runs = for _ <- 1..5, do: ended!(ctx, "empty", %{})
      paused = "This job is paused after 5 runs in a row without a passed result."
      refute paused in lines(Enum.at(runs, 3))
      assert paused in lines(List.last(runs))

      {:ok, _} = AgentJobs.turn_on(ctx.me, ctx.job.id, now: List.last(runs).due_at)
      # It still says so when it is read later.
      assert paused in Words.extra_lines(Repo.reload!(List.last(runs)), ctx.job, "Ada")

      Repo.update_all(Agent, set: [status: "paused"])
      {:ok, waits} = Runs.claim(ctx.job.id, Repo.reload!(ctx.job).next_due_at)

      assert ["Reason: Ada was paused.", "This job waits until Ada is active again."] =
               Enum.drop(lines(waits), 2)
    end

    test "a schedule or zone that is no longer valid: in UTC, without a reason", ctx do
      Repo.update_all(Job, set: [time_zone: "Mars/Olympus"])
      {:ok, run} = Runs.claim(ctx.job.id, ctx.due)

      assert lines(run) == [
               "Missed · Nightly review",
               "Ada · Due 12 Jan, 02:00 UTC · Run did not start",
               "This job is paused because its schedule or time zone is no longer valid. Ask Ada to set it up again."
             ]
    end

    test "what core found, in the right number", _ctx do
      line = fn problem ->
        run = %Run{
          status: "failed",
          cause: "check",
          agent_check: %{"passed" => true, "notes" => "ok"},
          core_check: %{"problems" => [problem]}
        }

        assert [line] = Words.check_lines(run, "Ada")
        line
      end

      few = fn kind, expected, found ->
        line.(%{"problem" => "too_few", "kind" => kind, "expected" => expected, "found" => found})
      end

      assert line.(%{"problem" => "before_start", "name" => "a"}) == "a was made before this run."
      assert line.(%{"problem" => "not_by_agent", "name" => "a"}) == "a was not made by Ada."
      assert line.(%{"problem" => "not_found", "name" => "a"}) == "a was not found."
      assert line.(%{"problem" => "empty", "name" => "a"}) == "a is empty."
      assert few.("file", 2, 1) == "Expected 2 files, but only 1 was made."
      assert few.("file", 5, 3) == "Expected 5 files, but only 3 were made."
      assert few.("file", 1, 0) == "Expected 1 file, but none was made."
      assert few.("file", 2, 0) == "Expected 2 files, but none were made."
      assert few.("canvas", 1, 0) == "Expected 1 canvas, but none was made."
      assert few.("canvas", 3, 1) == "Expected 3 canvases, but only 1 was made."

      silent = %Run{
        status: "failed",
        cause: "check",
        agent_check: %{"passed" => true, "notes" => nil},
        core_check: %{"problems" => []}
      }

      assert Words.check_lines(silent, "Ada") == ["Ada did not say what was checked."]
    end

    test "times are in the job's zone, which is always named" do
      at = ~U[2027-07-01 00:00:00.000000Z]
      zoned = &Words.date_time(at, %Job{time_zone: &1})
      assert zoned.("Europe/Paris") == "1 Jul, 02:00 CEST"
      assert zoned.("America/Sao_Paulo") == "30 Jun, 21:00 UTC-03"
      assert zoned.("Mars/Olympus") == "1 Jul, 00:00 UTC"
    end
  end
end
