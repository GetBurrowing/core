defmodule Platform.AgentJobs.DispatchTest do
  @moduledoc """
  Waking an agent for a due run (task 01a2a5fc stage 2). The signal is read
  where the runtime would get it, on its own channel topic.

  NOT async: runtime presence and the agent host's state are node-wide.
  """
  use Platform.DataCase, async: false

  import Platform.AgentJobFixtures

  alias Platform.AgentHost.State
  alias Platform.{AgentJobs, Chat}
  alias Platform.AgentJobs.{Dispatch, Job, Run, Runs}
  alias Platform.Federation.{DeadLetter, DeadLetterReplay, RuntimePresence}

  @now ~U[2027-01-11 12:00:00.000000Z]

  setup do
    ctx = agent_with_space!()
    PlatformWeb.Endpoint.subscribe("runtime:#{ctx.runtime.runtime_id}")
    on_exit(fn -> State.clear() end)

    job =
      job!(
        ctx,
        %{name: "Secret name", instructions: "Secret steps", check_text: "Secret check"},
        @now
      )

    {:ok, run} = Runs.claim(job.id, job.next_due_at)
    Map.merge(ctx, %{job: job, run: run, due: job.next_due_at})
  end

  defp at(minutes, from), do: DateTime.add(from, minutes * 60, :second)
  defp wake(ctx, minutes), do: Dispatch.wake(Repo.reload!(ctx.run), at(minutes, ctx.due))

  # Runtime presence has its own clock: the last send is moved to where the
  # test wants it, before or after the connection.
  defp sent_at!(ctx, at),
    do: Repo.update_all(from(r in Run, where: r.id == ^ctx.run.id), set: [sent_at: at])

  defp remove!(ctx) do
    participant = Chat.get_agent_participant(ctx.space.id, ctx.agent.id)
    Repo.delete!(participant)
  end

  test "the signal holds no job text", ctx do
    online!(ctx)
    assert wake(ctx, 0) == :sent
    assert_receive %{event: "attention", payload: payload}

    text = inspect(payload, limit: :infinity, printable_limit: :infinity)
    for word <- ["Secret name", "Secret steps", "Secret check"], do: refute(text =~ word)

    assert payload.signal.prompt =~ ctx.run.id
    assert payload.signal.prompt =~ "timed_job_run_start"
    assert payload.signal.responsibility_key == "agent_jobs.run"
    assert payload.signal.trigger_kind == "cron"
  end

  test "space_id is only in metadata", ctx do
    online!(ctx)
    wake(ctx, 0)
    assert_receive %{event: "attention", payload: %{signal: signal}}
    refute Map.has_key?(signal, :space_id)
    assert signal.metadata.space_id == ctx.space.id
  end

  test "a removed agent is not invited back and its job pauses", ctx do
    online!(ctx)
    assert wake(ctx, 0) == :sent
    assert_receive %{event: "attention"}
    remove!(ctx)

    # A repeated send is held to the same check as the first.
    assert wake(ctx, 16) == :gave_up
    refute_receive %{event: "attention"}, 50
    assert Chat.get_agent_participant(ctx.space.id, ctx.agent.id) == nil

    assert %Run{status: "missed", cause: "space_unavailable", report_state: "due"} =
             Repo.reload!(ctx.run)

    assert %Job{status: "paused", paused_reason: "space_unavailable"} = Repo.reload!(ctx.job)
  end

  test "an agent removed between the check and the delivery stays out", ctx do
    online!(ctx)
    signal = capture_signal(ctx)
    remove!(ctx)

    :ok =
      Platform.Chat.AgentResponder.respond(%{reason: :system_event, metadata: signal.metadata})

    assert_receive %{event: "attention"}
    assert Chat.get_agent_participant(ctx.space.id, ctx.agent.id) == nil
  end

  test "a stored signal is not delivered later and invites nobody", ctx do
    online!(ctx)
    signal = capture_signal(ctx)
    offline!(ctx)
    remove!(ctx)

    {:error, :runtime_offline} =
      Platform.Chat.AgentResponder.respond(%{reason: :system_event, metadata: signal.metadata})

    assert %DeadLetter{disposition: "pending", space_id: nil} = Repo.one!(DeadLetter)
    RuntimePresence.track(ctx.runtime.runtime_id)
    start_replay!()

    assert {:ok, %{delivered: 0, dropped: 1}} =
             DeadLetterReplay.replay_now(ctx.runtime.runtime_id)

    assert Chat.get_agent_participant(ctx.space.id, ctx.agent.id) == nil
    refute_receive %{event: "attention"}, 50
  end

  defp capture_signal(ctx) do
    :sent = wake(ctx, 0)
    assert_receive %{event: "attention", payload: %{signal: signal}}
    signal
  end

  defp start_replay! do
    pid = Process.whereis(DeadLetterReplay) || start_supervised!(DeadLetterReplay)
    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), pid)
  end

  test "an archived space and one that is gone pause the job", ctx do
    online!(ctx)
    {:ok, _} = Chat.archive_space(ctx.space)
    assert wake(ctx, 0) == :gave_up
    assert %Job{status: "paused", paused_reason: "space_unavailable"} = Repo.reload!(ctx.job)

    {:ok, _} = Chat.unarchive_space(Repo.reload!(ctx.space))
    {:ok, job} = AgentJobs.turn_on({:agent, ctx.agent.id}, ctx.job.id, now: ctx.due)
    {:ok, run} = Runs.claim(job.id, job.next_due_at)
    Repo.delete!(Repo.reload!(ctx.space))
    assert Dispatch.wake(Repo.reload!(run), job.next_due_at) == :gave_up
    assert %Job{status: "paused", paused_reason: "space_unavailable"} = Repo.reload!(ctx.job)
  end

  test "an offline runtime is sent the run when it returns, before start_by", ctx do
    for minutes <- [0, 10, 20], do: assert(wake(ctx, minutes) == :waiting)
    assert %Run{send_count: 0} = Repo.reload!(ctx.run)
    assert Repo.aggregate(DeadLetter, :count) == 0

    online!(ctx)
    assert wake(ctx, 25) == :sent
    assert_receive %{event: "attention"}
  end

  test "an agent that is signed out is not sent the run until it is back", ctx do
    online!(ctx)
    State.put(ctx.agent.id, :needs_login)
    assert wake(ctx, 0) == :waiting
    State.put(ctx.agent.id, :running)
    assert wake(ctx, 1) == :sent
  end

  # A send is stamped with the run's clock (2027), a connection with the real
  # one, so every connection here is older than every send, until a test puts
  # the last send before it.
  test "sent again after a reconnect and once at half time, three times at most", ctx do
    online!(ctx)
    before = DateTime.add(RuntimePresence.status(ctx.runtime.runtime_id).connected_at, -1)

    assert wake(ctx, 0) == :sent
    assert wake(ctx, 14) == :waiting

    # The runtime came back after the last send.
    sent_at!(ctx, before)
    assert wake(ctx, 14) == :sent
    assert wake(ctx, 14) == :waiting

    # Half of the 30 minutes, once.
    assert wake(ctx, 15) == :sent
    assert wake(ctx, 16) == :waiting

    sent_at!(ctx, before)
    assert wake(ctx, 20) == :waiting
    assert %Run{send_count: 3} = Repo.reload!(ctx.run)
  end

  test "at half time it is sent once more, not on every tick", ctx do
    online!(ctx)

    assert Enum.map([0, 14, 15, 16, 29], &wake(ctx, &1)) ==
             [:sent, :waiting, :sent, :waiting, :waiting]
  end

  test "a late start is refused", ctx do
    assert {:error, %{code: :too_late}} = start_through_tool(ctx, ctx.due)
    # In time, against the real clock.
    now = DateTime.utc_now()
    Repo.update_all(Run, set: [due_at: now, start_by: at(5, now)])
    assert {:ok, %{instructions: "Secret steps"}} = start_through_tool(ctx, now)
  end

  # `ctx.due` lies ahead of the real clock, so the window is moved behind it.
  defp start_through_tool(ctx, due) do
    if due == ctx.due do
      past = at(-60, DateTime.utc_now())
      Repo.update_all(Run, set: [due_at: past, start_by: at(30, past)])
    end

    Platform.Federation.ToolSurface.execute(
      "timed_job_run_start",
      %{"run_id" => ctx.run.id},
      tool_context(ctx)
    )
  end

  test "a paused job's waiting run is not sent", ctx do
    assert [%Run{}] = Runs.waiting(ctx.due, nil, 10)
    {:ok, _} = AgentJobs.pause({:agent, ctx.agent.id}, ctx.job.id)
    assert Runs.waiting(ctx.due, nil, 10) == []
  end
end
