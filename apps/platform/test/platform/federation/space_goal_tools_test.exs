defmodule Platform.Federation.SpaceGoalToolsTest do
  @moduledoc """
  `space_goal_get`, `space_goal_set` and `space_goal_clear` (task 01a2cdeb-95e6
  stage 3), through `ToolArguments.dispatch/3`, the door both transports use.
  The rules themselves are tested in `space_goals_test.exs`; here it is that an
  agent meets them, and what it is told. That a guest's runtime does not get the
  tools is in `test/security/`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Platform.Access.Restrictions
  alias Platform.Access.RuntimeProfiles
  alias Platform.Access.ToolPermissions
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Chat.Space
  alias Platform.Federation.RuntimePresence
  alias Platform.Federation.ToolArguments
  alias Platform.Federation.ToolSurface
  alias Platform.Repo
  alias Platform.Responsibilities
  alias Platform.Responsibilities.Handlers.AgentsGoalHeartbeat
  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.Cadence
  alias Platform.SpaceGoals.Scheduler
  alias Platform.SpaceGoals.Setting
  alias Platform.Tenancy.OrgMembership
  alias Platform.TenancyFixtures

  @text "Find three dinner recipes"
  @dispatcher :responsibility_router_native_dispatcher

  @test_pid :space_goal_tools_test_pid

  defmodule Capture do
    @moduledoc false
    def handle(%{metadata: %{space_id: space_id}}),
      do: send(Application.get_env(:platform, :space_goal_tools_test_pid), {:sent, space_id})
  end

  setup do
    space = space!("channel")
    [first, second, outsider] = for name <- ~w(First Second Outsider), do: agent!(name)
    seat!(space, "agent", first.id)
    seat!(space, "agent", second.id)
    %{space: space, first: first, second: second, outsider: outsider}
  end

  # ── fixtures ─────────────────────────────────────────────────────────

  defp n, do: System.unique_integer([:positive])

  defp space!(kind, attrs \\ %{}) do
    n = n()

    base = %Space{
      kind: kind,
      name: if(kind == "dm", do: nil, else: "Goal tools #{n}"),
      slug: if(kind == "channel", do: "goal-tools-#{n}"),
      org_id: TenancyFixtures.acme_org_id()
    }

    Repo.insert!(struct!(base, attrs))
  end

  # An agent with a connected runtime of its own, owned by a member.
  defp agent!(name, attrs \\ %{}) do
    n = n()

    owner =
      Repo.insert!(%User{
        email: "goal-tools-#{n}@example.com",
        name: "Owner #{n}",
        oidc_sub: "oidc-goal-tools-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: owner.id,
      org_id: TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    runtime =
      Repo.insert!(%AgentRuntime{
        runtime_id: "goal-tools-rt-#{n}",
        owner_user_id: owner.id,
        status: "active"
      })

    agent =
      Repo.insert!(
        struct!(
          %Agent{
            slug: "goal-tools-#{n}",
            name: "#{name} #{n}",
            status: "active",
            runtime_type: "external",
            runtime_id: runtime.id
          },
          attrs
        )
      )

    runtime = Repo.update!(Ecto.Changeset.change(runtime, agent_id: agent.id))

    {:ok, _profile} =
      RuntimeProfiles.create_for_runtime(runtime, AgentRuntime.default_tool_profile(), nil)

    Map.put(agent, :socket, runtime.runtime_id)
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

  defp admin!(space) do
    admin = TenancyFixtures.root_admin!()
    seat!(space, "user", admin.id)
    admin
  end

  defp call(tool, agent, space_id, args \\ %{}) do
    ToolArguments.dispatch("space_goal_#{tool}", Map.put(args, "space_id", space_id), %{
      agent_id: agent.id,
      runtime_id: agent.socket
    })
  end

  defp set!(agent, space, args \\ %{}) do
    {:ok, goal} = call("set", agent, space.id, Map.merge(%{"goal" => @text}, args))
    goal
  end

  defp row(space), do: Repo.one(from(g in Setting, where: g.space_id == ^space.id))

  defp stored(space) do
    s = Repo.reload!(space)
    {s.goal, s.leader_agent_id, s.metadata, row(space)}
  end

  # ── set and get ──────────────────────────────────────────────────────

  test "setting a goal on a space without one makes the caller its leader", ctx do
    assert {:ok, %{goal: nil, message: "This space has no goal."}} =
             call("get", ctx.first, ctx.space.id)

    goal = set!(ctx.first, ctx.space)
    first = %{agent_id: ctx.first.id, name: ctx.first.name}

    assert %{
             goal: @text,
             leader: ^first,
             you_lead: true,
             mode: :every,
             check_in_minutes: 1440,
             at_hour_utc: nil,
             cadence: "Every day",
             priority: 50,
             priority_label: "Normal",
             state: :active,
             state_reason: nil,
             changed_by: nil,
             last_check_at: nil
           } = goal

    assert goal.set_by == %{type: "agent", id: ctx.first.id, name: ctx.first.name}
    assert goal.message == "You lead this goal. Check-ins: Every day. Tell the people here."

    assert %{set_by_type: "agent", set_by_id: id} = row(ctx.space)
    assert id == ctx.first.id

    # Another participant reads the same, and that it does not lead.
    assert {:ok, read} = call("get", ctx.second, ctx.space.id)
    refute read.you_lead
    assert read.last_next_line == nil
    assert Map.drop(read, [:you_lead, :last_next_line]) == Map.drop(goal, [:you_lead, :message])
    assert {:ok, _} = Jason.encode(read)
  end

  test "get carries the leader's last Next: line", ctx do
    set!(ctx.first, ctx.space)
    seat = Repo.get_by!(Participant, space_id: ctx.space.id, participant_id: ctx.first.id)

    Repo.insert!(%Message{
      space_id: ctx.space.id,
      participant_id: seat.id,
      author_agent_id: ctx.first.id,
      author_participant_type: "agent",
      content: "Two found.\nNext: the third one"
    })

    assert {:ok, %{last_next_line: line}} = call("get", ctx.second, ctx.space.id)
    assert line =~ "the third one"
  end

  test "the leader changes the goal, and what it leaves out keeps its value", ctx do
    set!(ctx.first, ctx.space, %{"check_in_minutes" => 60, "priority" => 85})
    goal = set!(ctx.first, ctx.space, %{"goal" => "Find four"})

    assert %{goal: "Find four", check_in_minutes: 60, priority: 85, priority_label: "Very high"} =
             goal

    assert goal.changed_by.id == ctx.first.id
    assert %{check_in_minutes: 60, priority: 10} = set!(ctx.first, ctx.space, %{"priority" => 10})
  end

  test "100 minutes is stored as the nearest stop, and the reply says so", ctx do
    goal = set!(ctx.first, ctx.space, %{"check_in_minutes" => 100})

    assert %{check_in_minutes: 120, cadence: "Every 2 hours"} = goal

    assert goal.message =~
             "Check-ins: Every 2 hours (the nearest to the 100 minutes you asked for)."

    assert row(ctx.space).every_minutes == 120
  end

  test "an agent may not ask for less than an hour; a person may go down to a minute", ctx do
    assert {:error, %{code: :invalid_check_in_minutes, error: error}} =
             call("set", ctx.first, ctx.space.id, %{"goal" => @text, "check_in_minutes" => 59})

    assert error == "space_goal_set: `check_in_minutes` must be a whole number, 60 to 2880"
    assert row(ctx.space) == nil

    assert %{check_in_minutes: 60, cadence: "Every hour"} =
             set!(ctx.first, ctx.space, %{"check_in_minutes" => 60})

    by = {:user, admin!(ctx.space).id}
    assert {:ok, %{every_minutes: 1}} = SpaceGoals.set(by, ctx.space.id, %{every_minutes: 1})

    # What the tool tells an agent is the same limit.
    tool = Enum.find(ToolSurface.list_tools(["space"]), &(&1.name == "space_goal_set"))
    words = tool.parameters.check_in_minutes.description
    assert words =~ "Minutes between check-ins, 60 to 2880, stored as the nearest of 60, 120,"
  end

  test "an agent that changes only text or priority keeps a shorter rhythm a person chose", ctx do
    set!(ctx.first, ctx.space)
    by = {:user, admin!(ctx.space).id}
    {:ok, _} = SpaceGoals.set(by, ctx.space.id, %{every_minutes: 5})

    assert %{goal: "Find four", check_in_minutes: 5} =
             set!(ctx.first, ctx.space, %{"goal" => "Find four"})

    assert %{priority: 90, check_in_minutes: 5, cadence: "Every 5 minutes"} =
             set!(ctx.first, ctx.space, %{"goal" => "Find four", "priority" => 90})

    assert row(ctx.space).every_minutes == 5
  end

  test "numbers outside their range are refused and nothing is stored", ctx do
    shortest = Cadence.agent_min_minutes()
    assert shortest in Cadence.stops()

    for minutes <- [shortest - 1, 2881, "soon", 1.5] do
      assert {:error, %{code: :invalid_check_in_minutes, recoverable: true, error: error}} =
               call("set", ctx.first, ctx.space.id, %{
                 "goal" => @text,
                 "check_in_minutes" => minutes
               })

      assert error ==
               "space_goal_set: `check_in_minutes` must be a whole number, #{shortest} to 2880"
    end

    for priority <- [0, 101, "high"] do
      assert {:error, %{code: :invalid_priority}} =
               call("set", ctx.first, ctx.space.id, %{"goal" => @text, "priority" => priority})
    end

    assert row(ctx.space) == nil

    assert set!(ctx.first, ctx.space, %{"check_in_minutes" => shortest}).check_in_minutes ==
             shortest
  end

  test "a goal that is too long is refused without repeating it", ctx do
    long = String.duplicate("secret ", 80)

    log =
      capture_log(fn ->
        assert {:error, %{code: :goal_too_long} = refusal} =
                 call("set", ctx.first, ctx.space.id, %{"goal" => long})

        refute inspect(refusal) =~ "secret"
      end)

    refute log =~ "secret"
    assert Repo.reload!(ctx.space).goal == nil
  end

  # ── who may ──────────────────────────────────────────────────────────

  test "a second agent can neither change nor clear the goal", ctx do
    set!(ctx.first, ctx.space)
    before = stored(ctx.space)

    for {tool, args} <- [{"set", %{"goal" => "Mine now"}}, {"clear", %{}}] do
      assert {:error, %{code: :not_leader, recoverable: true} = refusal} =
               call(tool, ctx.second, ctx.space.id, args)

      assert refusal.error == "space_goal_#{tool}: #{ctx.first.name} leads this goal"

      assert refusal.suggestion ==
               "Ask #{ctx.first.name} to do it, or a person in this space."
    end

    assert stored(ctx.space) == before
  end

  test "after a person picks another leader, only that one may change it", ctx do
    set!(ctx.first, ctx.space)
    by = {:user, admin!(ctx.space).id}
    {:ok, _} = SpaceGoals.set(by, ctx.space.id, %{leader_agent_id: ctx.second.id})

    for {tool, args} <- [{"set", %{"goal" => "Still mine"}}, {"clear", %{}}] do
      assert {:error, %{code: :not_leader}} = call(tool, ctx.first, ctx.space.id, args)
    end

    assert %{goal: "Find five", you_lead: true} =
             set!(ctx.second, ctx.space, %{"goal" => "Find five"})

    assert {:ok, %{cleared: true}} = call("clear", ctx.second, ctx.space.id)
  end

  test "an agent outside the space is refused by all three tools", ctx do
    set!(ctx.first, ctx.space)
    before = stored(ctx.space)
    denied = {:error, ToolSurface.space_write_denied(ctx.space.id)}

    assert call("get", ctx.outsider, ctx.space.id) == denied
    assert call("set", ctx.outsider, ctx.space.id, %{"goal" => "Hijacked"}) == denied
    assert call("clear", ctx.outsider, ctx.space.id) == denied
    assert stored(ctx.space) == before
  end

  test "a DM the agent is not in looks the same with a goal, without one, and when it does not exist",
       ctx do
    with_goal = space!("dm")
    seat!(with_goal, "agent", ctx.first.id)
    set!(ctx.first, with_goal)
    without = space!("dm")
    seat!(without, "agent", ctx.first.id)

    for id <- [with_goal.id, without.id, Ecto.UUID.generate(), "no-such-space"],
        {tool, args} <- [{"get", %{}}, {"set", %{"goal" => "x"}}, {"clear", %{}}] do
      assert call(tool, ctx.outsider, id, args) == {:error, ToolSurface.space_write_denied(id)}
    end
  end

  test "a channel the agent may no longer read does not show its goal", ctx do
    set!(ctx.first, ctx.space)
    assert {:ok, %{goal: @text}} = call("get", ctx.first, ctx.space.id)
    {:ok, _} = Restrictions.restrict_space(ctx.space, ["admin"], admin!(ctx.space).id)

    assert {:error, %{restricted: true} = refusal} = call("get", ctx.first, ctx.space.id)
    refute inspect(refusal) =~ @text
  end

  # ── what is for people, and where ────────────────────────────────────

  test "a leader argument is refused, whatever it is called", ctx do
    refuse = fn agent, key, value ->
      assert {:error, %{code: :leader_is_for_people, error: error}} =
               call("set", agent, ctx.space.id, %{"goal" => @text, key => value})

      assert error ==
               "space_goal_set: a person chooses the leader in the space's Goal settings"
    end

    for key <- ~w(leader leader_agent_id leader_id agent_id) do
      refuse.(ctx.first, key, ctx.second.id)
      refuse.(ctx.first, key, ctx.first.id)
    end

    assert row(ctx.space) == nil

    # On the goal it leads too, where it would hand it over.
    set!(ctx.first, ctx.space)
    refuse.(ctx.first, "leader", ctx.second.id)
    assert Repo.reload!(ctx.space).leader_agent_id == ctx.first.id

    # A client that sends every parameter it knows as null asked for nothing.
    assert %{you_lead: true} = set!(ctx.first, ctx.space, %{"leader" => nil})
  end

  test "a project argument is refused", ctx do
    assert {:error, %{code: :project_is_for_people}} =
             call("set", ctx.first, ctx.space.id, %{
               "goal" => @text,
               "project_id" => Ecto.UUID.generate()
             })

    assert row(ctx.space) == nil
  end

  test "each other refusal says what is wrong and who can help", ctx do
    set = fn agent, space, goal -> call("set", agent, space.id, %{"goal" => goal}) end

    execution = space!("execution")
    seat!(execution, "agent", ctx.first.id)
    assert {:error, %{code: :not_a_goal_space} = refusal} = set.(ctx.first, execution, @text)
    assert refusal.error == "space_goal_set: goals are only for channels, groups and DMs"

    archived = space!("channel", %{archived_at: DateTime.utc_now()})
    seat!(archived, "agent", ctx.first.id)
    assert {:error, %{code: :space_archived} = refusal} = set.(ctx.first, archived, @text)
    assert refusal.error == "space_goal_set: this space is archived"

    deaf = agent!("Deaf", %{runtime_type: "built_in", runtime_id: nil})
    seat!(ctx.space, "agent", deaf.id)
    assert {:error, %{code: :leader_cannot_receive} = refusal} = set.(deaf, ctx.space, @text)
    assert refusal.error =~ "you cannot receive check-ins"

    assert {:error, %{code: :no_goal}} = call("clear", ctx.first, ctx.space.id)

    set!(ctx.first, ctx.space)
    Repo.update!(Ecto.Changeset.change(Repo.get!(Agent, ctx.first.id), status: "archived"))

    for result <- [
          set.(ctx.second, ctx.space, "Mine now"),
          call("clear", ctx.second, ctx.space.id)
        ] do
      assert {:error, %{code: :no_usable_leader, suggestion: suggestion}} = result
      assert suggestion =~ "A person must pick a leader in the space's Goal settings."
    end

    assert {:ok, %{state: :paused, state_reason: "The leader was archived."}} =
             call("get", ctx.second, ctx.space.id)
  end

  test "a missing argument is refused by name", ctx do
    context = %{agent_id: ctx.first.id, runtime_id: ctx.first.socket}

    for tool <- ~w(get set clear) do
      assert {:error, %{code: :missing_space_id}} =
               ToolArguments.dispatch("space_goal_#{tool}", %{"goal" => @text}, context)
    end

    assert {:error, %{code: :missing_goal}} = call("set", ctx.first, ctx.space.id)
  end

  # ── clear ────────────────────────────────────────────────────────────

  test "clearing stops the check-ins of that goal and of no other", ctx do
    Application.put_env(:platform, @test_pid, self())
    Application.put_env(:platform, @dispatcher, {Capture, :handle})

    on_exit(fn ->
      Application.delete_env(:platform, @dispatcher)
      Application.delete_env(:platform, @test_pid)
    end)

    [spec] = AgentsGoalHeartbeat.register()
    {:ok, _row} = Responsibilities.upsert_by_key(spec)

    for %{socket: socket} <- [ctx.first, ctx.second] do
      RuntimePresence.track(socket)
      on_exit(fn -> RuntimePresence.untrack(socket) end)
    end

    other = space!("group")
    seat!(other, "agent", ctx.second.id)
    set!(ctx.first, ctx.space, %{"check_in_minutes" => 60})
    set!(ctx.second, other, %{"check_in_minutes" => 60})

    start = DateTime.utc_now()
    clock = start_supervised!({Elixir.Agent, fn -> start end})

    scheduler =
      start_supervised!(
        {Scheduler,
         name: :space_goal_tools_test,
         interval: :manual,
         clock: fn -> Elixir.Agent.get(clock, & &1) end}
      )

    # The spaces whose leader was really sent a check-in. Each one goes out from
    # its own task, so wait for it before the clock moves.
    tick = fn hours ->
      Elixir.Agent.update(clock, fn _ -> DateTime.add(start, hours * 60 + 1, :minute) end)
      ids = scheduler |> Scheduler.tick() |> Enum.map(& &1.space_id) |> Enum.sort()
      for id <- ids, do: assert_receive({:sent, ^id}, 5_000)
      ids
    end

    assert tick.(0) == []
    assert tick.(1) == Enum.sort([ctx.space.id, other.id])

    assert {:ok, %{cleared: true} = cleared} = call("clear", ctx.first, ctx.space.id)
    assert cleared.message =~ "check-ins have stopped"

    assert tick.(3) == [other.id]
    assert tick.(5) == [other.id]
    assert {nil, nil, _metadata, nil} = stored(ctx.space)
    assert {:ok, %{goal: nil}} = call("get", ctx.first, ctx.space.id)
  end

  # A line in the space could be relayed to another install that shares it.
  test "the tools post nothing in the space and send nothing on its topic", ctx do
    ChatPubSub.subscribe(ctx.space.id)
    set!(ctx.first, ctx.space)
    set!(ctx.first, ctx.space, %{"goal" => "Find four"})
    {:ok, _} = call("get", ctx.first, ctx.space.id)
    {:ok, _} = call("clear", ctx.first, ctx.space.id)

    refute_receive _, 100
    refute Repo.exists?(from(m in Message, where: m.space_id == ^ctx.space.id))
  end

  # ── the definitions ──────────────────────────────────────────────────

  test "the tools are in the space bundle, for members and admins, and say when to use them" do
    tools = Map.new(ToolSurface.list_tools(["space"]), &{&1.name, &1})

    for name <- ~w(space_goal_get space_goal_set space_goal_clear) do
      assert %{bundle: "space", parameters: %{space_id: %{required: true}}} = tools[name]
      assert ToolPermissions.for_tool(name) == "agents.manage_own"
    end

    set = tools["space_goal_set"]

    assert Map.keys(set.parameters) |> Enum.sort() ==
             [:check_in_minutes, :goal, :priority, :space_id]

    assert set.description =~ "until it is cleared"
    assert set.description =~ "Never set a goal nobody asked for."
    assert set.description =~ "tell the people in the space"
    assert set.parameters.check_in_minutes.description =~ "only when a person wants it"
    assert tools["space_goal_clear"].description =~ "tell the people in the space"
  end
end
