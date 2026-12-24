defmodule Platform.AgentJobs.JobsTest do
  @moduledoc """
  Who may have a timed job, where it reports, and the limits (task 01a2a5fc
  stage 1).
  """
  use Platform.DataCase, async: false

  import Platform.AgentJobFixtures
  import Platform.InsightFixtures, only: [person!: 1]

  alias Platform.Access.Scope
  alias Platform.{AgentJobs, Chat}
  alias Platform.AgentJobs.{Job, Run, Runs}

  @now ~U[2027-01-11 12:00:00.000000Z]

  setup do
    fixture = agent_with_space!()
    Map.put(fixture, :me, {:agent, fixture.agent.id})
  end

  defp create(ctx, attrs),
    do: AgentJobs.create(ctx.me, ctx.agent.id, job_attrs(ctx.space, attrs), now: @now)

  defp code({:error, {code, _text}}), do: code
  defp code(other), do: other

  describe "who may" do
    test "an agent can't read or change another agent's job", ctx do
      job = job!(ctx, %{}, @now)
      other = agent_with_space!()
      them = {:agent, other.agent.id}

      assert code(AgentJobs.list(them, ctx.agent.id)) == :not_found
      assert code(AgentJobs.get(them, job.id)) == :not_found
      assert code(AgentJobs.runs(them, job.id)) == :not_found
      assert code(AgentJobs.update(them, job.id, %{name: "Mine"})) == :not_found
      assert code(AgentJobs.pause(them, job.id)) == :not_found
      assert code(AgentJobs.turn_on(them, job.id)) == :not_found
      assert code(AgentJobs.delete(them, job.id)) == :not_found
      assert code(AgentJobs.create(them, ctx.agent.id, job_attrs(ctx.space))) == :not_found

      assert {:ok, []} = AgentJobs.list(them, other.agent.id)
      assert {:ok, [^job]} = AgentJobs.list(ctx.me, ctx.agent.id)
    end

    test "owner and admin can, another member can't", ctx do
      job = job!(ctx, %{}, @now)

      for scope <- [ctx.scope, Scope.for_user(person!("admin"))] do
        assert {:ok, [_]} = AgentJobs.list(scope, ctx.agent.id)
        assert {:ok, %Job{status: "paused"}} = AgentJobs.pause(scope, job.id)
        assert {:ok, %Job{status: "on"}} = AgentJobs.turn_on(scope, job.id)
        assert {:ok, %Job{name: "Theirs"}} = AgentJobs.update(scope, job.id, %{name: "Theirs"})
      end

      member = Scope.for_user(person!("member"))
      assert code(AgentJobs.list(member, ctx.agent.id)) == :not_found
      assert code(AgentJobs.get(member, job.id)) == :not_found
      assert code(AgentJobs.pause(member, job.id)) == :not_found
      assert code(AgentJobs.delete(member, job.id)) == :not_found
    end

    test "a runtime's own Scope is not a person's, and no actor is nobody", ctx do
      job = job!(ctx, %{}, @now)

      for actor <- [Scope.for_runtime(ctx.runtime), Scope.system(), nil, ctx.owner] do
        assert code(AgentJobs.get(actor, job.id)) == :not_found
      end

      assert code(AgentJobs.get(ctx.me, "not-an-id")) == :not_found
    end
  end

  describe "the space" do
    test "a channel, a DM or a group chat the agent is in", ctx do
      {:ok, dm} = Chat.find_or_create_dm(ctx.owner.id, "agent", ctx.agent.id)
      assert {:ok, %Job{}} = create(ctx, %{})
      assert {:ok, %Job{}} = create(ctx, %{space_id: dm.id})

      {:ok, group} = Chat.create_space(%{kind: "group"})
      assert code(create(ctx, %{space_id: group.id})) == :not_in_space
      join!(group, ctx.agent)
      assert {:ok, %Job{}} = create(ctx, %{space_id: group.id})
    end

    test "a channel the agent is not in is refused", ctx do
      assert code(create(ctx, %{space_id: channel!().id})) == :not_in_space
    end

    test "execution, system and archived spaces are refused", ctx do
      for kind <- ["execution", "system"] do
        space = channel!(%{kind: kind})
        join!(space, ctx.agent)
        assert code(create(ctx, %{space_id: space.id})) == :space_kind
      end

      archived = channel!()
      join!(archived, ctx.agent)
      {:ok, _} = Chat.archive_space(archived)
      assert code(create(ctx, %{space_id: archived.id})) == :space_archived
    end

    test "a space of an org the agent may not reach is refused", ctx do
      mine = Platform.TenancyFixtures.tenant_org_id("initech")
      theirs = Platform.TenancyFixtures.tenant_org_id("globex")
      agent = agent!(%{org_id: mine})
      attrs = fn space -> job_attrs(space) end

      ours = channel!(%{org_id: mine})
      foreign = channel!(%{org_id: theirs})
      for space <- [ours, foreign], do: join!(space, agent)

      assert {:ok, %Job{}} = AgentJobs.create({:agent, agent.id}, agent.id, attrs.(ours))

      assert code(AgentJobs.create({:agent, agent.id}, agent.id, attrs.(foreign))) ==
               :space_not_found

      {:ok, dm} = Chat.find_or_create_dm(ctx.owner.id, "agent", agent.id)
      assert {:ok, %Job{}} = AgentJobs.create({:agent, agent.id}, agent.id, attrs.(dm))
    end
  end

  describe "limits, each named in its refusal" do
    test "a job every 10 minutes is refused", ctx do
      assert {:error, {:too_often, text}} = create(ctx, %{schedule: "*/10 * * * *"})
      assert text =~ "15 minutes"
      # Rare days don't hide it.
      assert code(create(ctx, %{schedule: "0,10 3 1 1 *"})) == :too_often
      assert {:ok, %Job{}} = create(ctx, %{schedule: "*/15 * * * *"})
    end

    test "the 21st job is refused", ctx do
      [first | _] = for _ <- 1..20, do: job!(ctx, %{}, @now)
      {:ok, _} = AgentJobs.pause(ctx.me, first.id)

      assert {:error, {:too_many_jobs, text}} = create(ctx, %{})
      assert text =~ "20"

      :ok = AgentJobs.delete(ctx.me, first.id)
      assert {:ok, %Job{}} = create(ctx, %{})
    end

    test "97 runs a day over two jobs are refused", ctx do
      every_quarter = job!(ctx, %{schedule: "*/15 * * * *"}, @now)

      assert {:error, {:too_many_runs, text}} = create(ctx, %{schedule: "5 2 * * *"})
      assert text =~ "96"

      # A paused job doesn't count, until it is turned on again.
      {:ok, _} = AgentJobs.pause(ctx.me, every_quarter.id, now: @now)
      assert {:ok, daily} = create(ctx, %{schedule: "5 2 * * *"})
      assert code(AgentJobs.turn_on(ctx.me, every_quarter.id, now: @now)) == :too_many_runs

      assert code(AgentJobs.update(ctx.me, daily.id, %{schedule: "*/15 * * * *"}, now: @now)) !=
               :too_many_runs
    end

    test "an unknown zone is refused", ctx do
      assert {:error, {:unknown_time_zone, text}} = create(ctx, %{time_zone: "Mars/Olympus"})
      assert text =~ "Mars/Olympus"

      job = job!(ctx, %{}, @now)

      assert code(AgentJobs.update(ctx.me, job.id, %{time_zone: "Mars/Olympus"})) ==
               :unknown_time_zone
    end

    test "a bad schedule and one that never comes are refused", ctx do
      assert code(create(ctx, %{schedule: "every day"})) == :bad_schedule
      assert code(create(ctx, %{schedule: "0 0 30 2 *"})) == :never_due
    end

    test "both windows are 5 to 720 minutes", ctx do
      for field <- [:start_within_min, :finish_within_min] do
        for minutes <- [4, 721] do
          assert {:error, {:invalid, text}} = create(ctx, %{field => minutes})
          assert text =~ "#{field} must be between 5 and 720 minutes"
        end

        assert {:ok, %Job{}} = create(ctx, %{field => 5})
        assert {:ok, %Job{}} = create(ctx, %{field => 720})
      end
    end

    test "the check can't be blank, and what is expected has a kind and a number", ctx do
      assert {:error, {:invalid, text}} = create(ctx, %{check_text: "  "})
      assert text =~ "check_text"

      assert {:ok, job} = create(ctx, %{})
      assert %{expects: %{"kind" => "report", "min" => 1}} = job
      assert %{start_within_min: 30, finish_within_min: 60, status: "on"} = job

      assert {:ok, %{expects: %{"kind" => "file", "min" => 2}}} =
               create(ctx, %{expects: %{kind: "file", min: 2}})

      for expects <- [%{kind: "email"}, %{kind: "file", min: 0}, %{kind: "report", min: 2}] do
        assert code(create(ctx, %{expects: expects})) == :invalid
      end
    end

    test "two jobs of one agent can't share a name, whatever the case", ctx do
      job!(ctx, %{name: "Nightly"}, @now)
      assert {:error, {:invalid, text}} = create(ctx, %{name: " nightly "})
      assert text =~ "already used"

      other = agent_with_space!()
      assert %Job{} = job!(other, %{name: "Nightly"}, @now)
    end
  end

  describe "the next time" do
    test "a changed schedule or zone counts from now; other changes leave it", ctx do
      job = job!(ctx, %{schedule: "0 2 * * *"}, @now)
      assert job.next_due_at == ~U[2027-01-12 02:00:00.000000Z]

      later = ~U[2027-01-20 12:00:00.000000Z]
      {:ok, same} = AgentJobs.update(ctx.me, job.id, %{name: "Renamed"}, now: later)
      assert same.next_due_at == job.next_due_at

      {:ok, moved} = AgentJobs.update(ctx.me, job.id, %{schedule: "0 3 * * *"}, now: later)
      assert moved.next_due_at == ~U[2027-01-21 03:00:00.000000Z]

      {:ok, zoned} =
        AgentJobs.update(ctx.me, job.id, %{time_zone: "Australia/Sydney"}, now: later)

      assert zoned.next_due_at == ~U[2027-01-20 16:00:00.000000Z]
      assert Repo.aggregate(Run, :count) == 0
    end

    test "turning on counts from now; nothing in between is made up", ctx do
      job = job!(ctx, %{}, @now)

      assert {:ok, %{next_due_at: nil, paused_reason: "requested", paused_at: @now}} =
               AgentJobs.pause(ctx.me, job.id, now: @now)

      # A paused job keeps no next time when its schedule changes.
      assert {:ok, %{next_due_at: nil}} =
               AgentJobs.update(ctx.me, job.id, %{schedule: "0 4 * * *"}, now: @now)

      later = ~U[2027-01-20 12:00:00.000000Z]
      assert Runs.due_job_ids(later, 100) == []

      assert {:ok, %{next_due_at: ~U[2027-01-21 04:00:00.000000Z], paused_reason: nil}} =
               AgentJobs.turn_on(ctx.me, job.id, now: later)

      assert Repo.aggregate(Run, :count) == 0
    end
  end

  test "a job that moves to another space takes its open run along", ctx do
    job = job!(ctx, %{}, @now)
    {:ok, run} = Runs.claim(job.id, job.next_due_at)
    other = channel!()
    join!(other, ctx.agent)

    assert {:ok, %Job{}} = AgentJobs.update(ctx.me, job.id, %{space_id: other.id})
    assert Repo.reload!(run).space_id == other.id
  end

  describe "the job belongs to the agent" do
    test "a changed runtime keeps the job and its next time", ctx do
      job = job!(ctx, %{}, @now)

      Repo.update_all(Platform.Agents.Agent, set: [runtime_id: nil])
      Repo.delete!(ctx.runtime)
      Platform.RuntimeProfileFixtures.runtime!(ctx.owner.id, ["space"], %{agent_id: ctx.agent.id})

      assert {:ok, ^job} = AgentJobs.get(ctx.me, job.id)
      assert {:ok, %Run{status: "due"}} = Runs.claim(job.id, job.next_due_at)
    end

    test "deleting the agent deletes its jobs", ctx do
      job = job!(ctx, %{}, @now)
      {:ok, _run} = Runs.claim(job.id, job.next_due_at)
      kept = job!(agent_with_space!(), %{}, @now)

      Repo.delete!(ctx.agent)

      assert Repo.all(from(j in Job, select: j.id)) == [kept.id]
      assert Repo.aggregate(Run, :count) == 0
    end

    test "deleting the space keeps the job, without a space", ctx do
      job = job!(ctx, %{}, @now)
      Repo.delete_all(from(s in Platform.Chat.Space, where: s.id == ^ctx.space.id))
      assert {:ok, %Job{space_id: nil, status: "on"}} = AgentJobs.get(ctx.me, job.id)
    end
  end
end
