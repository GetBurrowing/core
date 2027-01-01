defmodule Platform.SpaceGoals.CheckInsTest do
  @moduledoc """
  Goal check-ins (task 01a2cdeb-95e6 stage 2): which goals are due, in what
  order, what an answer is, and what reaches the leader.

  Time is injected: `minutes/3` drives one tick per simulated minute and hands
  every claim to `CheckIns.deliver/1`, as the scheduler does. The responder is
  replaced by a capture, except in "the real hand-off". Counts are exact.
  Two nodes ticking at once are in `lock_test.exs`, which needs two connections.
  """
  use Platform.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.Chat
  alias Platform.Chat.AgentResponder
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias Platform.Responsibilities
  alias Platform.Responsibilities.Handlers.AgentsGoalHeartbeat
  alias Platform.Responsibilities.Router
  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.CheckIns
  alias Platform.SpaceGoals.Scheduler
  alias Platform.SpaceGoals.Setting
  alias Platform.TenancyFixtures

  @t0 ~U[2026-06-15 10:00:00.000000Z]
  @dispatcher :responsibility_router_native_dispatcher
  @test_pid :goal_check_in_test_pid

  @failed_turn "Something went wrong and I couldn't finish that. Please try again in a few minutes."

  defmodule Capture do
    @moduledoc false
    def handle(signal), do: send(Application.get_env(:platform, :goal_check_in_test_pid), signal)
    def fail(_signal), do: {:error, :broken}

    # The leader leaves after the last read of the goal, and the real responder
    # then gets the signal.
    def remove_first(%{metadata: %{space_id: space_id, agent_id: agent_id}} = signal) do
      import Ecto.Query

      Platform.Repo.delete_all(
        from(p in Platform.Chat.Participant,
          where: p.space_id == ^space_id and p.participant_id == ^agent_id
        )
      )

      Platform.Chat.AgentResponder.respond(signal)
    end
  end

  setup do
    Application.put_env(:platform, @test_pid, self())
    dispatch_to(:handle)

    on_exit(fn ->
      Application.delete_env(:platform, @test_pid)
      Application.delete_env(:platform, @dispatcher)
    end)

    [spec] = AgentsGoalHeartbeat.register()
    {:ok, _row} = Responsibilities.upsert_by_key(spec)
    :ok
  end

  defp dispatch_to(fun), do: Application.put_env(:platform, @dispatcher, {Capture, fun})

  # ── fixtures ─────────────────────────────────────────────────────────

  defp n, do: System.unique_integer([:positive])

  defp user! do
    n = n()

    Repo.insert!(%User{
      email: "check-in-#{n}@example.com",
      name: "Person #{n}",
      oidc_sub: "oidc-check-in-#{n}"
    })
  end

  defp agent!(name \\ "Leader") do
    n = n()

    runtime =
      Repo.insert!(
        AgentRuntime.changeset(%AgentRuntime{}, %{
          runtime_id: "check-in-rt-#{n}",
          owner_user_id: user!().id,
          status: "active"
        })
      )

    online(runtime.runtime_id)

    agent =
      Repo.insert!(%Agent{
        slug: "check-in-#{n}",
        name: "#{name} #{n}",
        status: "active",
        runtime_type: "external",
        runtime_id: runtime.id
      })

    Map.put(agent, :socket, runtime.runtime_id)
  end

  defp online(socket) do
    RuntimePresence.track(socket)
    on_exit(fn -> RuntimePresence.untrack(socket) end)
  end

  defp seat!(space, type, id) do
    Repo.insert!(%Participant{
      space_id: space.id,
      participant_type: type,
      participant_id: id,
      role: "member",
      display_name: "Seat",
      joined_at: DateTime.utc_now()
    })
  end

  # A goal led by `leader`, due at @t0, every hour at priority 50 unless told
  # otherwise. Returns its space.
  defp goal!(leader, attrs \\ %{}) do
    {space_attrs, attrs} = Map.split(attrs, [:kind, :goal])
    kind = space_attrs[:kind] || "channel"
    n = n()

    space =
      Repo.insert!(%Space{
        kind: kind,
        name: if(kind == "dm", do: nil, else: "Goal #{n}"),
        slug: if(kind == "channel", do: "check-in-#{n}"),
        goal: space_attrs[:goal] || "Goal text #{n}",
        leader_agent_id: leader.id
      })

    seat!(space, "agent", leader.id)
    seat!(space, "user", user!().id)

    defaults = %{space_id: space.id, mode: :every, every_minutes: 60, next_check_at: @t0}
    Repo.insert!(struct!(Setting, Map.merge(defaults, attrs)))
    space
  end

  defp row(space), do: Repo.one!(from(g in Setting, where: g.space_id == ^space.id))
  defp change!(row, attrs), do: Repo.update!(Ecto.Changeset.change(row, attrs))

  defp say!(space, agent, at, content \\ "Did it.\nNext: the following piece") do
    seat = Chat.get_agent_participant(space.id, agent.id)

    Repo.insert!(%Message{
      space_id: space.id,
      participant_id: seat && seat.id,
      author_agent_id: agent.id,
      author_participant_type: "agent",
      content: content,
      inserted_at: at
    })
  end

  defp at(minute, second \\ 0),
    do: @t0 |> DateTime.add(minute, :minute) |> DateTime.add(second, :second)

  # One tick per minute; returns `{minute, space_id}` for every check-in sent.
  # `answer` is called for each of them.
  defp minutes(range, answer \\ fn _minute, _claim -> :ok end) do
    for minute <- range, claim <- CheckIns.claim_due(at(minute)) do
      :ok = CheckIns.deliver(claim)
      answer.(minute, claim)
      {minute, claim.space_id}
    end
  end

  defp sent(space, sends), do: for({minute, id} <- sends, id == space.id, do: minute)

  defp signals(acc \\ []) do
    receive do
      %{metadata: %{responsibility_key: _}} = signal -> signals([signal | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # ── cadence ──────────────────────────────────────────────────────────

  test "a channel, a group and a one-agent DM each check in their own leader at their own cadence" do
    [a, b, c] = for name <- ~w(A B C), do: agent!(name)
    channel = goal!(a, %{goal: "Clear the backlog"})
    group = goal!(b, %{kind: "group", every_minutes: 120, goal: "Plan the trip"})
    dm = goal!(c, %{kind: "dm", every_minutes: 240, goal: "Find three dinner recipes"})
    leaders = %{channel.id => a, group.id => b, dm.id => c}
    spaces = %{channel.id => channel, group.id => group, dm.id => dm}

    sends =
      minutes(0..360, fn minute, claim ->
        say!(spaces[claim.space_id], leaders[claim.space_id], at(minute, 20))
      end)

    assert sent(channel, sends) == [0, 60, 120, 180, 240, 300, 360]
    assert sent(group, sends) == [0, 120, 240, 360]
    assert sent(dm, sends) == [0, 240]

    signals = signals()
    assert length(signals) == 13

    for signal <- signals do
      space = spaces[signal.metadata.space_id]
      assert signal.metadata.agent_id == leaders[space.id].id
      assert signal.metadata.prompt =~ "(space id #{space.id})"
      assert signal.metadata.prompt =~ "Goal: #{space.goal}\n"
      assert signal.reason == :system_event
      # The top level would move where a permission request is answered.
      refute Map.has_key?(signal, :space_id)
    end
  end

  test "a goal without a settings row, or with check-ins off, never fires" do
    leader = agent!()
    old = goal!(leader)
    Repo.delete!(row(old))
    off = goal!(leader, %{mode: :off})

    assert minutes(0..130) == []
    assert SpaceGoals.get(old.id).state == :off
    assert SpaceGoals.get(off.id).last_check_at == nil
  end

  test "missed slots collapse into one check-in, and the next is counted from the send" do
    space = goal!(agent!(), %{every_minutes: 10})
    [claim] = CheckIns.claim_due(at(45, 30))
    assert claim.space_id == space.id
    assert row(space).next_check_at == at(55)
    assert CheckIns.claim_due(at(46)) == []
  end

  test "a daily goal goes out at its hour" do
    leader = agent!()
    space = goal!(leader, %{mode: :daily, every_minutes: nil, at_hour_utc: 10})
    [_claim] = CheckIns.claim_due(at(0, 30))
    assert row(space).next_check_at == at(24 * 60)
  end

  # ── what is open, and what is an answer ──────────────────────────────

  test "a one minute goal nobody answers is sent at minutes 0, 60 and 120 and at no other" do
    space = goal!(agent!(), %{every_minutes: 1})
    assert sent(space, minutes(0..179)) == [0, 60, 120]
    # Its own open check-in holds it back, not another goal.
    assert %{answered_at: nil, unanswered_since: @t0, passed_over_since: nil} = row(space)
  end

  test "an answer closes the check-in, and the next minute is free again" do
    leader = agent!()
    space = goal!(leader, %{every_minutes: 1})

    sends = minutes(0..5, fn minute, _claim -> say!(space, leader, at(minute, 20)) end)

    assert sent(space, sends) == [0, 1, 2, 3, 4, 5]
    assert %{answered_at: answered, unanswered_since: since} = row(space)
    assert answered == nil and since == at(5)
    assert CheckIns.claim_due(at(5, 40)) == []
    assert %{answered_at: answered, unanswered_since: nil} = row(space)
    assert answered == at(5, 20)
  end

  test "another agent's message, a person's and a deleted one are no answer" do
    leader = agent!()
    other = agent!("Other")
    space = goal!(leader, %{every_minutes: 1})
    seat!(space, "agent", other.id)

    sends =
      minutes(0..30, fn minute, _claim ->
        say!(space, other, at(minute, 20))
        deleted = say!(space, leader, at(minute, 20))
        Repo.update!(Ecto.Changeset.change(deleted, deleted_at: at(minute, 30)))
      end)

    assert sent(space, sends) == [0]
  end

  # The texts burrow-cli posts as the agent, whole.
  @client_notices [
    @failed_turn,
    "I can't reach my model right now.",
    "I could not complete that turn — `429 too many requests\nretry later`.",
    "I could not start a turn for 2 message(s) — `thread not found`.",
    "3 message(s) sent to me in this space while I was busy were NOT delivered to me " <>
      "(backlog limit 50 messages / 200000 characters): from A (message 1). " <>
      "Please resend anything still needed."
  ]

  test "a one minute goal whose leader posts only failure lines is prodded once an hour" do
    for notice <- @client_notices do
      leader = agent!()
      space = goal!(leader, %{every_minutes: 1})

      sends =
        minutes(0..130, fn minute, claim ->
          if claim.space_id == space.id, do: say!(space, leader, at(minute, 5), notice)
        end)

      assert {notice, sent(space, sends)} == {notice, [0, 60, 120]}
      Repo.delete!(row(space))
    end
  end

  test "an answer that only quotes a failure line is an answer" do
    leader = agent!()

    for text <- [
          "The bridge said: " <> @failed_turn,
          @failed_turn <> "\nNext: retry it",
          "I could not complete that turn — `x`. I then did it by hand."
        ] do
      space = goal!(leader, %{every_minutes: 1})
      sends = minutes(0..1, fn minute, _claim -> say!(space, leader, at(minute, 5), text) end)
      assert {text, sent(space, sends)} == {text, [0, 1]}
      Repo.delete!(row(space))
    end
  end

  # ── one leader, several goals ────────────────────────────────────────

  test "two goals due at once: the higher priority goes first, the other after an answer" do
    leader = agent!()
    # Waiting longer does not help against a higher number.
    low = goal!(leader, %{priority: 41, next_check_at: at(-30)})
    high = goal!(leader, %{priority: 42})

    assert minutes(0..5) == [{0, high.id}]
    assert row(low).passed_over_since == at(0)
    say!(high, leader, at(5, 10))
    assert minutes(6..8) == [{6, low.id}]
    assert row(low).passed_over_since == nil
  end

  test "an unanswered check-in holds the leader's other goals for 60 minutes, not longer" do
    leader = agent!()
    low = goal!(leader, %{priority: 10, every_minutes: 1440})
    high = goal!(leader, %{priority: 90, every_minutes: 1440})
    assert minutes(0..61) == [{0, high.id}, {60, low.id}]
  end

  test "equal priorities: the goal that has waited longest goes first, then the lowest id" do
    leader = agent!()
    short = goal!(leader, %{next_check_at: at(-1)})
    long = goal!(leader, %{next_check_at: at(-10)})
    assert minutes([0]) == [{0, long.id}]

    for space <- [short, long], do: Repo.delete!(row(space))
    # Inserted with the higher id first, so insertion order cannot decide.
    [low_id, high_id] = Enum.sort([Platform.Types.UUIDv7.generate(), Ecto.UUID.generate()])
    _second = goal!(leader, %{id: high_id})
    first = goal!(leader, %{id: low_id})
    assert minutes([0]) == [{0, first.id}]
  end

  test "a goal passed over for 24 hours goes next, whatever its priority; a minute less does not" do
    for {held, winner} <- [{24 * 60 - 1, :high}, {24 * 60, :low}] do
      leader = agent!()
      since = at(-held)
      low = goal!(leader, %{priority: 1, passed_over_since: since, next_check_at: since})
      high = goal!(leader, %{priority: 100})
      assert {held, minutes([0])} == {held, [{0, %{low: low, high: high}[winner].id}]}
      for space <- [low, high], do: Repo.delete!(row(space))
    end
  end

  test "of two goals passed over too long, the longest wait goes first" do
    leader = agent!()
    _higher = goal!(leader, %{priority: 90, passed_over_since: at(-1500)})
    longer = goal!(leader, %{priority: 2, passed_over_since: at(-1600)})
    assert minutes([0]) == [{0, longer.id}]
  end

  test "three days offline send nothing and do not count as waiting" do
    leader = agent!()
    low = goal!(leader, %{priority: 30, next_check_at: at(-60), passed_over_since: at(-60)})
    high = goal!(leader, %{priority: 85})
    RuntimePresence.untrack(leader.socket)

    assert minutes(Enum.map(0..72, &(&1 * 60))) == []
    assert row(low).passed_over_since == nil
    assert Repo.aggregate(Platform.Federation.DeadLetter, :count) == 0

    online(leader.socket)
    back = 73 * 60
    assert minutes(back..(back + 5)) == [{back, high.id}]
  end

  test "different leaders do not wait for each other, and go out in the same order" do
    low = goal!(agent!(), %{priority: 10})
    high = goal!(agent!(), %{priority: 90})
    assert minutes([0]) == [{0, high.id}, {0, low.id}]
  end

  test "25 check-ins per tick; the rest go on the next one and are not passed over" do
    spaces = for i <- 1..27, do: goal!(agent!(), %{priority: 101 - i})
    first = minutes([0])
    assert Enum.map(first, &elem(&1, 1)) == spaces |> Enum.take(25) |> Enum.map(& &1.id)
    rest = Enum.drop(spaces, 25)
    assert Enum.map(rest, &row(&1).passed_over_since) == [nil, nil]
    assert minutes([1]) == Enum.map(rest, &{1, &1.id})
  end

  # ── pausing ──────────────────────────────────────────────────────────

  # {reason, stop, resume}, each with the space and its leader.
  defp pauses do
    status = fn status -> fn _space, leader -> put_status(leader, status) end end

    silence = fn silent? ->
      fn space, leader ->
        seat = Chat.get_agent_participant(space.id, leader.id)
        {:ok, _} = Chat.set_agent_silenced({:user, actor(space)}, space.id, seat.id, silent?)
      end
    end

    awake = fn awake? ->
      fn space, _leader ->
        Repo.update_all(from(s in Space, where: s.id == ^space.id), set: [agents_awake: awake?])
      end
    end

    [
      {:archived, status.("archived"), status.("active")},
      {:agent_paused, status.("paused"), status.("active")},
      {:left,
       fn space, leader ->
         Repo.delete_all(
           from(p in Participant,
             where: p.space_id == ^space.id and p.participant_id == ^leader.id
           )
         )
       end, fn space, leader -> seat!(space, "agent", leader.id) end},
      {:agents_off, awake.(false), awake.(true)},
      {:leader_silenced, silence.(true), silence.(false)}
    ]
  end

  defp put_status(leader, status),
    do: Repo.update_all(from(a in Agent, where: a.id == ^leader.id), set: [status: status])

  defp actor(space) do
    Repo.one!(
      from(p in Participant,
        where: p.space_id == ^space.id and p.participant_type == "user",
        select: p.participant_id
      )
    )
  end

  for reason <- [:archived, :agent_paused, :left, :agents_off, :leader_silenced] do
    test "paused (#{reason}): nothing goes out, and one check-in is due after it" do
      {reason, stop, resume} = List.keyfind(pauses(), unquote(reason), 0)
      leader = agent!()
      other = agent!("Other")
      space = goal!(leader, %{every_minutes: 1})
      seat!(space, "agent", other.id)

      stop.(space, leader)
      assert SpaceGoals.state(space.id, now: @t0) == {:paused, reason}
      assert minutes(0..90) == []
      # Nobody takes over.
      assert Repo.reload!(space).leader_agent_id == leader.id

      resume.(space, leader)
      assert minutes(91..120) == [{91, space.id}]
      assert [%{metadata: %{agent_id: id}}] = signals()
      assert id == leader.id
    end
  end

  # ── between the claim and the hand-off ───────────────────────────────

  test "a goal cleared, or given to another leader, after the claim sends nothing" do
    admin = TenancyFixtures.root_admin!()
    by = {:user, admin.id}
    leader = agent!()
    next = agent!("Next")

    cleared = goal!(leader)
    moved = goal!(agent!())
    for space <- [cleared, moved], do: seat!(space, "user", admin.id)
    seat!(moved, "agent", next.id)

    claims = CheckIns.claim_due(@t0)
    assert length(claims) == 2
    :ok = SpaceGoals.clear(by, cleared.id)

    {:ok, _} =
      SpaceGoals.set(by, moved.id, %{leader_agent_id: next.id}, now: at(0, 1))

    assert Enum.map(claims, &CheckIns.deliver/1) == [{:error, :not_sent}, {:error, :not_sent}]
    assert signals() == []
    assert Repo.reload!(cleared).metadata == %{}

    # The new leader owes nothing, and is checked in on the next tick.
    assert %{last_check_at: nil, unanswered_since: nil} = row(moved)
    assert minutes([1]) == [{1, moved.id}]
    assert [%{metadata: %{agent_id: id}}] = signals()
    assert id == next.id
  end

  test "text changed after the claim is sent as it is now" do
    space = goal!(agent!(), %{goal: "Before"})
    [claim] = CheckIns.claim_due(@t0)
    {:ok, _} = Chat.update_space(space, %{goal: "After"})
    :ok = CheckIns.deliver(claim)
    assert [%{metadata: %{prompt: prompt}}] = signals()
    assert prompt =~ "Goal: After\n"
  end

  test "a hand-off that fails puts the clock back and is tried again after 5 minutes" do
    leader = agent!()
    space = goal!(leader, %{goal: "A private matter", last_check_at: at(-60)})
    beat = %{"goal" => space.goal, "beat_at" => DateTime.to_iso8601(at(-60))}
    {:ok, _} = Chat.update_space(space, %{metadata: %{"goal_heartbeat" => beat}})

    dispatch_to(:fail)
    [claim] = CheckIns.claim_due(@t0)

    log =
      capture_log([level: :info], fn -> assert CheckIns.deliver(claim) == {:error, :not_sent} end)

    assert log =~ "check-in not sent"
    refute log =~ "private matter"

    assert %{last_check_at: last, next_check_at: next, unanswered_since: nil} = row(space)
    assert {last, next} == {at(-60), at(5)}
    assert Repo.reload!(space).metadata["goal_heartbeat"] == beat

    dispatch_to(:handle)
    assert minutes(1..10) == [{5, space.id}]
  end

  # ── beside the previous release ──────────────────────────────────────

  test "a beat of the previous release is adopted, not doubled" do
    leader = agent!()
    space = goal!(leader, %{last_check_at: at(-60)})
    stamp = at(0, 1)

    {:ok, _} =
      Chat.update_space(space, %{
        metadata: %{"goal_heartbeat" => %{"beat_at" => DateTime.to_iso8601(stamp)}}
      })

    assert minutes([1]) == []
    assert %{last_check_at: ^stamp, unanswered_since: ^stamp} = row(space)
    assert row(space).next_check_at == at(60)
    say!(space, leader, at(3))
    assert minutes(2..61) == [{60, space.id}]
  end

  test "the install-wide beat no longer sends, and its row keeps its switch and schedule" do
    leader = agent!()
    goal!(leader, %{rail: true})
    {:ok, _} = Platform.Roles.set_override(AgentsGoalHeartbeat.key(), leader.id)

    # Nor is it reported as broken when its assignee cannot be reached.
    RuntimePresence.untrack(leader.socket)
    report = Platform.Responsibilities.Reachability.report()
    reported = Enum.find(report, &(&1.key == AgentsGoalHeartbeat.key()))
    assert %{class: :runtime_offline, declared_inert?: true} = reported
    online(leader.socket)

    row = Responsibilities.get_by_key(AgentsGoalHeartbeat.key())
    Repo.update!(Ecto.Changeset.change(row, enabled: false))

    assert Router.fire(AgentsGoalHeartbeat.key(), %{kind: :cron, fired_at: @t0}) ==
             {:ok, :placeholder}

    assert signals() == []

    # A boot registers the row again.
    [spec] = AgentsGoalHeartbeat.register()
    {:ok, _} = Responsibilities.upsert_by_key(spec)
    row = Responsibilities.get_by_key(AgentsGoalHeartbeat.key())
    assert {row.enabled, row.trigger_config} == {false, %{"expression" => "0 * * * *"}}

    # The same row still carries a check-in.
    assert {:ok, :dispatched} =
             Router.fire_for(AgentsGoalHeartbeat.key(), leader, %{kind: :cron, fired_at: @t0})
  end

  # ── the real hand-off ────────────────────────────────────────────────

  describe "the real hand-off" do
    setup do
      Application.delete_env(:platform, @dispatcher)
      leader = agent!()
      PlatformWeb.Endpoint.subscribe("runtime:#{leader.socket}")
      %{leader: leader, space: goal!(leader)}
    end

    test "reaches the leader's runtime with the space as reply target only", ctx do
      assert minutes([0]) == [{0, ctx.space.id}]
      assert_received %Phoenix.Socket.Broadcast{event: "attention", payload: %{signal: signal}}
      assert signal.metadata.space_id == ctx.space.id
      assert signal.prompt =~ "Goal check-in for ##{ctx.space.name}"
      refute Map.has_key?(signal, :space_id)
    end

    test "a leader removed after the last read is not added back", ctx do
      dispatch_to(:remove_first)
      assert minutes([0]) == [{0, ctx.space.id}]
      assert_received %Phoenix.Socket.Broadcast{event: "attention"}
      assert Chat.get_agent_participant(ctx.space.id, ctx.leader.id) == nil
    end

    test "a runtime that drops at the last moment keeps the goal due, without a dead letter",
         ctx do
      signal = %{
        reason: :system_event,
        metadata: %{agent_id: ctx.leader.id, space_id: ctx.space.id, goal_check_in: true}
      }

      RuntimePresence.untrack(ctx.leader.socket)
      assert AgentResponder.respond(signal) == {:error, :runtime_offline}
      assert Repo.aggregate(Platform.Federation.DeadLetter, :count) == 0

      # Control: any other system event is still kept for the runtime.
      other = %{signal | metadata: Map.delete(signal.metadata, :goal_check_in)}
      capture_log(fn -> AgentResponder.respond(other) end)
      assert Repo.aggregate(Platform.Federation.DeadLetter, :count) == 1
    end
  end

  # ── the prompt ───────────────────────────────────────────────────────

  test "the prompt of an uncounted goal, whole" do
    setter = Repo.update!(Ecto.Changeset.change(user!(), name: "Sam Setter"))

    space =
      goal!(agent!(), %{
        kind: "dm",
        goal: "Find {{drive}} recipes",
        priority: 85,
        set_by_type: "user",
        set_by_id: setter.id,
        set_at: ~U[2026-06-09 08:00:00.000000Z]
      })

    minutes([0])
    assert [%{metadata: %{prompt: prompt}}] = signals()

    # A placeholder typed into a goal is text like any other.
    assert prompt == """
           Goal check-in for your DM with Seat (space id #{space.id}). Priority: Very high.

           Goal: Find {{drive}} recipes

           Set by Sam Setter on 9 June 2026. You lead this goal.

           This is the first beat; there is no prior claim to check.

           You are the only agent working this goal. There is no one to delegate to; this is yours. Pick the next useful step toward the goal and take it this turn. Report what you did and what changed.

           Do the next piece of work now, post what changed in the space, and end with one line starting "Next:".

           If the goal is finished, say so and clear it with space_goal_clear.
           """
  end

  test "the prompt of a counted goal, whole" do
    space = goal!(agent!(), %{kind: "dm", goal: "Close backlog items"})
    minutes([0])
    assert [%{metadata: %{prompt: prompt}}] = signals()

    assert prompt == """
           Goal check-in for your DM with Seat (space id #{space.id}). Priority: Normal.

           Goal: Close backlog items

           You lead this goal.

           This is the first beat; there is no prior claim to check.

           Measurement: 0 open tasks (first measurement — no prior run to compare against). Use this number as given.

           You are the only agent working this goal. There is no one to delegate to; this is yours. Pick the single open item that most moves the measurement and work it this turn. Report what you picked and what changed.

           Do the next piece of work now, post what changed in the space, and end with one line starting "Next:".

           If the goal is finished, say so and clear it with space_goal_clear.
           """
  end

  test "an uncounted goal is asked about its last Next: line without shipping or a count" do
    leader = agent!()
    space = goal!(leader, %{goal: "Find three dinner recipes"})

    minutes([0], fn _minute, _claim -> say!(space, leader, at(1), "Two so far.\nNext: a soup") end)

    minutes([60])
    assert [_first, %{metadata: %{prompt: prompt}}] = signals()

    assert prompt =~
             "Last beat you said you would: a soup. Did you do it? Say yes or no and what changed."

    refute prompt =~ ~r/measure|number|ship|task/i
  end

  test "the leader's last Next: line comes back, past a failure line its client posted" do
    leader = agent!()
    space = goal!(leader, %{goal: "Close backlog items"})

    minutes([0], fn _minute, _claim ->
      say!(space, leader, at(1), "Halfway.\nNext: book the room")
      say!(space, leader, at(2), @failed_turn)
    end)

    minutes([60])
    assert [_first, %{metadata: %{prompt: prompt}}] = signals()
    assert prompt =~ "Last beat you said you would: book the room. Did it ship?"
  end

  test "a goal hands over to agents in its own space only; the rail space to all" do
    leader = agent!()
    outsider = agent!("Outsider")
    here = agent!("Insider")

    for agent <- [leader, outsider, here] do
      Repo.update_all(from(r in AgentRuntime, where: r.runtime_id == ^agent.socket),
        set: [agent_id: agent.id, metadata: %{"client_info" => %{"features" => []}}]
      )
    end

    space = goal!(leader)
    seat!(space, "agent", here.id)

    names = fn ->
      Enum.map(AgentsGoalHeartbeat.preview_context(space).delegates, & &1.agent_id)
    end

    assert names.() == [here.id]
    change!(row(space), rail: true)
    assert Enum.sort(names.()) == Enum.sort([here.id, outsider.id])
  end

  test "the seeded template is the code default" do
    alias Platform.Orchestration.PromptTemplates

    slug = AgentsGoalHeartbeat.template_slug()
    assert slug == "agents.goal_check_in.v1"
    template = PromptTemplates.get_template_by_slug(slug)
    assert template.content == PromptTemplates.default_content_for_slug(slug)
    default = Enum.find(PromptTemplates.default_templates(), &(&1.slug == slug))
    assert template.variables == default.variables
    refute template.content =~ "hour"
  end

  # ── the timer ────────────────────────────────────────────────────────

  test "the scheduler sends what is due, from its own tasks, by its own clock" do
    space = goal!(agent!())
    later = goal!(agent!(), %{next_check_at: at(1)})
    {:ok, clock} = Elixir.Agent.start_link(fn -> @t0 end)

    scheduler =
      start_supervised!(
        {Scheduler,
         name: :goal_check_in_test,
         interval: :manual,
         clock: fn -> Elixir.Agent.get(clock, & &1) end}
      )

    assert [%{space_id: id}] = Scheduler.tick(scheduler)
    assert id == space.id
    assert_receive %{metadata: %{space_id: ^id}}, 5_000

    Elixir.Agent.update(clock, fn _ -> at(1) end)
    id = later.id
    send(scheduler, :tick)
    assert_receive %{metadata: %{space_id: ^id}}, 5_000
    assert Process.alive?(scheduler)
  end

  # ── check in now ─────────────────────────────────────────────────────

  describe "check_in_now" do
    setup do
      admin = TenancyFixtures.root_admin!()
      leader = agent!()
      space = goal!(leader, %{next_check_at: at(600)})
      seat!(space, "user", admin.id)
      %{admin: admin, by: {:user, admin.id}, leader: leader, space: space}
    end

    defp now!(ctx, space, opts \\ []),
      do: SpaceGoals.check_in_now(ctx.by, space.id, Keyword.put_new(opts, :now, @t0))

    test "sends at once, also while another goal's check-in is open", ctx do
      other = goal!(ctx.leader)
      assert minutes([0]) == [{0, other.id}]

      assert {:ok, goal} = now!(ctx, ctx.space)
      assert {goal.last_check_at, goal.next_check_at} == {@t0, at(60)}
      assert [_other, %{metadata: %{space_id: id}}] = signals()
      assert id == ctx.space.id
    end

    test "refuses while its own is open, and sends after the answer", ctx do
      assert {:ok, _} = now!(ctx, ctx.space)
      assert now!(ctx, ctx.space, now: at(59)) == {:error, :still_waiting}
      say!(ctx.space, ctx.leader, at(2))
      assert {:ok, _} = now!(ctx, ctx.space, now: at(3))
      assert length(signals()) == 2
    end

    test "refuses while paused or offline, and changes nothing", ctx do
      before = row(ctx.space)
      RuntimePresence.untrack(ctx.leader.socket)
      assert now!(ctx, ctx.space) == {:error, :leader_offline}
      put_status(ctx.leader, "archived")
      assert now!(ctx, ctx.space) == {:error, :paused}
      assert row(ctx.space) == before
      assert signals() == []
    end

    test "works with check-ins off and for old text without a row, which stays off", ctx do
      Repo.delete!(row(ctx.space))
      assert {:ok, %{state: :off, next_check_at: nil, set_by: nil}} = now!(ctx, ctx.space)
      assert length(signals()) == 1
      assert minutes(0..130) == []
    end

    test "a hand-off that fails says so and leaves the schedule alone", ctx do
      before = Map.drop(row(ctx.space), [:updated_at])
      dispatch_to(:fail)
      capture_log(fn -> assert now!(ctx, ctx.space) == {:error, :not_sent} end)
      assert Map.drop(row(ctx.space), [:updated_at]) == before
    end

    test "is for whoever may change the goal, under the install's setting", ctx do
      member = Platform.InsightFixtures.person!("member")
      stranger = Platform.InsightFixtures.person!("member")
      seat!(ctx.space, "user", member.id)
      other = agent!("Other")
      seat!(ctx.space, "agent", other.id)
      check = &SpaceGoals.check_in_now(&1, ctx.space.id, now: @t0)

      assert check.({:user, member.id}) == {:error, :forbidden}
      {:ok, _} = SpaceGoals.Policy.update(ctx.admin, %{who_can_set: "everyone"})
      assert check.({:user, stranger.id}) == {:error, :forbidden}
      assert check.({:agent, other.id}) == {:error, :not_leader}
      assert signals() == []
      assert {:ok, _} = check.({:user, member.id})

      assert SpaceGoals.check_in_now(ctx.by, "nope") == {:error, :forbidden}
      {:ok, _} = Chat.update_space(ctx.space, %{goal: nil})
      assert now!(ctx, ctx.space) == {:error, :no_goal}
    end

    test "through the admin page: a channel, and never a goal hidden from the admin", ctx do
      dm = goal!(ctx.leader, %{kind: "dm"})
      channel = goal!(agent!())
      assert now!(ctx, dm, admin: true) == {:error, :private_space}
      assert signals() == []
      assert {:ok, _} = now!(ctx, channel, admin: true)
    end
  end

  # ── what a screen reads ──────────────────────────────────────────────

  describe "last_next_line" do
    setup do
      leader = agent!()
      space = goal!(leader, %{set_at: @t0})
      %{leader: leader, space: space, in: {:user, actor(space)}}
    end

    test "is the leader's newest Next: line since the goal was set", ctx do
      say!(ctx.space, ctx.leader, at(-5), "Next: from an older goal")
      assert SpaceGoals.last_next_line(ctx.space, ctx.in) == nil

      newest = say!(ctx.space, ctx.leader, at(5), "Done.\n  next: " <> String.duplicate("é", 400))
      say!(ctx.space, ctx.leader, at(6), "No plan in this one. Next: is not at its start\nNext: ")
      assert SpaceGoals.last_next_line(ctx.space.id, ctx.in) == String.duplicate("é", 280)

      say!(ctx.space, ctx.leader, at(4), "Next: the one before")
      Repo.update!(Ecto.Changeset.change(newest, deleted_at: at(7)))
      assert SpaceGoals.last_next_line(ctx.space, ctx.in) == "the one before"
    end

    test "has no lower bound when nobody recorded when the goal was set", ctx do
      change!(row(ctx.space), set_at: nil)
      say!(ctx.space, ctx.leader, at(-5000), "Next: long ago")
      assert SpaceGoals.last_next_line(ctx.space, ctx.in) == "long ago"
    end
  end

  test "neither the Next: line nor the preview is given to someone the goal is hidden from" do
    admin = {:user, TenancyFixtures.root_admin!().id}

    for kind <- ~w(dm group) do
      leader = agent!()
      space = goal!(leader, %{kind: kind})
      say!(space, leader, at(1), "Next: something private")

      assert SpaceGoals.last_next_line(space, admin) == nil
      assert SpaceGoals.preview_prompt(space, admin) == nil
      assert SpaceGoals.preview_prompt(space.id, nil) == nil

      inside = {:user, actor(space)}
      assert SpaceGoals.last_next_line(space, inside) == "something private"
      assert SpaceGoals.preview_prompt(space, inside) =~ space.goal
    end
  end

  test "the preview is what goes out, and records nothing" do
    space = goal!(agent!(), %{goal: "Close backlog items"})
    viewer = {:user, actor(space)}
    before = {row(space), Repo.reload!(space)}

    preview = SpaceGoals.preview_prompt(space.id, viewer)
    assert {row(space), Repo.reload!(space)} == before

    minutes([0])
    assert [%{metadata: %{prompt: ^preview}}] = signals()
    assert preview =~ "Measurement: 0 open tasks"
    assert SpaceGoals.preview_prompt(%{space | goal: nil}, viewer) == nil
  end

  test "the preview leaves out the count of a project the viewer may not see" do
    org_id = TenancyFixtures.acme_org_id()
    {:ok, project} = Platform.Tasks.create_project(%{name: "Hush #{n()}", org_id: org_id})
    space = goal!(agent!(), %{goal: "Close backlog items"})

    {:ok, space} =
      Chat.update_space(space, %{org_id: org_id, metadata: %{"goal_project_id" => project.id}})

    # No membership at all: in the space, and sees no project.
    preview = SpaceGoals.preview_prompt(space, {:user, actor(space)})
    assert preview =~ space.goal
    refute preview =~ "Measurement"
    refute preview =~ project.name

    admin = TenancyFixtures.root_admin!()
    seat!(space, "user", admin.id)
    assert SpaceGoals.preview_prompt(space, {:user, admin.id}) =~ "open tasks in #{project.name}"
  end
end
