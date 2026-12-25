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

  And for a cut answer (`:cut_off`, task 01a29e0c):

    * use the new-turn rule for every class -> "a new message during retries"
      goes red;
    * don't look at the calls in progress when the verdict comes -> both "the
      next call begins before the verdict" tests go red;
    * let it start or keep a failure run -> "a cut answer ends the run" goes red.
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

  test "the times are 60 s, 5 s, 60 s and 10 s" do
    Application.delete_env(:platform, :reply_failure_engine_retry)

    assert Enum.sort(FailedCalls.config()) ==
             [cut_ms: 10_000, decide_ms: 5_000, quiet_ms: 60_000, retry_ms: 60_000]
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
      assert {_, _, said} = start(agent, [ambient, waiting, others])
      assert [id] = Map.keys(said)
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

  describe "a cut answer" do
    @cut_line "Ada ran out of room before finishing an answer. Try asking for one part at a time."

    # Only a cut answer's timer can fire.
    defp cut_after!(ms),
      do: times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 60_000, cut_ms: ms)

    # Long enough for that timer at 500 ms, and its post.
    defp settle_cut, do: Process.sleep(1_300)

    defp cut(call), do: FailedCalls.failed(call, :cut_off, :answer_cut_off, %{})

    test "then silence: the line, once, and the engine is never told to stop", %{agent: agent} do
      cut_after!(500)
      {space, message} = waiting_message!(agent)
      for _ <- 1..4, do: assert(agent |> start([message]) |> cut() == :wait)
      assert told(space) == []
      assert_eventually(fn -> told(space) == [message.id] end)
      settle_cut()
      assert [notice] = notices(space)
      assert notice.content == @cut_line
      assert notice.metadata["cause"] == "answer_cut_off"
      refute Map.has_key?(notice.metadata, "usage")
    end

    test "a newer call stops the timer, however long it takes", %{agent: agent} do
      cut_after!(500)
      {space, message} = waiting_message!(agent)
      agent |> start([message]) |> cut()
      running = start(agent, [message])
      settle_cut()
      assert told(space) == []
      FailedCalls.succeeded(running)
      settle_cut()
      assert told(space) == []

      # Control: the same time without a newer call.
      agent |> start([message]) |> cut()
      settle_cut()
      assert told(space) == [message.id]
    end

    test "a new message in the next call: the first is told then, the second is not", %{
      agent: agent
    } do
      cut_after!(60_000)
      {space, first} = waiting_message!(agent)
      agent |> start([first]) |> cut()
      {other_space, second} = waiting_message!(agent)
      # Control: the message alone proves nothing, nor does the same id again.
      again = start(agent, [first])
      settle_cut()
      assert told(space) == []
      cut(again)

      running = start(agent, [first, second])
      assert_eventually(fn -> told(space) == [first.id] end)
      assert [%{content: @cut_line}] = notices(space)
      FailedCalls.succeeded(running)
      settle_cut()
      assert told(other_space) == []
    end

    test "a new message nobody addressed to the agent starts a new turn too", %{agent: agent} do
      cut_after!(60_000)
      {space, first} = waiting_message!(agent)
      agent |> start([first]) |> cut()
      {ambient_space, ambient} = waiting_message!(agent, :active_agent)
      start(agent, [first, ambient])
      assert_eventually(fn -> told(space) == [first.id] end)
      assert told(ambient_space) == []
    end

    test "an old id in the history is not a new one", %{agent: agent} do
      cut_after!(60_000)
      {_space, old} = waiting_message!(agent)
      :ok = ReplyFailure.note_carried(agent.id, [old.id])
      Dedupe.take_waiting(agent.id, {:carried, [old.id]})
      {space, message} = waiting_message!(agent)
      # Nobody waits for `old` any more, but both requests carry it.
      agent |> start([old, message]) |> cut()
      start(agent, [old, message])
      settle_cut()
      assert told(space) == []
    end

    test "the next call begins before the verdict, with the same ids: it decides", %{
      agent: agent
    } do
      cut_after!(500)
      {space, message} = waiting_message!(agent)
      cut_call = start(agent, [message])
      next = start(agent, [message])
      cut(cut_call)
      settle_cut()
      assert told(space) == []
      cut(next)
      settle_cut()
      assert told(space) == [message.id]
    end

    test "the next call begins before the verdict, with a new id: told now", %{agent: agent} do
      cut_after!(60_000)
      {space, first} = waiting_message!(agent)
      {other_space, second} = waiting_message!(agent)
      cut_call = start(agent, [first])
      next = start(agent, [first, second])
      cut(cut_call)
      assert_eventually(fn -> told(space) == [first.id] end)
      FailedCalls.succeeded(next)
      settle_cut()
      assert told(other_space) == []
    end

    test "only a call that began later proves a new turn", %{agent: agent} do
      cut_after!(60_000)
      {space, first} = waiting_message!(agent)
      {_space, second} = waiting_message!(agent)
      _older = start(agent, [first, second])
      agent |> start([first]) |> cut()
      settle_cut()
      assert told(space) == []
    end

    # A message joins a running turn after a tool call. The call between is
    # that tool call, its verdict not in yet.
    test "with a later call still in progress, a new id does not end the turn", %{agent: agent} do
      cut_after!(60_000)
      {space, first} = waiting_message!(agent)
      {_space, second} = waiting_message!(agent)
      agent |> start([first]) |> cut()
      tool_call = start(agent, [first])
      last = start(agent, [first, second])
      FailedCalls.succeeded(tool_call)
      FailedCalls.succeeded(last)
      settle_cut()
      assert told(space) == []

      # Control: without the tool call between.
      agent |> start([first]) |> cut()
      {_space, third} = waiting_message!(agent)
      start(agent, [first, second, third])
      assert_eventually(fn -> told(space) == [first.id] end)
    end

    test "a new message during retries of a FAILED call tells nobody", %{agent: agent} do
      {space, first} = waiting_message!(agent)
      {_space, second} = waiting_message!(agent)

      for class <- [:retry, :broken, :decide] do
        fail(agent, [first], class)
        agent |> start([first, second]) |> FailedCalls.succeeded()
      end

      cut_call = start(agent, [first])
      _next = start(agent, [first, second])
      FailedCalls.failed(cut_call, :retry, @down, @details)
      settle_cut()
      assert told(space) == []
    end

    test "another agent's call says nothing about this turn", %{agent: agent} do
      cut_after!(60_000)
      other = agent!(user!("other"))
      space = space!()
      person = person!(space)
      message = deliver!(agent, post!(space, person))
      deliver!(other, message)
      {_space, second} = waiting_message!(other)
      # The same message waits for both. The other agent's turn goes on.
      other |> start([message]) |> cut()
      _running = start(other, [message])
      agent |> start([message]) |> cut()
      start(other, [message, second])
      settle_cut()
      assert told(space) == []
    end

    test "a cut answer ends the run, also when nobody is left waiting", %{agent: agent} do
      times!(retry_ms: 50, decide_ms: 60_000, quiet_ms: 60_000, cut_ms: 60_000)
      {space, message} = waiting_message!(agent)

      # It starts none.
      agent |> start([message]) |> cut()
      Process.sleep(60)
      assert fail(agent, [message]) == :wait

      # It ends one.
      Process.sleep(60)
      agent |> start([message]) |> cut()
      assert fail(agent, [message]) == :wait

      Process.sleep(60)
      {answered_space, answered} = waiting_message!(agent)
      :ok = ReplyFailure.note_carried(agent.id, [answered.id])
      call = start(agent, [answered])
      answer!(answered_space, agent)
      cut(call)
      assert fail(agent, [message]) == :wait
      assert told(space) == []

      # Control: with nothing in between, that was long enough.
      Process.sleep(60)
      assert fail(agent, [message]) == :give_up
      assert told(answered_space) == []
    end

    test "a failure after it has its own cause and time", %{agent: agent} do
      times!(retry_ms: 60_000, decide_ms: 60_000, quiet_ms: 1_500, cut_ms: 300)
      {space, message} = waiting_message!(agent)
      agent |> start([message]) |> cut()
      assert fail(agent, [message]) == :wait
      Process.sleep(800)
      assert told(space) == []
      assert_eventually(fn -> told(space) == [message.id] end)
      assert [%{metadata: %{"cause" => "gateway_provider_unavailable"}}] = notices(space)

      # A call that dies after it did not run out of room either.
      {space, message} = waiting_message!(agent)
      agent |> start([message]) |> cut()
      {:ok, _pid} = Task.start(fn -> dying_call(agent, message) end)
      assert_eventually(fn -> told(space) == [message.id] end)
      assert [%{metadata: %{"cause" => "unknown"}}] = notices(space)
    end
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
