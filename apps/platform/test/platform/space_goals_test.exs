defmodule Platform.SpaceGoalsTest do
  @moduledoc """
  `Platform.SpaceGoals` (task 01a2cdeb-95e6 stage 1): who may write a goal,
  who leads it, what a write stores and tells, and the state it reads as.
  The row lock is tested in `space_goals/lock_test.exs`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query
  import Platform.InsightFixtures, only: [person!: 0, person!: 1, person!: 2]

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.Audit.Event
  alias Platform.Chat
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Repo
  alias Platform.Responsibilities.Handlers.AgentsGoalHeartbeat
  alias Platform.SpaceGoals
  alias Platform.SpaceGoals.Policy
  alias Platform.SpaceGoals.Setting
  alias Platform.Tenancy.OrgMembership
  alias Platform.TenancyFixtures

  @now ~U[2026-06-15 10:30:00.000000Z]
  @text "Find three dinner recipes"

  setup do
    admin = TenancyFixtures.root_admin!()
    space = space!("channel")
    seat!(space, "user", admin.id)
    leader = agent!("Leader")
    seat!(space, "agent", leader.id)
    %{admin: admin, by: {:user, admin.id}, space: space, leader: leader}
  end

  defp n, do: System.unique_integer([:positive])

  defp space!(kind, attrs \\ %{}) do
    n = n()
    slug = if kind == "channel", do: "space-goals-#{n}"

    Repo.insert!(struct!(%Space{kind: kind, name: "Space goals #{n}", slug: slug}, attrs))
  end

  defp user! do
    n = n()

    Repo.insert!(%User{
      email: "space-goals-#{n}@example.com",
      name: "Person #{n}",
      oidc_sub: "oidc-space-goals-#{n}"
    })
  end

  # An agent with a connected runtime of its own, unless told otherwise.
  defp agent!(name, attrs \\ %{}) do
    n = n()

    runtime =
      Repo.insert!(
        AgentRuntime.changeset(%AgentRuntime{}, %{
          runtime_id: "space-goals-rt-#{n}",
          owner_user_id: user!().id,
          status: "active"
        })
      )

    Repo.insert!(
      struct!(
        %Agent{
          slug: "space-goals-#{n}",
          name: name,
          status: "active",
          runtime_type: "external",
          runtime_id: runtime.id
        },
        attrs
      )
    )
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

  defp set!(ctx, attrs \\ %{}) do
    attrs = Map.merge(%{text: @text, leader_agent_id: ctx.leader.id}, attrs)
    {:ok, goal} = SpaceGoals.set(ctx.by, ctx.space.id, attrs, now: @now)
    goal
  end

  defp row(space), do: Repo.one(from(g in Setting, where: g.space_id == ^space.id))

  # Everything a write may touch, for "nothing was written".
  defp snapshot(space) do
    s = Repo.reload!(space)
    {s.goal, s.leader_agent_id, s.metadata, row(space), length(audits(space))}
  end

  defp audits(space) do
    Repo.all(
      from(e in Event,
        where: e.resource_id == ^space.id and like(e.event_type, "platform.chat.space_goal_%"),
        order_by: [asc: e.id]
      )
    )
  end

  describe "a new goal" do
    test "defaults to once a day at normal priority, stamped with its setter", ctx do
      goal = set!(ctx)

      assert %{text: @text, mode: :every, every_minutes: 1440, priority: 50} = goal
      assert %{cadence_words: "Every day", priority_label: "Normal", state: :active} = goal
      assert goal.leader.agent_id == ctx.leader.id
      assert goal.set_by == %{type: "user", id: ctx.admin.id, name: ctx.admin.name}
      assert {goal.set_at, goal.changed_by, goal.changed_at} == {@now, nil, nil}
      assert goal.next_check_at == DateTime.add(@now, 1, :day)
      assert goal == SpaceGoals.get(Repo.reload!(ctx.space), now: @now)
    end

    test "needs text, and settings in range", ctx do
      for text <- [nil, "", "  "] do
        assert SpaceGoals.set(ctx.by, ctx.space.id, %{text: text}) == {:error, :text_required}
      end

      assert SpaceGoals.set(ctx.by, ctx.space.id, %{priority: 10}) == {:error, :text_required}

      for bad <- [
            %{text: String.duplicate("a", 501)},
            %{every_minutes: 0},
            %{every_minutes: 2881},
            %{at_hour_utc: 24},
            %{mode: :daily},
            %{mode: :weekly},
            %{priority: 0},
            %{priority: 101}
          ] do
        assert {:error, %Ecto.Changeset{}} =
                 SpaceGoals.set(ctx.by, ctx.space.id, Map.merge(%{text: @text}, bad))
      end

      assert snapshot(ctx.space) == {nil, nil, %{}, nil, 0}
      assert_raise ArgumentError, fn -> SpaceGoals.set(ctx.by, ctx.space.id, %{leader: "x"}) end
    end

    test "is stored as one line, from a person and from an agent", ctx do
      for by <- [ctx.by, {:agent, ctx.leader.id}] do
        text = " Find leads\r\n\tuntil   Friday\n"

        assert {:ok, %{text: "Find leads until Friday"}} =
                 SpaceGoals.set(by, ctx.space.id, %{text: text})

        assert Repo.reload!(ctx.space).goal == "Find leads until Friday"

        assert SpaceGoals.set(by, ctx.space.id, %{text: " \n\t "}) == {:error, :text_required}
        :ok = SpaceGoals.clear(by, ctx.space.id)
      end

      # Counted as it is stored: 502 characters as typed, 500 as one line.
      long = String.duplicate("a", 249)
      assert {:ok, _} = SpaceGoals.set(ctx.by, ctx.space.id, %{text: "#{long}\n\n\n#{long}a"})

      assert {:error, %Ecto.Changeset{}} =
               SpaceGoals.set(ctx.by, ctx.space.id, %{text: "#{long}\n\n\n#{long}aaa"})
    end

    test "a blank leader is refused, and an omitted one leaves the goal paused", ctx do
      for blank <- [nil, ""] do
        assert SpaceGoals.set(ctx.by, ctx.space.id, %{text: @text, leader_agent_id: blank}) ==
                 {:error, :leader_required}
      end

      assert {:ok, %{leader: nil, state: {:paused, :none}}} =
               SpaceGoals.set(ctx.by, ctx.space.id, %{text: @text})
    end
  end

  describe "changing a goal" do
    test "a snapped cadence moves the next check-in to the last one plus the interval", ctx do
      set!(ctx)
      last = DateTime.add(@now, -20, :minute)
      Repo.update!(Ecto.Changeset.change(row(ctx.space), last_check_at: last))

      {:ok, goal} = SpaceGoals.set(ctx.by, ctx.space.id, %{every_minutes: 7}, now: @now)
      assert {goal.mode, goal.every_minutes} == {:every, 5}
      assert goal.next_check_at == DateTime.add(last, 5, :minute)

      {:ok, goal} = SpaceGoals.set(ctx.by, ctx.space.id, %{at_hour_utc: 9}, now: @now)
      assert goal.mode == :daily
      assert goal.next_check_at == ~U[2026-06-16 09:00:00.000000Z]

      {:ok, goal} = SpaceGoals.set(ctx.by, ctx.space.id, %{at_hour_utc: 11}, now: @now)
      assert goal.next_check_at == ~U[2026-06-15 11:00:00.000000Z]

      {:ok, goal} = SpaceGoals.set(ctx.by, ctx.space.id, %{mode: :off}, now: @now)
      assert {goal.state, goal.next_check_at} == {:off, nil}

      # Turning it on again without an interval takes the one it had.
      {:ok, goal} = SpaceGoals.set(ctx.by, ctx.space.id, %{mode: "every"}, now: @now)
      assert {goal.mode, goal.every_minutes} == {:every, 5}
    end

    test "changed text or priority does not move the next check-in, and stamps changed_by",
         ctx do
      before = set!(ctx)
      other = TenancyFixtures.root_admin!()
      seat!(ctx.space, "user", other.id)
      later = DateTime.add(@now, 3, :hour)

      {:ok, goal} =
        SpaceGoals.set({:user, other.id}, ctx.space.id, %{text: "Find four", priority: 81},
          now: later
        )

      assert {goal.text, goal.priority, goal.priority_label} == {"Find four", 81, "Very high"}
      assert goal.next_check_at == before.next_check_at
      assert {goal.set_by, goal.set_at} == {before.set_by, before.set_at}
      assert {goal.changed_by.id, goal.changed_at} == {other.id, later}
    end

    test "a write that changes nothing stores, audits and broadcasts nothing", ctx do
      set!(ctx)
      before = snapshot(ctx.space)
      :ok = SpaceGoals.subscribe()

      assert {:ok, _} =
               SpaceGoals.set(ctx.by, ctx.space.id, %{text: @text, every_minutes: 1440})

      assert snapshot(ctx.space) == before
      refute_received {:space_goal_changed, _}
    end

    test "a new leader does not inherit the old one's unanswered check-in", ctx do
      set!(ctx)
      since = DateTime.add(@now, -3, :day)

      Repo.update!(
        Ecto.Changeset.change(row(ctx.space), unanswered_since: since, passed_over_since: since)
      )

      assert SpaceGoals.state(ctx.space, now: @now) == :quiet
      next = agent!("Next")
      seat!(ctx.space, "agent", next.id)

      {:ok, goal} = SpaceGoals.set(ctx.by, ctx.space.id, %{leader_agent_id: next.id}, now: @now)
      assert {goal.unanswered_since, goal.passed_over_since} == {nil, nil}
      assert goal.state == :active
    end

    test "the project scope is resolved, and an unknown project writes nothing", ctx do
      set!(ctx)
      before = snapshot(ctx.space)

      assert SpaceGoals.set(ctx.by, ctx.space.id, %{
               text: "Other",
               project_id: Ecto.UUID.generate()
             }) == {:error, :unknown_project}

      assert snapshot(ctx.space) == before
    end
  end

  describe "the project a goal counts" do
    setup ctx do
      org_id = TenancyFixtures.acme_org_id()
      other_org_id = TenancyFixtures.tenant_org_id("initech")
      {:ok, _} = Policy.update(ctx.admin, %{who_can_set: "everyone"})
      space = Repo.update!(Ecto.Changeset.change(ctx.space, org_id: org_id))

      # A member of a sub-org who is in a space of the root org.
      member = user!()

      Repo.insert!(
        OrgMembership.changeset(%OrgMembership{}, %{
          user_id: member.id,
          org_id: other_org_id,
          role: "member"
        })
      )

      seat!(space, "user", member.id)

      %{
        space: space,
        member: {:user, member.id},
        seen: project!("Seen", other_org_id),
        unseen: project!("Unseen", org_id)
      }
    end

    defp project!(name, org_id, attrs \\ %{}) do
      {:ok, project} =
        Platform.Tasks.create_project(Map.merge(%{name: "#{name} #{n()}", org_id: org_id}, attrs))

      project
    end

    defp project_id(space), do: (Repo.reload!(space).metadata || %{})["goal_project_id"]

    test "a sub-org member may choose a project they can see", ctx do
      assert SpaceGoals.project_options(ctx.member, ctx.space) == %{
               locked?: false,
               options: [%{project_id: ctx.seen.id, name: ctx.seen.name}]
             }

      attrs = %{text: @text, leader_agent_id: ctx.leader.id, project_id: ctx.seen.id}
      assert {:ok, goal} = SpaceGoals.set(ctx.member, ctx.space.id, attrs)
      assert {goal.project_id, goal.project_hidden} == {ctx.seen.id, false}
      assert project_id(ctx.space) == ctx.seen.id
    end

    test "a sub-org member may not choose a project they cannot see", ctx do
      before = snapshot(ctx.space)
      attrs = %{text: @text, leader_agent_id: ctx.leader.id, project_id: ctx.unseen.id}

      assert SpaceGoals.set(ctx.member, ctx.space.id, attrs) == {:error, :unknown_project}
      assert snapshot(ctx.space) == before

      # The same project is an admin's to choose.
      assert {:ok, %{project_id: id}} = SpaceGoals.set(ctx.by, ctx.space.id, attrs)
      assert id == ctx.unseen.id
    end

    test "a change by someone who cannot see the project keeps it and does not tell it", ctx do
      set!(ctx, %{project_id: ctx.unseen.id})

      assert %{project_id: nil, project_hidden: true} =
               SpaceGoals.get(ctx.space.id, viewer: ctx.member)

      assert {:ok, goal} = SpaceGoals.set(ctx.member, ctx.space.id, %{priority: 80})
      assert %{priority: 80, project_id: nil, project_hidden: true} = goal
      assert project_id(ctx.space) == ctx.unseen.id

      %{options: options} = SpaceGoals.project_options(ctx.member, Repo.reload!(ctx.space))
      refute Enum.any?(options, &(&1.project_id == ctx.unseen.id))

      unseen_id = ctx.unseen.id

      assert %{project_id: ^unseen_id, project_hidden: false} =
               SpaceGoals.get(ctx.space.id, viewer: ctx.by)
    end

    test "an agent may not pass a project, not even none", ctx do
      as = {:agent, ctx.leader.id}
      assert SpaceGoals.project_options(as, ctx.space).options == []

      for project_id <- [ctx.unseen.id, nil] do
        assert SpaceGoals.set(as, ctx.space.id, %{text: @text, project_id: project_id}) ==
                 {:error, :project_is_for_people}
      end

      assert SpaceGoals.get(ctx.space.id) == nil
      assert {:ok, _} = SpaceGoals.set(as, ctx.space.id, %{text: @text})
    end

    test "a game's development channel keeps its project, whatever is set", ctx do
      game =
        project!("Game", ctx.space.org_id, %{config: %{"development_space_id" => ctx.space.id}})

      Repo.update!(
        Ecto.Changeset.change(Repo.reload!(ctx.space),
          metadata: %{"goal_project_id" => game.id}
        )
      )

      set!(ctx)
      assert SpaceGoals.project_options(ctx.by, Repo.reload!(ctx.space)).locked?
      before = snapshot(ctx.space)

      for project_id <- ["", nil, ctx.unseen.id] do
        assert {project_id, SpaceGoals.set(ctx.by, ctx.space.id, %{project_id: project_id})} ==
                 {project_id, {:error, :project_locked}}

        assert snapshot(ctx.space) == before
      end

      assert {:ok, _} = SpaceGoals.set(ctx.by, ctx.space.id, %{priority: 9, project_id: game.id})
      assert project_id(ctx.space) == game.id
    end
  end

  describe "old goal text without a settings row" do
    setup ctx do
      %{space: Repo.update!(Ecto.Changeset.change(ctx.space, goal: "Old text"))}
    end

    test "reads as off, set by unknown", ctx do
      assert %{mode: :off, state: :off, set_by: nil, set_at: nil, next_check_at: nil} =
               SpaceGoals.get(ctx.space)
    end

    test "stays off through an edit, which records a changer and no setter", ctx do
      assert {:ok, %{mode: :off, set_by: nil, changed_by: %{id: changer}}} =
               SpaceGoals.set(ctx.by, ctx.space.id, %{text: "Edited"})

      assert changer == ctx.admin.id

      assert {:ok, %{mode: :every, every_minutes: 60}} =
               SpaceGoals.set(ctx.by, ctx.space.id, %{every_minutes: 60})
    end
  end

  describe "the permission matrix" do
    test "a root admin who is in the space may set, change and clear", ctx do
      assert SpaceGoals.can_edit?(ctx.by, ctx.space)
      set!(ctx)
      assert {:ok, _} = SpaceGoals.set(ctx.by, ctx.space.id, %{priority: 10})
      assert SpaceGoals.clear(ctx.by, ctx.space.id) == :ok
    end

    test "a root admin outside the space may only through the admin entry point", ctx do
      set!(ctx)
      by = {:user, TenancyFixtures.root_admin!().id}
      before = snapshot(ctx.space)

      refute SpaceGoals.can_edit?(by, ctx.space)
      assert SpaceGoals.set(by, ctx.space.id, %{priority: 10}) == {:error, :forbidden}
      assert SpaceGoals.clear(by, ctx.space.id) == {:error, :forbidden}
      assert snapshot(ctx.space) == before

      assert SpaceGoals.can_edit?(by, ctx.space, admin: true)

      assert {:ok, %{priority: 10}} =
               SpaceGoals.set(by, ctx.space.id, %{priority: 10}, admin: true)

      assert SpaceGoals.clear(by, ctx.space.id, admin: true) == :ok
      refute Chat.participant?(ctx.space.id, elem(by, 1))
    end

    # {setting, who, may set}: every person seated in the space.
    test "people in the space, under both values of the setting", ctx do
      # A person from another install is a "system" participant without an
      # account here.
      remote = Ecto.UUID.generate()
      seat!(ctx.space, "system", remote)

      people = %{
        admin: ctx.admin,
        member: person!(),
        guest: person!("member", external: true),
        guest_admin: person!("admin", external: true),
        no_membership: user!(),
        archived_member: Repo.update!(Ecto.Changeset.change(person!(), archived_at: @now))
      }

      for {who, user} <- people, who != :admin, do: seat!(ctx.space, "user", user.id)
      set!(ctx)
      actors = people |> Map.new(fn {who, u} -> {who, {:user, u.id}} end)
      actors = Map.put(actors, :remote, {:user, remote})

      for {setting, allowed} <- [{"admins", [:admin]}, {"everyone", [:admin, :member]}] do
        policy!(ctx, setting)

        for {who, actor} <- actors do
          before = snapshot(ctx.space)
          may? = who in allowed
          assert {setting, who, SpaceGoals.can_edit?(actor, ctx.space)} == {setting, who, may?}
          priority = System.unique_integer([:positive]) |> rem(100) |> Kernel.+(1)
          result = SpaceGoals.set(actor, ctx.space.id, %{text: "By #{who}", priority: priority})

          if may? do
            assert {:ok, _} = result
          else
            assert {setting, who, result} == {setting, who, {:error, :forbidden}}
            assert SpaceGoals.clear(actor, ctx.space.id) == {:error, :forbidden}
            assert snapshot(ctx.space) == before
          end

          # The admin entry point is for install admins under either value.
          admin_entry = SpaceGoals.set(actor, ctx.space.id, %{priority: priority}, admin: true)
          assert {who, match?({:ok, _}, admin_entry)} == {who, who == :admin}
        end
      end
    end

    test "under everyone a member may set, change, reassign and clear", ctx do
      policy!(ctx, "everyone")
      member = person!()
      by = {:user, member.id}
      next = agent!("Next")
      seat!(ctx.space, "agent", next.id)

      # Membership of the install is not enough: the space comes first.
      assert SpaceGoals.set(by, ctx.space.id, %{text: @text}) == {:error, :forbidden}
      seat!(ctx.space, "user", member.id)

      assert {:ok, %{set_by: %{id: setter}}} =
               SpaceGoals.set(by, ctx.space.id, %{text: @text, leader_agent_id: ctx.leader.id})

      assert setter == member.id
      assert {:ok, _} = SpaceGoals.set(by, ctx.space.id, %{text: "Changed"})
      assert {:ok, goal} = SpaceGoals.set(by, ctx.space.id, %{leader_agent_id: next.id})
      assert goal.leader.agent_id == next.id
      assert SpaceGoals.clear(by, ctx.space.id) == :ok
    end

    test "a write a member prepared under everyone is refused once it is back on admins",
         ctx do
      policy!(ctx, "everyone")
      member = person!()
      by = {:user, member.id}
      seat!(ctx.space, "user", member.id)
      page = Repo.reload!(ctx.space)
      assert SpaceGoals.can_edit?(by, page)

      policy!(ctx, "admins")
      assert SpaceGoals.set(by, page.id, %{text: @text}) == {:error, :forbidden}
      assert snapshot(ctx.space) == {nil, nil, %{}, nil, 0}
    end

    test "switching back to admins leaves a member's goal running", ctx do
      policy!(ctx, "everyone")
      member = person!()
      seat!(ctx.space, "user", member.id)

      {:ok, goal} =
        SpaceGoals.set(
          {:user, member.id},
          ctx.space.id,
          %{text: @text, leader_agent_id: ctx.leader.id},
          now: @now
        )

      policy!(ctx, "admins")
      assert SpaceGoals.get(ctx.space.id, now: @now) == goal
      assert goal.state == :active
    end

    test "the rules for agents do not depend on the setting", ctx do
      outside = agent!("Outside")
      second = agent!("Second")
      seat!(ctx.space, "agent", second.id)

      for setting <- Policy.values() do
        policy!(ctx, setting)
        assert {:ok, _} = SpaceGoals.set({:agent, ctx.leader.id}, ctx.space.id, %{text: @text})

        assert SpaceGoals.set({:agent, second.id}, ctx.space.id, %{text: "x"}) ==
                 {:error, :not_leader}

        assert SpaceGoals.set({:agent, outside.id}, ctx.space.id, %{text: "x"}) ==
                 {:error, :forbidden}

        assert SpaceGoals.clear({:agent, ctx.leader.id}, ctx.space.id) == :ok
      end
    end

    test "an agent that sets a goal leads it, and may change and clear it", ctx do
      by = {:agent, ctx.leader.id}
      assert SpaceGoals.can_edit?(by, ctx.space)

      assert {:ok, goal} = SpaceGoals.set(by, ctx.space.id, %{text: @text})
      assert goal.leader.agent_id == ctx.leader.id
      assert %{type: "agent", name: "Leader"} = goal.set_by

      assert {:ok, %{priority: 10}} = SpaceGoals.set(by, ctx.space.id, %{priority: 10})
      assert SpaceGoals.clear(by, ctx.space.id) == :ok
    end

    test "an agent that does not lead the goal may not change or clear it", ctx do
      second = agent!("Second")
      seat!(ctx.space, "agent", second.id)
      set!(ctx)
      before = snapshot(ctx.space)
      by = {:agent, second.id}

      refute SpaceGoals.can_edit?(by, ctx.space |> Repo.reload!())
      assert SpaceGoals.set(by, ctx.space.id, %{priority: 10}) == {:error, :not_leader}
      assert SpaceGoals.clear(by, ctx.space.id) == {:error, :not_leader}
      assert snapshot(ctx.space) == before

      # A person hands it over: the roles swap.
      set!(ctx, %{leader_agent_id: second.id})
      assert {:ok, _} = SpaceGoals.set(by, ctx.space.id, %{priority: 10})

      assert SpaceGoals.set({:agent, ctx.leader.id}, ctx.space.id, %{priority: 20}) ==
               {:error, :not_leader}
    end

    test "an agent outside the space may do nothing, on an empty space or a set one", ctx do
      outside = {:agent, agent!("Outside").id}

      refute SpaceGoals.can_edit?(outside, ctx.space)
      assert SpaceGoals.set(outside, ctx.space.id, %{text: "Mine"}) == {:error, :forbidden}
      assert snapshot(ctx.space) == {nil, nil, %{}, nil, 0}

      set!(ctx)
      before = snapshot(ctx.space)
      assert SpaceGoals.set(outside, ctx.space.id, %{text: "Mine"}) == {:error, :forbidden}
      assert SpaceGoals.clear(outside, ctx.space.id) == {:error, :forbidden}
      assert snapshot(ctx.space) == before
    end

    test "a goal whose leader is gone is for people only", ctx do
      second = agent!("Second")
      seat!(ctx.space, "agent", second.id)
      set!(ctx)
      Repo.update!(Ecto.Changeset.change(ctx.leader, status: "archived"))

      for agent <- [second, ctx.leader] do
        assert SpaceGoals.set({:agent, agent.id}, ctx.space.id, %{priority: 10}) ==
                 {:error, :no_usable_leader}
      end

      assert {:ok, _} = SpaceGoals.set(ctx.by, ctx.space.id, %{leader_agent_id: second.id})
    end

    test "an agent may never name a leader, not even itself", ctx do
      for id <- [ctx.leader.id, nil] do
        assert SpaceGoals.set({:agent, ctx.leader.id}, ctx.space.id, %{
                 text: @text,
                 leader_agent_id: id
               }) == {:error, :leader_is_for_people}
      end
    end

    test "an agent that cannot receive check-ins may not set a goal", ctx do
      built_in = agent!("Built in", %{runtime_type: "built_in", runtime_id: nil})
      seat!(ctx.space, "agent", built_in.id)

      assert SpaceGoals.set({:agent, built_in.id}, ctx.space.id, %{text: @text}) ==
               {:error, :leader_cannot_receive}
    end

    test "malformed ids are refused, never raised", ctx do
      assert SpaceGoals.set(ctx.by, "nope", %{text: @text}) == {:error, :forbidden}
      assert SpaceGoals.set(ctx.by, "nope", %{text: @text}, admin: true) == {:error, :not_found}

      for actor <- [{:user, "nope"}, {:agent, "nope"}, nil, {:system, ctx.admin.id}] do
        assert SpaceGoals.set(actor, ctx.space.id, %{text: @text}) == {:error, :forbidden}
        refute SpaceGoals.can_edit?(actor, ctx.space)
      end
    end
  end

  describe "a goal hidden from an admin who is not in the space" do
    setup do
      outside = TenancyFixtures.root_admin!()
      %{outside: outside, from: {:user, outside.id}}
    end

    defp goal_space!(ctx, kind) do
      space = space!(kind)
      seat!(space, "user", ctx.admin.id)
      {:ok, _} = SpaceGoals.set(ctx.by, space.id, %{text: @text})
      Repo.reload!(space)
    end

    test "a DM and a group are hidden, a public channel is not", ctx do
      dm = goal_space!(ctx, "dm")
      group = goal_space!(ctx, "group")
      channel = goal_space!(ctx, "channel")

      assert SpaceGoals.hidden?(ctx.from, dm)
      assert SpaceGoals.hidden?(ctx.from, group)
      refute SpaceGoals.hidden?(ctx.from, channel)

      assert SpaceGoals.hidden_space_ids(ctx.from, [dm, group, channel]) ==
               MapSet.new([dm.id, group.id])

      for space <- [dm, group] do
        goal = SpaceGoals.get(space, viewer: ctx.from)
        assert %{hidden: true, text: nil, priority: 50, set_by: %{}} = goal
        refute inspect(goal) =~ @text
      end

      assert %{hidden: false, text: @text} = SpaceGoals.get(channel, viewer: ctx.from)
    end

    test "nothing is hidden from an admin who is in the DM", ctx do
      dm = goal_space!(ctx, "dm")
      refute SpaceGoals.hidden?(ctx.by, dm)
      assert %{hidden: false, text: @text} = SpaceGoals.get(dm, viewer: ctx.by)
    end

    test "a channel limited to a role the admin does not hold is hidden", ctx do
      channel = goal_space!(ctx, "channel")
      {:ok, _} = Platform.Access.Restrictions.restrict_space(channel, ["guest"])
      assert SpaceGoals.hidden?(ctx.from, channel)

      {:ok, _} = Platform.Access.Restrictions.restrict_space(channel, ["admin"])
      refute SpaceGoals.hidden?(ctx.from, channel)
    end

    test "an agent or nobody outside the space sees no goal at all", ctx do
      channel = goal_space!(ctx, "channel")

      for viewer <- [{:agent, ctx.leader.id}, {:user, "nope"}, {:agent, "nope"}, nil] do
        assert SpaceGoals.hidden?(viewer, channel)
        assert SpaceGoals.get(channel, viewer: viewer).text == nil
      end
    end

    test "the admin entry point may clear it but not set it", ctx do
      for kind <- ["dm", "group"] do
        space = goal_space!(ctx, kind)
        before = snapshot(space)
        refute SpaceGoals.can_edit?(ctx.from, space, admin: true)

        assert SpaceGoals.set(ctx.from, space.id, %{priority: 1}, admin: true) ==
                 {:error, :private_space}

        assert snapshot(space) == before
        # An admin who is in it may, through the same entry point.
        assert {:ok, _} = SpaceGoals.set(ctx.by, space.id, %{priority: 1}, admin: true)

        assert SpaceGoals.clear(ctx.from, space.id, admin: true) == :ok
        assert SpaceGoals.get(space.id) == nil
      end

      channel = goal_space!(ctx, "channel")
      assert {:ok, _} = SpaceGoals.set(ctx.from, channel.id, %{priority: 1}, admin: true)
      refute Chat.participant?(channel.id, ctx.outside.id)
    end
  end

  describe "which spaces" do
    test "channels, groups and DMs only", ctx do
      for {kind, result} <- [
            {"group", :ok},
            {"dm", :ok},
            {"execution", :not_a_goal_space},
            {"system", :not_a_goal_space},
            {"meeting", :not_a_goal_space},
            {"guest_meeting", :not_a_goal_space}
          ] do
        space = space!(kind)
        seat!(space, "user", ctx.admin.id)

        got =
          with {:ok, _} <- SpaceGoals.set(ctx.by, space.id, %{text: @text}), do: :ok

        assert {kind, got} == {kind, if(result == :ok, do: :ok, else: {:error, result})}
      end
    end

    test "not an archived one, nor one scheduled for deletion", ctx do
      set!(ctx)

      for field <- [:archived_at, :deletion_scheduled_at] do
        space = Repo.update!(Ecto.Changeset.change(ctx.space, [{field, @now}]))
        assert SpaceGoals.set(ctx.by, space.id, %{priority: 1}) == {:error, :space_archived}
        assert SpaceGoals.clear(ctx.by, space.id) == {:error, :space_archived}
        assert SpaceGoals.get(space.id).state == {:paused, :space_archived}
        Repo.update!(Ecto.Changeset.change(space, [{field, nil}]))
      end
    end
  end

  describe "the leader" do
    test "must be an active agent in the space that can receive check-ins", ctx do
      paused = agent!("Paused", %{status: "paused"})
      archived = agent!("Archived", %{status: "archived"})
      built_in = agent!("Built in", %{runtime_type: "built_in", runtime_id: nil})
      http = agent!("Http", %{kind: "external"})
      for a <- [paused, archived, built_in, http], do: seat!(ctx.space, "agent", a.id)

      for {id, reason} <- [
            {agent!("Elsewhere").id, :leader_not_in_space},
            {ctx.admin.id, :leader_not_in_space},
            {"nope", :leader_not_in_space},
            {paused.id, :leader_not_active},
            {archived.id, :leader_not_active},
            {built_in.id, :leader_cannot_receive},
            {http.id, :leader_cannot_receive}
          ] do
        assert SpaceGoals.set(ctx.by, ctx.space.id, %{text: @text, leader_agent_id: id}) ==
                 {:error, reason}
      end

      assert SpaceGoals.leader_options(ctx.space) == %{
               locked?: false,
               options: [
                 %{agent_id: built_in.id, name: "Built in", unavailable: :cannot_receive},
                 %{agent_id: http.id, name: "Http", unavailable: :cannot_receive},
                 %{agent_id: ctx.leader.id, name: "Leader", unavailable: nil},
                 %{agent_id: paused.id, name: "Paused", unavailable: :agent_paused}
               ]
             }
    end

    test "a departed leader stays named through an edit that does not touch it", ctx do
      set!(ctx)
      leave!(ctx.space, ctx.leader)

      assert {:ok, goal} =
               SpaceGoals.set(ctx.by, ctx.space.id, %{
                 text: "Edited",
                 leader_agent_id: ctx.leader.id
               })

      assert {goal.leader.name, goal.state} == {"Leader", {:paused, :left}}
    end

    test "a one-agent DM is locked to its agent", ctx do
      dm = space!("dm")
      seat!(dm, "user", ctx.admin.id)
      seat!(dm, "agent", ctx.leader.id)
      other = agent!("Other")
      attrs = %{text: @text}

      assert SpaceGoals.leader_options(dm).locked?

      for id <- [other.id, nil, ""] do
        assert SpaceGoals.set(ctx.by, dm.id, Map.put(attrs, :leader_agent_id, id)) ==
                 {:error, :leader_locked}
      end

      assert snapshot(dm) == {nil, nil, %{}, nil, 0}
      assert {:ok, %{leader: %{agent_id: led_by}}} = SpaceGoals.set(ctx.by, dm.id, attrs)
      assert led_by == ctx.leader.id

      # A second agent in the DM lifts the lock.
      seat!(dm, "agent", other.id)
      refute SpaceGoals.leader_options(dm).locked?
      assert {:ok, _} = SpaceGoals.set(ctx.by, dm.id, %{leader_agent_id: other.id})
    end
  end

  describe "state" do
    test "each reason to pause, and back to active when it is undone", ctx do
      set!(ctx)
      state = fn -> SpaceGoals.state(ctx.space, now: @now) end
      assert state.() == :active

      for {change, reason} <- [
            {%{status: "archived"}, :archived},
            {%{status: "paused"}, :agent_paused},
            {%{runtime_type: "built_in"}, :cannot_receive}
          ] do
        Repo.update!(Ecto.Changeset.change(ctx.leader, change))
        assert state.() == {:paused, reason}
        restore = Map.new(change, fn {key, _} -> {key, Map.get(ctx.leader, key)} end)
        Repo.update!(Ecto.Changeset.change(Repo.reload!(ctx.leader), restore))
        assert state.() == :active
      end

      leave!(ctx.space, ctx.leader)
      assert state.() == {:paused, :left}
      seat!(ctx.space, "agent", ctx.leader.id)
      assert state.() == :active

      Repo.update!(Ecto.Changeset.change(Repo.reload!(ctx.space), leader_agent_id: nil))
      assert state.() == {:paused, :none}
    end

    test "agents switched off in the space pause it as :agents_off", ctx do
      set!(ctx)
      {:ok, _} = Chat.set_agents_awake(ctx.by, ctx.space.id, false)
      assert SpaceGoals.state(ctx.space, now: @now) == {:paused, :agents_off}

      # The leader may still clear it: the switch is about being prodded.
      assert SpaceGoals.can_edit?({:agent, ctx.leader.id}, Repo.reload!(ctx.space))

      {:ok, _} = Chat.set_agents_awake(ctx.by, ctx.space.id, true)
      assert SpaceGoals.state(ctx.space, now: @now) == :active
    end

    test "a silenced leader pauses it as :leader_silenced, another silenced agent does not",
         ctx do
      set!(ctx)
      other = seat!(ctx.space, "agent", agent!("Other").id)
      led = Chat.get_agent_participant(ctx.space.id, ctx.leader.id)

      {:ok, _} = Chat.set_agent_silenced(ctx.by, ctx.space.id, other.id, true)
      assert SpaceGoals.state(ctx.space, now: @now) == :active

      {:ok, _} = Chat.set_agent_silenced(ctx.by, ctx.space.id, led.id, true)
      assert SpaceGoals.state(ctx.space, now: @now) == {:paused, :leader_silenced}

      {:ok, _} = Chat.set_agent_silenced(ctx.by, ctx.space.id, led.id, false)
      assert SpaceGoals.state(ctx.space, now: @now) == :active
    end

    test "quiet after more than 24 hours without an answer", ctx do
      set!(ctx)

      for {hours, seconds, state} <- [{24, 0, :active}, {24, 1, :quiet}] do
        since = @now |> DateTime.add(-hours, :hour) |> DateTime.add(-seconds, :second)
        Repo.update!(Ecto.Changeset.change(row(ctx.space), unanswered_since: since))
        assert SpaceGoals.state(ctx.space, now: @now) == state
      end
    end

    test "off wins over a paused leader, which is still told", ctx do
      set!(ctx, %{mode: :off})
      Repo.update!(Ecto.Changeset.change(ctx.leader, status: "archived"))
      assert %{state: :off, paused_reason: :archived} = SpaceGoals.get(ctx.space.id)
    end

    test "nil without a goal", ctx do
      assert SpaceGoals.state(ctx.space) == nil
      assert SpaceGoals.get(ctx.space) == nil
      assert SpaceGoals.get(nil) == nil
      assert SpaceGoals.get("nope") == nil
    end
  end

  describe "clear" do
    test "removes the text, leader, row, baseline and scope, and keeps the rest", ctx do
      set!(ctx)

      Repo.update!(
        Ecto.Changeset.change(Repo.reload!(ctx.space),
          metadata: %{
            "goal_heartbeat" => %{"beat_at" => "x"},
            "goal_project_id" => Ecto.UUID.generate(),
            "kept" => 1
          }
        )
      )

      seat = Chat.get_agent_participant(ctx.space.id, ctx.leader.id)

      message =
        Repo.insert!(%Chat.Message{
          space_id: ctx.space.id,
          participant_id: seat.id,
          content: "Next: more"
        })

      assert SpaceGoals.clear(ctx.by, ctx.space.id) == :ok
      assert {nil, nil, %{"kept" => 1} = metadata, nil, _} = snapshot(ctx.space)
      assert map_size(metadata) == 1
      assert Repo.reload!(message).deleted_at == nil
      assert SpaceGoals.clear(ctx.by, ctx.space.id) == {:error, :no_goal}
    end

    test "leaves a game's development channel tied to its project", ctx do
      {:ok, project} =
        Platform.Tasks.create_project(%{
          name: "Game #{n()}",
          org_id: TenancyFixtures.acme_org_id(),
          config: %{"development_space_id" => ctx.space.id}
        })

      set!(ctx)

      Repo.update!(
        Ecto.Changeset.change(Repo.reload!(ctx.space),
          metadata: %{"goal_project_id" => project.id}
        )
      )

      assert SpaceGoals.clear(ctx.by, ctx.space.id) == :ok
      assert Repo.reload!(ctx.space).metadata == %{"goal_project_id" => project.id}
    end
  end

  describe "what a write tells" do
    test "one audit row per write and an ids-only broadcast, neither with the text", ctx do
      :ok = SpaceGoals.subscribe()
      id = ctx.space.id

      set!(ctx)
      assert_received {:space_goal_changed, message}
      assert message == %{space_id: id, action: :set}

      set!(ctx, %{text: "A second secret", priority: 90, every_minutes: 60})
      assert_received {:space_goal_changed, %{space_id: ^id, action: :changed}}

      :ok = SpaceGoals.clear(ctx.by, id)
      assert_received {:space_goal_changed, %{space_id: ^id, action: :cleared}}
      refute_received {:space_goal_changed, _}

      assert [set, changed, cleared] = events = audits(ctx.space)

      assert Enum.map(events, & &1.action) ==
               ~w(space_goal_set space_goal_changed space_goal_cleared)

      for e <- events, do: assert({e.actor_type, e.actor_id} == {"user", ctx.admin.id})

      assert set.metadata["before"] == nil
      assert set.metadata["after"]["leader_agent_id"] == ctx.leader.id
      assert %{"every_minutes" => 1440, "priority" => 50} = changed.metadata["before"]
      assert %{"every_minutes" => 60, "priority" => 90} = changed.metadata["after"]
      assert changed.metadata["text_changed"]
      assert cleared.metadata["after"] == nil

      for e <- events do
        refute inspect(e) =~ @text
        refute inspect(e) =~ "secret"
      end
    end

    test "a refusal tells nothing", ctx do
      :ok = SpaceGoals.subscribe()
      {:error, :forbidden} = SpaceGoals.set({:user, user!().id}, ctx.space.id, %{text: @text})
      refute_received {:space_goal_changed, _}
      assert audits(ctx.space) == []
    end
  end

  describe "the rail space" do
    test "the first goal on a channel takes the rail, and an older DM's goal leaves it there",
         ctx do
      dm = space!("dm", %{inserted_at: ~U[2020-01-01 00:00:00.000000Z]})
      older = space!("channel", %{inserted_at: ~U[2020-01-01 00:00:00.000000Z]})
      for s <- [dm, older], do: seat!(s, "user", ctx.admin.id)
      seat!(dm, "agent", ctx.leader.id)

      assert set!(ctx).rail
      assert AgentsGoalHeartbeat.agents_space().id == ctx.space.id

      for s <- [dm, older] do
        assert {:ok, %{rail: false}} = SpaceGoals.set(ctx.by, s.id, %{text: "Older"})
        assert AgentsGoalHeartbeat.agents_space().id == ctx.space.id
      end
    end

    test "a DM never takes it, and a channel takes over from an archived one", ctx do
      dm = space!("dm")
      seat!(dm, "user", ctx.admin.id)
      assert {:ok, %{rail: false}} = SpaceGoals.set(ctx.by, dm.id, %{text: @text})
      assert AgentsGoalHeartbeat.agents_space() == nil

      set!(ctx)
      Repo.update!(Ecto.Changeset.change(Repo.reload!(ctx.space), archived_at: @now))
      assert AgentsGoalHeartbeat.agents_space() == nil

      next = space!("channel")
      seat!(next, "user", ctx.admin.id)
      assert {:ok, %{rail: true}} = SpaceGoals.set(ctx.by, next.id, %{text: @text})
      assert AgentsGoalHeartbeat.agents_space().id == next.id
      refute row(ctx.space).rail
    end
  end

  test "a beat written after the caller read the space is not lost", ctx do
    set!(ctx)
    stale = Repo.reload!(ctx.space)
    beat = %{"beat_at" => DateTime.to_iso8601(@now)}
    {:ok, _} = Chat.update_space(stale, %{metadata: %{"goal_heartbeat" => beat}})

    {:ok, _} = SpaceGoals.set(ctx.by, stale.id, %{text: "New text", project_id: nil})
    saved = Repo.reload!(stale)
    assert {saved.goal, saved.metadata} == {"New text", %{"goal_heartbeat" => beat}}
  end

  defp policy!(ctx, value), do: {:ok, _} = Policy.update(ctx.admin, %{who_can_set: value})

  defp leave!(space, agent) do
    Repo.delete_all(
      from(p in Participant, where: p.space_id == ^space.id and p.participant_id == ^agent.id)
    )
  end
end
