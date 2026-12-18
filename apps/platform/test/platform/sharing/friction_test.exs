defmodule Platform.Sharing.FrictionTest do
  @moduledoc """
  Task 01a1b678 stage 3: agent friction reports. Repeated friction files ONE
  report through `Platform.Feedback.Submission` (the `feedback_submit` path)
  against the `Req.Test` broker stub; later occurrences dedupe; the window,
  the per-install weekly cap and the off switch hold.

  async: false: flips `:feedback_policy`, `:feedback_rate_limits` and
  `:friction_reports`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Agents.Agent
  alias Platform.Chat.Message
  alias Platform.Federation.ToolArguments
  alias Platform.Federation.ToolCallRecord
  alias Platform.Repo
  alias Platform.Sharing
  alias Platform.Sharing.{Friction, FrictionEvent, FrictionReport}

  @broker Platform.Feedback.GithubPublisher.Broker

  # Pinned from unmodified origin/main (5b3e5121e): the submission
  # fingerprint of the stage_list:no_current_plan report under threshold 3,
  # window 7, and the friction event fingerprint of that subject. Literals,
  # never recomputed: a change to either means existing issues stop deduping.
  @pinned_submission_fp "36654068047d9bf8388e27edcea6e902c8597d2456ae994a870eb5152776567d"
  @pinned_event_fp "cb171532174c9db6216e47949b82799bd989d19fb0822ac56079e20cf20f651f"

  setup do
    saved =
      for key <- [:feedback_policy, :feedback_rate_limits, :friction_reports],
          do: {key, Application.fetch_env(:platform, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:platform, key, v)
          :error -> Application.delete_env(:platform, key)
        end
      end
    end)

    Application.put_env(:platform, :feedback_policy, "quarantined")
    Application.put_env(:platform, :feedback_rate_limits, per_actor: 50, per_installation: 50)

    # Most cases here file from 3 same-day failures by one agent, so they
    # set the spread knobs explicitly; "the spread rule" runs on the defaults.
    Application.put_env(:platform, :friction_reports,
      threshold: 3,
      window_days: 7,
      max_reports_per_install_per_week: 2,
      min_counted: 3,
      min_distinct_days: 1,
      min_distinct_agents: 1
    )

    {:ok, _} = Sharing.set(:friction_reports, true, :system)

    test_pid = self()
    counter = :counters.new(1, [])

    Req.Test.stub(@broker, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:broker, conn.method, raw})
      :counters.add(counter, 1, 1)

      Req.Test.json(Plug.Conn.put_status(conn, 201), %{
        "repository" => "GetBurrowing/core",
        "issue_number" => 2000 + :counters.get(counter, 1)
      })
    end)

    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "friction-#{System.unique_integer([:positive])}",
        name: "Friction agent",
        status: "active"
      })
      |> Repo.insert!()

    %{agent: agent, ctx: %{agent: agent}, broker_calls: counter}
  end

  defp posts do
    receive do
      {:broker, "POST", raw} -> [Jason.decode!(raw) | posts()]
    after
      0 -> []
    end
  end

  defp fail(ctx, tool \\ "task_get", error \\ %{code: :not_found}, opts \\ []) do
    {:ok, outcome} = Friction.record_tool_failure(tool, error, ctx, opts)
    outcome
  end

  defp event_count, do: Repo.aggregate(FrictionEvent, :count)

  describe "threshold and dedupe" do
    test "3 identical failures file exactly one report; the 4th and 5th dedupe", %{ctx: ctx} do
      assert fail(ctx) == :below_threshold
      assert fail(ctx) == :below_threshold
      assert posts() == []

      assert fail(ctx) == :filed
      assert [body] = posts()
      assert inspect(body) =~ "task_get"
      assert inspect(body) =~ "not_found"

      assert fail(ctx) == :deduped
      assert fail(ctx) == :deduped
      assert posts() == []

      assert %{filed: 1, deduped: 2, rate_limited: 0, refused: 0} = Friction.counts()
    end

    test "a different error code on the same tool is a different fingerprint", %{ctx: ctx} do
      for _ <- 1..2, do: fail(ctx)
      assert fail(ctx, "task_get", %{code: :forbidden}) == :below_threshold
      assert posts() == []
    end

    test "free-text errors are reduced to a bounded code, never their text", %{ctx: ctx} do
      for _ <- 1..3, do: fail(ctx, "task_get", "secret text a@example.com")
      assert [body] = posts()
      refute inspect(body) =~ "secret text"
      refute inspect(body) =~ "example.com"
      assert Friction.error_code(%{code: "Has Spaces and more"}) == "error"
      assert Friction.error_code(:not_found) == "not_found"
    end
  end

  describe "the window" do
    test "occurrences older than window_days do not count; one just inside does", %{ctx: ctx} do
      now = DateTime.utc_now()
      at_edge = DateTime.add(now, -7 * 86_400, :second)
      inside = DateTime.add(at_edge, 1, :second)

      fail_at = fn at -> fail(ctx, "space_get_context", %{code: :timeout}, now: at) end

      assert fail_at.(at_edge) == :below_threshold
      assert fail_at.(inside) == :below_threshold
      # Seen from `now`, the one at exactly the window's start is outside it:
      # two in the window, not three.
      assert fail_at.(now) == :below_threshold
      assert posts() == []

      assert fail_at.(now) == :filed
      assert [_] = posts()
    end
  end

  describe "the per-install weekly cap" do
    test "a third new problem in a week is held back; an already-filed one still dedupes",
         %{ctx: ctx} do
      for tool <- ~w(tool_a tool_b), _ <- 1..2, do: fail(ctx, tool)
      assert fail(ctx, "tool_a") == :filed
      assert fail(ctx, "tool_b") == :filed
      assert length(posts()) == 2

      for _ <- 1..2, do: fail(ctx, "tool_c")
      assert fail(ctx, "tool_c") == :rate_limited
      assert fail(ctx, "tool_a") == :deduped
      assert posts() == []

      assert %{filed: 2, deduped: 1, rate_limited: 1} = Friction.counts()
    end
  end

  describe "the off switch" do
    test "the owner's switch off files and records nothing", %{ctx: ctx} do
      {:ok, _} = Sharing.set(:friction_reports, false, :system)

      for _ <- 1..5, do: assert(fail(ctx) == :disabled)
      assert posts() == []
      assert event_count() == 0
      assert Repo.aggregate(FrictionReport, :count) == 0
    end

    test "the feedback policy off files and records nothing", %{ctx: ctx} do
      Application.put_env(:platform, :feedback_policy, "disabled")

      for _ <- 1..5, do: assert(fail(ctx) == :disabled)
      assert posts() == []
      assert event_count() == 0
    end
  end

  describe "questions" do
    setup %{agent: agent} do
      {:ok, space} =
        Platform.Chat.create_space(%{
          name: "Questions",
          slug: "friction-q-#{System.unique_integer([:positive])}",
          kind: "channel",
          org_id: Platform.TenancyFixtures.acme_org_id()
        })

      {:ok, person} =
        Platform.Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: Ecto.UUID.generate(),
          display_name: "Person",
          joined_at: DateTime.utc_now()
        })

      {:ok, bot} =
        Platform.Chat.add_participant(space.id, %{
          participant_type: "agent",
          participant_id: agent.id,
          display_name: agent.name,
          joined_at: DateTime.utc_now()
        })

      %{person: person, bot: bot}
    end

    test "the same question three times, however punctuated, files one report without its text",
         %{agent: agent, person: person} do
      ask = fn text ->
        {:ok, outcome} =
          Friction.record_question(agent, %Message{content: text, participant_id: person.id})

        outcome
      end

      assert ask.("@[Friction agent] How do I invite my team?") == :below_threshold
      assert ask.("how do I invite my team??") == :below_threshold
      assert ask.("How do  I invite my TEAM ?") == :filed
      assert [body] = posts()
      refute inspect(body) =~ "invite"
      assert ask.("how do i invite my team?") == :deduped
    end

    test "statements, short texts and agent-authored questions are not counted",
         %{agent: agent, person: person, bot: bot} do
      assert {:ok, :ignored} =
               Friction.record_question(agent, %Message{
                 content: "thanks",
                 participant_id: person.id
               })

      assert {:ok, :ignored} =
               Friction.record_question(agent, %Message{
                 content: "why?",
                 participant_id: person.id
               })

      for _ <- 1..3 do
        assert {:ok, :ignored} =
                 Friction.record_question(agent, %Message{
                   content: "can you check the build?",
                   participant_id: bot.id
                 })
      end

      assert event_count() == 0
    end
  end

  describe "the dispatch hook" do
    test "a tool call failing through ToolArguments.dispatch/3 is an occurrence", %{ctx: ctx} do
      args = %{"task_id" => Ecto.UUID.generate()}

      for _ <- 1..3, do: assert({:error, _} = ToolArguments.dispatch("task_get", args, ctx))

      assert [_] = posts()

      assert [%{kind: "tool_failure", subject: "task_get:" <> _}] =
               Repo.all(
                 from(r in FrictionEvent,
                   distinct: true,
                   select: %{kind: r.kind, subject: r.subject}
                 )
               )
    end
  end

  describe "recovered failures" do
    # One refusal the agent recovers from, in the order the real path writes
    # it: the friction event during dispatch, the call's own ledger row after
    # it returns, then the agent's ok retry `ok_after` seconds later.
    defp refusal(ctx, agent, at, opts) do
      call_id = Platform.Types.UUIDv7.generate()
      task_id = Keyword.get(opts, :task_id)
      tool = Keyword.get(opts, :tool, "stage_list")
      sent = Keyword.get(opts, :sent, tool)

      outcome =
        fail(Map.put(ctx, :tool_call_id, call_id), tool, %{code: :no_current_plan}, now: at)

      ledger_row(call_id, agent.id, sent, "error", task_id, at)

      ledger_row(
        Platform.Types.UUIDv7.generate(),
        Keyword.get(opts, :ok_agent_id, agent.id),
        Keyword.get(opts, :ok_tool, sent),
        "ok",
        Keyword.get(opts, :ok_task_id, task_id),
        DateTime.add(at, Keyword.get(opts, :ok_after, 60), :second)
      )

      outcome
    end

    defp ledger_row(id, agent_id, tool, status, task_id, at) do
      Repo.insert!(%ToolCallRecord{
        id: id,
        runtime_id: "rt-friction",
        agent_id: agent_id,
        tool: tool,
        status: status,
        task_id: task_id,
        attribution: if(task_id, do: "explicit_arg", else: "unattributed"),
        inserted_at: at
      })
    end

    defp three_refusals(ctx, agent, opts) do
      base = DateTime.add(DateTime.utc_now(), -3600, :second)
      for i <- 0..2, do: refusal(ctx, agent, DateTime.add(base, i * 1200, :second), opts)
    end

    test "three refusals each followed by an ok retry file nothing",
         %{ctx: ctx, agent: agent} do
      task_id = Ecto.UUID.generate()

      assert three_refusals(ctx, agent, task_id: task_id) ==
               [:below_threshold, :below_threshold, :below_threshold]

      assert posts() == []
      assert Repo.aggregate(FrictionReport, :count) == 0
      # Every event keeps only its call's ledger id.
      assert Repo.all(from(e in FrictionEvent, where: is_nil(e.tool_call_id))) == []
    end

    test "a nil task is recovered by a nil-task retry", %{ctx: ctx, agent: agent} do
      assert three_refusals(ctx, agent, []) == List.duplicate(:below_threshold, 3)
      assert posts() == []
    end

    test "an ok retry on a different task does not recover", %{ctx: ctx, agent: agent} do
      assert [_, _, :filed] =
               three_refusals(ctx, agent,
                 task_id: Ecto.UUID.generate(),
                 ok_task_id: Ecto.UUID.generate()
               )

      assert [_] = posts()
    end

    test "an ok call by a different agent does not recover", %{ctx: ctx, agent: agent} do
      assert [_, _, :filed] =
               three_refusals(ctx, agent, ok_agent_id: Ecto.UUID.generate())

      assert [_] = posts()
    end

    test "an ok retry after recovery_minutes does not recover", %{ctx: ctx, agent: agent} do
      assert [_, _, :filed] = three_refusals(ctx, agent, ok_after: 10 * 60 + 1)
      assert [_] = posts()
    end

    test "an ok retry under the tool's alias name recovers", %{ctx: ctx, agent: agent} do
      assert three_refusals(ctx, agent,
               tool: "burrow_run",
               sent: "suite_run",
               ok_tool: "burrow_run"
             ) ==
               List.duplicate(:below_threshold, 3)

      assert posts() == []
    end

    test "the dispatch hook stores the call's tool_call_id", %{ctx: ctx} do
      call_id = Platform.Types.UUIDv7.generate()
      args = %{"task_id" => Ecto.UUID.generate()}

      assert {:error, _} =
               ToolArguments.dispatch("task_get", args, Map.put(ctx, :tool_call_id, call_id))

      assert [%FrictionEvent{tool_call_id: ^call_id}] = Repo.all(FrictionEvent)
    end
  end

  describe "the spread rule and the recovery bucket (default knobs)" do
    setup do
      Application.put_env(:platform, :friction_reports,
        threshold: 3,
        window_days: 7,
        max_reports_per_install_per_week: 5
      )

      day0 = DateTime.new!(Date.add(Date.utc_today(), -2), ~T[10:00:00.000000], "Etc/UTC")
      %{day0: day0, day1: DateTime.add(day0, 86_400, :second)}
    end

    # A refusal the agent never got past: its event and its error ledger row,
    # no ok call after it.
    defp stuck(ctx, agent, at) do
      call_id = Platform.Types.UUIDv7.generate()

      outcome =
        fail(Map.put(ctx, :tool_call_id, call_id), "stage_list", %{code: :no_current_plan},
          now: at
        )

      ledger_row(call_id, agent.id, "stage_list", "error", nil, at)
      outcome
    end

    defp minutes(at, n), do: DateTime.add(at, n * 60, :second)

    defp other_agent do
      %Agent{}
      |> Agent.changeset(%{
        slug: "friction-other-#{System.unique_integer([:positive])}",
        name: "Other friction agent",
        status: "active"
      })
      |> Repo.insert!()
    end

    defp diagnostics_content(body), do: get_in(body, ["submission", "diagnostics", "content"])

    test "5 stuck failures over 2 days file one report saying none recovered, naming nobody",
         %{ctx: ctx, agent: agent, day0: day0, day1: day1} do
      times = [day0, minutes(day0, 30), minutes(day0, 60), day1, minutes(day1, 30)]

      assert Enum.map(times, &stuck(ctx, agent, &1)) ==
               List.duplicate(:below_threshold, 4) ++ [:filed]

      assert [body] = posts()
      submission = body["submission"]

      assert submission["diagnostics"]["scope"] == "tool_call"
      assert diagnostics_content(body) =~ "none recovered"

      {:ok, hostname} = :inet.gethostname()

      identifiers =
        [agent.id, agent.slug, agent.name, to_string(hostname)] ++
          Enum.filter(
            [body["installation"], Platform.Feedback.GithubPublisher.config(:installation_label)],
            &is_binary/1
          )

      text =
        Enum.map_join(
          ["title", "observed_behavior", "expected_behavior", "version_environment"],
          "\n",
          &submission[&1]
        ) <> "\n" <> diagnostics_content(body)

      for id <- identifiers, do: refute(text =~ id, "issue text carries #{inspect(id)}")
    end

    test "the fingerprints of an existing subject are unchanged (pinned literals)",
         %{ctx: ctx, agent: agent, day0: day0, day1: day1} do
      for at <- [day0, minutes(day0, 30), minutes(day0, 60), day1, minutes(day1, 30)],
          do: stuck(ctx, agent, at)

      assert [body] = posts()
      assert body["fingerprint"] == @pinned_submission_fp

      {:ok, sanitized, _} = Platform.Feedback.Submission.normalize(body["submission"])
      assert Platform.Feedback.Submission.fingerprint(sanitized) == @pinned_submission_fp

      assert Repo.all(from(e in FrictionEvent, distinct: true, select: e.fingerprint)) ==
               [@pinned_event_fp]
    end

    test "5 failures on one day by one agent file nothing", %{ctx: ctx, agent: agent, day0: day0} do
      outcomes = for i <- 0..4, do: stuck(ctx, agent, minutes(day0, i * 20))
      assert outcomes == List.duplicate(:below_threshold, 5)
      assert posts() == []
      assert Repo.aggregate(FrictionReport, :count) == 0
    end

    test "5 failures on one day by two agents file a report",
         %{ctx: ctx, agent: agent, day0: day0} do
      other = other_agent()

      outcomes =
        for i <- 0..4 do
          {c, a} = if rem(i, 2) == 0, do: {ctx, agent}, else: {%{agent: other}, other}
          stuck(c, a, minutes(day0, i * 20))
        end

      assert outcomes == List.duplicate(:below_threshold, 4) ++ [:filed]
      assert [_] = posts()
    end

    test "recovered failures do not count toward min_counted; the bucket reads some",
         %{ctx: ctx, agent: agent, day0: day0, day1: day1} do
      # 3 recovered refusals and 4 stuck failures over two days: 4 counted.
      recovered = for i <- 0..2, do: refusal(ctx, agent, minutes(day0, i * 20), [])

      stuck_four =
        for at <- [minutes(day0, 120), minutes(day0, 140), day1, minutes(day1, 20)],
            do: stuck(ctx, agent, at)

      assert recovered ++ stuck_four == List.duplicate(:below_threshold, 7)
      assert posts() == []

      # The 5th stuck one qualifies; 3 of 8 recovered is some.
      assert stuck(ctx, agent, minutes(day1, 40)) == :filed
      assert [body] = posts()
      assert diagnostics_content(body) =~ "some recovered within 10 min"
      refute diagnostics_content(body) =~ "most"
    end

    test "more than half recovered reads most", %{ctx: ctx, agent: agent, day0: day0, day1: day1} do
      for i <- 0..5, do: refusal(ctx, agent, minutes(day0, i * 20), [])

      outcomes =
        for at <- [
              minutes(day0, 200),
              minutes(day0, 220),
              day1,
              minutes(day1, 20),
              minutes(day1, 40)
            ],
            do: stuck(ctx, agent, at)

      assert List.last(outcomes) == :filed
      assert [body] = posts()
      # 6 of 11 recovered.
      assert diagnostics_content(body) =~ "most recovered within 10 min"
    end

    test "with its SubmissionRecord deleted by hand, a later report reaches the broker with the same fingerprint and a new bucket",
         %{ctx: ctx, agent: agent, day0: day0, day1: day1} do
      for at <- [day0, minutes(day0, 30), minutes(day0, 60), day1, minutes(day1, 30)],
          do: stuck(ctx, agent, at)

      assert [first] = posts()
      assert diagnostics_content(first) =~ "none recovered"

      # Two recovered refusals: by the second, 1 of 7 is recovered (some),
      # and it still dedupes onto the first issue.
      assert refusal(ctx, agent, minutes(day1, 60), []) == :deduped
      assert refusal(ctx, agent, minutes(day1, 80), []) == :deduped
      assert posts() == []

      # Make the broker see the next one: it carries the same fingerprint
      # with the new bucket.
      Repo.delete_all(Platform.Feedback.SubmissionRecord)
      assert stuck(ctx, agent, minutes(day1, 100)) == :filed
      assert [again] = posts()
      assert again["fingerprint"] == first["fingerprint"]
      assert again["fingerprint"] == @pinned_submission_fp
      assert diagnostics_content(again) =~ "some recovered within 10 min"
    end

    # Every `Submission.submit/2` call made from this process, in order, by
    # call tracing: a deduped report never reaches the broker, so tracing is
    # the only way to see the args Friction built for it. A process is not
    # its own tracer, so a forwarder relays the trace messages back.
    defp trace_submissions do
      test_pid = self()
      forwarder = spawn_link(fn -> forward(test_pid) end)
      Process.put(:submission_forwarder, forwarder)
      Code.ensure_loaded!(Platform.Feedback.Submission)
      assert :erlang.trace_pattern({Platform.Feedback.Submission, :submit, :_}, true, []) > 0
      :erlang.trace(self(), true, [:call, {:tracer, forwarder}])

      on_exit(fn ->
        :erlang.trace_pattern({Platform.Feedback.Submission, :submit, :_}, false, [])
      end)
    end

    defp forward(to) do
      receive do
        {:trace, _pid, :call, _} = message -> send(to, message)
        {:sync, ref} -> send(to, {:synced, ref})
      end

      forward(to)
    end

    defp traced_submissions do
      ref = :erlang.trace_delivered(self())

      receive do
        {:trace_delivered, _pid, ^ref} -> :ok
      after
        5_000 -> flunk("trace messages were not delivered")
      end

      # Every trace message is in the forwarder's mailbox now; its reply to
      # a later sync comes after every relay it made before it.
      sync = make_ref()
      send(Process.get(:submission_forwarder), {:sync, sync})

      receive do
        {:synced, ^sync} -> :ok
      after
        5_000 -> flunk("the trace forwarder did not answer")
      end

      drain_submissions()
    end

    defp drain_submissions do
      receive do
        {:trace, _pid, :call, {Platform.Feedback.Submission, :submit, [args | _]}} ->
          [args | drain_submissions()]
      after
        0 -> []
      end
    end

    defp submission_fingerprint(args) do
      {:ok, sanitized, _} = Platform.Feedback.Submission.normalize(args)
      Platform.Feedback.Submission.fingerprint(sanitized)
    end

    # e2e 01a287bc-8d63-7002: a subject that already filed gets a second
    # qualifying batch whose bucket differs. The SubmissionRecord of the
    # first report dedupes it locally: outcome deduped, same fingerprint
    # (diagnostics excluded), and the broker is never called again.
    test "a second qualifying batch with a different bucket dedupes locally: same fingerprint, no broker call",
         %{ctx: ctx, agent: agent, broker_calls: broker_calls} do
      trace_submissions()

      d = fn n ->
        DateTime.new!(Date.add(Date.utc_today(), -n), ~T[10:00:00.000000], "Etc/UTC")
      end

      # First batch: 5 stuck over 2 days files once.
      first_outcomes =
        for at <- [d.(4), minutes(d.(4), 30), minutes(d.(4), 60), d.(3), minutes(d.(3), 30)],
            do: stuck(ctx, agent, at)

      assert first_outcomes == List.duplicate(:below_threshold, 4) ++ [:filed]
      # Positive control: the stub counts the one POST it got.
      assert :counters.get(broker_calls, 1) == 1
      assert [first_post] = posts()
      assert [first_args] = traced_submissions()
      assert diagnostics_content(first_post) =~ "none recovered"

      # Second batch, same subject, over 2 other days: 11 recovered refusals
      # and 5 stuck failures, so 11 of 21 in-window recovered (most).
      recovered = for i <- 0..10, do: refusal(ctx, agent, minutes(d.(2), i * 20), [])

      stuck_five =
        for at <- [
              minutes(d.(2), 300),
              minutes(d.(2), 320),
              d.(1),
              minutes(d.(1), 20),
              minutes(d.(1), 40)
            ],
            do: stuck(ctx, agent, at)

      # Checked in this order so each mutant meets its own assertion first:
      # the fingerprint and bucket, then the broker, then the outcomes.
      later = traced_submissions()
      assert length(later) == 16
      second_args = List.last(later)

      # Same fingerprint, pinned for this subject; diagnostics excluded...
      assert submission_fingerprint(second_args) == submission_fingerprint(first_args)
      assert submission_fingerprint(second_args) == @pinned_submission_fp
      for args <- later, do: assert(submission_fingerprint(args) == @pinned_submission_fp)

      # ...while the bucket phrases differ.
      first_phrase = first_args["diagnostics"]["content"]
      second_phrase = second_args["diagnostics"]["content"]
      assert first_phrase =~ "none recovered"
      assert second_phrase =~ "most recovered within 10 min"
      refute first_phrase == second_phrase

      # Zero further broker calls.
      assert :counters.get(broker_calls, 1) == 1
      assert posts() == []

      assert recovered ++ stuck_five == List.duplicate(:deduped, 16)
      assert %{filed: 1, deduped: deduped} = Friction.counts()
      assert deduped >= 1
      assert Repo.aggregate(Platform.Feedback.SubmissionRecord, :count) == 1
    end
  end
end
