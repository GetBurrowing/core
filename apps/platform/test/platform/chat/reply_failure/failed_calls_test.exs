defmodule Platform.Chat.ReplyFailure.FailedCallsTest do
  @moduledoc """
  When a failed model call becomes a line (task 01a29c1b): the verdicts and the
  timers, without the relay. Real waiting messages, short times.

  Most tests need no clock: `limit!(:passed)` makes the next failure of a run
  the last one, `limit!(:ahead)` makes none of them so.

  Mutants these name:

    * keep the timer in `started/2` -> "a newer call stops the timer" goes red;
    * keep the run on a success -> "a success ends the run" goes red;
    * a run per message -> "a queued message" goes red;
    * let a `:decide` failure start the run -> "a refused request" goes red.
  """
  use Platform.DataCase, async: false

  import Platform.AgentUsageFixtures
  import Platform.AsyncAssertions
  import Platform.WaitingMessageFixtures

  alias Platform.Agents.Agent
  alias Platform.Chat.ReplyFailure
  alias Platform.Chat.ReplyFailure.{Dedupe, FailedCalls}
  alias Platform.Repo

  @down :gateway_provider_unavailable
  @details %{"code" => "gateway_provider_unavailable"}

  setup do
    previous = Application.fetch_env(:platform, :reply_failure_engine_retry)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:platform, :reply_failure_engine_retry, value)
        :error -> Application.delete_env(:platform, :reply_failure_engine_retry)
      end

      FailedCalls.reset()
      Dedupe.reset()
    end)

    FailedCalls.reset()
    Dedupe.reset()
    limit!(:ahead)
    link!()
    %{agent: agent!(user!("owner"))}
  end

  defp agent!(owner) do
    {agent, _runtime} = metered_agent!(owner, "Ada #{System.unique_integer([:positive])}")
    agent |> Agent.changeset(%{name: "Ada"}) |> Repo.update!()
  end

  defp times!(times), do: Application.put_env(:platform, :reply_failure_engine_retry, times)

  # No timer fires by itself in either.
  defp limit!(:ahead), do: times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 60_000)
  defp limit!(:passed), do: times!(retry_ms: 0, decide_ms: 60_000, quiet_ms: 60_000)

  # One call that carries `messages`, already failed.
  defp fail(agent, messages, class \\ :retry, cause \\ @down) do
    details = if cause == @down, do: @details, else: %{}
    agent |> start(messages) |> FailedCalls.failed(class, cause, details)
  end

  defp start(agent, messages), do: FailedCalls.started(agent.id, Enum.map(messages, & &1.id))

  defp answer!(space, agent, text \\ "here"), do: post!(space, seat!(space, agent), text)

  # Long enough for a timer of 200 ms or less to have fired, and its post.
  defp settle, do: Process.sleep(700)

  test "the times are 60 s, 5 s and 60 s" do
    Application.delete_env(:platform, :reply_failure_engine_retry)

    assert Enum.sort(FailedCalls.config()) ==
             [decide_ms: 5_000, quiet_ms: 60_000, retry_ms: 60_000]
  end

  describe "which calls are tracked" do
    test "only those with an addressed message that waits for this agent", %{agent: agent} do
      other = agent!(user!("other"))
      {_space, waiting} = waiting_message!(agent)
      {_space, ambient} = waiting_message!(agent, :active_agent)
      {_space, others} = waiting_message!(other)

      assert FailedCalls.started(agent.id, []) == nil
      assert start(agent, [ambient]) == nil
      assert start(agent, [others]) == nil
      assert {_, _, [id]} = start(agent, [ambient, waiting, others])
      assert id == waiting.id
    end

    test "nil gets no verdict and never stops the engine" do
      limit!(:passed)
      assert FailedCalls.failed(nil, :stop, @down, @details) == :wait
      assert FailedCalls.succeeded(nil) == :ok
      assert FailedCalls.ended(nil) == :ok
    end
  end

  describe "when to give up" do
    test ":retry waits before the limit and gives up after it, with the line posted", %{
      agent: agent
    } do
      {space, message} = waiting_message!(agent)
      for _ <- 1..5, do: assert(fail(agent, [message]) == :wait)
      assert told(space) == []

      limit!(:passed)
      assert fail(agent, [message]) == :give_up
      assert [notice] = notices(space)
      assert notice.metadata["message_id"] == message.id
      assert notice.metadata["cause"] == "gateway_provider_unavailable"
      assert notice.metadata["detail"] == "llm_relay"
      assert notice.metadata["usage"] == @details

      assert notice.content ==
               "Ada couldn't reply to this message.\n" <>
                 "Ada can't reply right now: the model service is down."

      # Told once: the same tag in a later request is nobody's any more.
      assert start(agent, [message]) == nil
    end

    test ":stop gives up on the first try", %{agent: agent} do
      {space, message} = waiting_message!(agent)
      assert fail(agent, [message], :stop) == :give_up
      assert told(space) == [message.id]
    end

    test ":decide and :broken never give up, even past the limit", %{agent: agent} do
      limit!(:passed)
      {space, message} = waiting_message!(agent)
      for class <- [:decide, :broken], do: assert(fail(agent, [message], class) == :wait)
      assert told(space) == []
    end

    test "two people in one call: a line under each", %{agent: agent} do
      limit!(:passed)
      {space_a, first} = waiting_message!(agent)
      {space_b, second} = waiting_message!(agent, :mention)
      assert fail(agent, [first, second]) == :give_up
      assert told(space_a) == [first.id]
      assert told(space_b) == [second.id]
    end

    test "an answered message is the agent's own work: no line, no give-up", %{agent: agent} do
      limit!(:passed)
      {space, message} = waiting_message!(agent)
      :ok = ReplyFailure.note_carried(agent.id, [message.id])
      call = start(agent, [message])
      answer!(space, agent)
      assert FailedCalls.failed(call, :retry, @down, @details) == :wait
      assert told(space) == []
    end

    test "of two messages, only the unanswered one is told", %{agent: agent} do
      limit!(:passed)
      {space_a, first} = waiting_message!(agent)
      {space_b, second} = waiting_message!(agent)
      :ok = ReplyFailure.note_carried(agent.id, [first.id, second.id])
      call = start(agent, [first, second])
      answer!(space_a, agent)
      assert FailedCalls.failed(call, :retry, @down, @details) == :give_up
      assert told(space_a) == []
      assert told(space_b) == [second.id]
    end

    test "while another call for the same message runs, that one decides", %{agent: agent} do
      limit!(:passed)
      {space, message} = waiting_message!(agent)
      running = start(agent, [message])
      assert fail(agent, [message]) == :wait
      assert told(space) == []
      assert FailedCalls.failed(running, :retry, @down, @details) == :give_up
      assert told(space) == [message.id]
    end

    test "only the first verdict counts", %{agent: agent} do
      limit!(:passed)
      {space, message} = waiting_message!(agent)
      call = start(agent, [message])
      assert FailedCalls.succeeded(call) == :ok
      assert FailedCalls.failed(call, :retry, @down, @details) == :wait
      assert told(space) == []
    end
  end

  describe "the failure run" do
    test "a queued message gets its line on its own turn's first failure", %{agent: agent} do
      times!(retry_ms: 50, decide_ms: 60_000, quiet_ms: 60_000)
      {space, first} = waiting_message!(agent)
      assert fail(agent, [first]) == :wait
      {queued_space, queued} = waiting_message!(agent)
      Process.sleep(60)
      assert fail(agent, [first]) == :give_up
      assert told(space) == [first.id]
      assert told(queued_space) == []

      assert fail(agent, [first, queued]) == :give_up
      assert told(queued_space) == [queued.id]
      assert told(space) == [first.id]
    end

    test "a success ends the run: the next failure is a first one again", %{agent: agent} do
      times!(retry_ms: 50, decide_ms: 60_000, quiet_ms: 60_000)
      {space, message} = waiting_message!(agent)
      assert fail(agent, [message]) == :wait
      Process.sleep(60)
      agent |> start([message]) |> FailedCalls.succeeded()
      assert fail(agent, [message]) == :wait
      assert told(space) == []

      # Control: without a success in between, that was long enough.
      Process.sleep(60)
      assert fail(agent, [message]) == :give_up
    end

    test "a refused request (a 400) neither starts the run nor prolongs it", %{agent: agent} do
      times!(retry_ms: 300, decide_ms: 60_000, quiet_ms: 300)
      {_space, first} = waiting_message!(agent)
      {_space, second} = waiting_message!(agent)
      # Close enough together that the quiet time never ends a run by itself.
      assert fail(agent, [first], :decide, :unknown) == :wait
      Process.sleep(200)
      assert fail(agent, [first], :decide, :unknown) == :wait
      Process.sleep(200)
      assert fail(agent, [second]) == :wait

      # Control: the same times with the service failing.
      other = agent!(user!("other"))
      {_space, third} = waiting_message!(other)
      {_space, fourth} = waiting_message!(other)
      assert fail(other, [third]) == :wait
      Process.sleep(200)
      assert fail(other, [third]) == :wait
      Process.sleep(200)
      assert fail(other, [fourth]) == :give_up
    end

    test "a quiet time ends the run", %{agent: agent} do
      times!(retry_ms: 50, decide_ms: 60_000, quiet_ms: 50)
      {_space, first} = waiting_message!(agent)
      {_space, second} = waiting_message!(agent)
      assert fail(agent, [first]) == :wait
      Process.sleep(120)
      assert fail(agent, [second]) == :wait
    end

    test "a call in progress keeps the run", %{agent: agent} do
      times!(retry_ms: 50, decide_ms: 60_000, quiet_ms: 50)
      {_space, first} = waiting_message!(agent)
      {_space, second} = waiting_message!(agent)
      assert fail(agent, [first]) == :wait
      _running = start(agent, [first])
      Process.sleep(120)
      assert fail(agent, [second]) == :give_up
    end

    test "is per agent: another agent's run says nothing about this one", %{agent: agent} do
      times!(retry_ms: 50, decide_ms: 60_000, quiet_ms: 60_000)
      other = agent!(user!("other"))
      {_space, message} = waiting_message!(agent)
      {_space, others} = waiting_message!(other)
      assert fail(agent, [message]) == :wait
      Process.sleep(60)
      assert fail(other, [others]) == :wait
      assert fail(agent, [message]) == :give_up
    end
  end

  describe "when no further try comes" do
    test "the line is posted after the quiet time, once", %{agent: agent} do
      times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 100)
      {space, message} = waiting_message!(agent)
      assert fail(agent, [message], :broken, :unknown) == :wait
      assert told(space) == []
      assert_eventually(fn -> told(space) == [message.id] end)
      settle()
      assert [notice] = notices(space)

      assert notice.content ==
               "Ada couldn't reply to this message.\n" <>
                 "Something went wrong before Ada could reply."

      refute Map.has_key?(notice.metadata, "usage")
    end

    test ":decide has a time of its own", %{agent: agent} do
      times!(retry_ms: 60_000, decide_ms: 100, quiet_ms: 60_000)
      {space, message} = waiting_message!(agent)
      {other_space, other} = waiting_message!(agent)
      assert fail(agent, [message], :decide, :unknown) == :wait
      assert fail(agent, [other], :retry) == :wait
      assert_eventually(fn -> told(space) == [message.id] end)
      assert told(other_space) == []
    end

    test "a newer call stops the timer, and its success ends it", %{agent: agent} do
      times!(retry_ms: 60_000, decide_ms: 200, quiet_ms: 200)
      {space, message} = waiting_message!(agent)
      assert fail(agent, [message], :decide, :unknown) == :wait
      running = start(agent, [message])
      settle()
      assert told(space) == []

      FailedCalls.succeeded(running)
      settle()
      assert told(space) == []

      # Control: with no newer call, that time is long enough for the line.
      assert fail(agent, [message], :decide, :unknown) == :wait
      settle()
      assert told(space) == [message.id]
    end

    test "answered before the timer fires: no line", %{agent: agent} do
      times!(retry_ms: 60_000, decide_ms: 200, quiet_ms: 200)
      {space, message} = waiting_message!(agent)
      :ok = ReplyFailure.note_carried(agent.id, [message.id])
      assert fail(agent, [message], :decide, :unknown) == :wait
      answer!(space, agent)
      settle()
      assert told(space) == []
    end

    test "a refusal ends it: its own line is the only one", %{agent: agent} do
      times!(retry_ms: 60_000, decide_ms: 200, quiet_ms: 200)
      {space, message} = waiting_message!(agent)
      assert fail(agent, [message]) == :wait
      agent |> start([message]) |> FailedCalls.ended()

      assert [{:ok, _}] =
               ReplyFailure.notify_refused(
                 agent.id,
                 :out_of_credits,
                 %{},
                 {:carried, [message.id]}
               )

      settle()
      assert [%{metadata: %{"cause" => "out_of_credits"}}] = notices(space)
    end

    test "a request process that dies counts as a failed try", %{agent: agent} do
      times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 100)
      {space, message} = waiting_message!(agent)
      {:ok, pid} = Task.start(fn -> dying_call(agent, message) end)
      monitor = Process.monitor(pid)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5_000
      assert_eventually(fn -> told(space) == [message.id] end)
      assert [%{metadata: %{"cause" => "unknown"}}] = notices(space)
    end

    test "a dead process keeps the cause an earlier try gave", %{agent: agent} do
      limit!(:ahead)
      {space, message} = waiting_message!(agent)
      assert fail(agent, [message]) == :wait
      times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 100)
      {:ok, _pid} = Task.start(fn -> dying_call(agent, message) end)
      assert_eventually(fn -> told(space) == [message.id] end)
      assert [%{metadata: %{"cause" => "gateway_provider_unavailable"}}] = notices(space)
    end
  end

  defp dying_call(agent, message) do
    start(agent, [message])
    Process.exit(self(), :kill)
  end

  describe "who is told inside the five-minute window" do
    test "an :unknown cause too: each person; agents share one line", %{agent: agent} do
      limit!(:ahead)
      assert ReplyFailure.dedupe_window_ms() == 300_000
      {space_a, first} = waiting_message!(agent)
      {space_b, second} = waiting_message!(agent)

      for message <- [first, second],
          do: ReplyFailure.notify_failed_call(agent.id, :unknown, %{}, [message.id])

      assert told(space_a) == [first.id]
      assert told(space_b) == [second.id]

      Dedupe.reset()
      space = space!()
      writer = seat!(space, agent!(user!("other")))
      messages = for n <- 1..3, do: deliver!(agent, post!(space, writer, "ping #{n}"), :mention)

      for message <- messages,
          do: ReplyFailure.notify_failed_call(agent.id, :unknown, %{}, [message.id])

      assert told(space) == [hd(messages).id]
    end
  end

  test "without the process nothing is tracked, told or raised", %{agent: agent} do
    limit!(:passed)
    {space, message} = waiting_message!(agent)
    :ok = Supervisor.terminate_child(Platform.Supervisor, FailedCalls)

    try do
      assert fail(agent, [message], :stop) == :wait
      assert agent |> start([message]) |> FailedCalls.succeeded() == :ok
      assert told(space) == []
    after
      {:ok, _} = Supervisor.restart_child(Platform.Supervisor, FailedCalls)
    end

    # Control: with it, the message is still there to be told.
    assert fail(agent, [message], :stop) == :give_up
    assert told(space) == [message.id]
  end
end
