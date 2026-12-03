defmodule Platform.DemoSeedTest do
  @moduledoc """
  `Platform.DemoSeed` (task 01a1934d stage 4): the review install's re-seed.
  The env guard, idempotency (a second run adds 0 rows to any table it
  writes), reuse of an operator's existing channel, the re-seed after an
  account deletion, and leaving an install's own upcoming meeting alone.
  """
  use Platform.DataCase, async: false

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Calendar.Event
  alias Platform.Chat
  alias Platform.Chat.{Message, Participant, Space}
  alias Platform.DemoSeed
  alias Platform.Meetings.Meeting
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  @tables [User, OrgMembership, Agent, Space, Participant, Message, Event, Meeting]

  setup do
    previous = System.get_env("BURROW_DEMO_SEED")

    on_exit(fn ->
      if previous,
        do: System.put_env("BURROW_DEMO_SEED", previous),
        else: System.delete_env("BURROW_DEMO_SEED")
    end)

    :ok
  end

  defp counts, do: Map.new(@tables, &{&1, Repo.aggregate(&1, :count)})

  defp enable!, do: System.put_env("BURROW_DEMO_SEED", "1")

  defp member!(label) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.find_or_create_from_oidc(%{
        sub: "demo-seed-#{label}-#{n}",
        email: "demo-seed-#{label}-#{n}@example.com",
        name: "Reviewer #{n}"
      })

    user
  end

  defp channel(slug) do
    org = Tenancy.get_root_org()
    Repo.one!(from(s in Space, where: s.org_id == ^org.id and s.slug == ^slug))
  end

  defp member_of?(space, user),
    do:
      Repo.exists?(
        from(p in Participant,
          where:
            p.space_id == ^space.id and p.participant_type == "user" and
              p.participant_id == ^user.id
        )
      )

  describe "the env guard" do
    test "without BURROW_DEMO_SEED=1 nothing is written" do
      System.delete_env("BURROW_DEMO_SEED")
      before = counts()

      assert {:error, :not_enabled} = DemoSeed.run()
      assert {:error, :not_enabled} = DemoSeed.release_run()

      System.put_env("BURROW_DEMO_SEED", "true")
      assert {:error, :not_enabled} = DemoSeed.run()

      assert counts() == before
    end
  end

  describe "run/1" do
    test "seeds the org, and a second run adds 0 rows to every table" do
      reviewer = member!("reviewer")
      enable!()
      before = counts()

      assert {:ok, first} = DemoSeed.run()
      assert first.users == 1
      # No agent unless asked for: nothing would answer it on a review install.
      assert first.agents == 0
      assert first.messages == 3
      assert first.events == 3
      assert first.meetings == 1
      assert Accounts.get_user_preferences(reviewer.id)["first_run_goal"] == "skipped"
      after_first = counts()
      assert after_first[Message] == before[Message] + 3
      assert after_first[Agent] == before[Agent]

      for slug <- ["general", "product"] do
        assert member_of?(channel(slug), reviewer)
      end

      assert {:ok, second} = DemoSeed.run()

      assert second == %{
               first
               | users: 0,
                 agents: 0,
                 channels: 0,
                 participants: 0,
                 messages: 0,
                 events: 0,
                 meetings: 0,
                 onboarding_skipped: 0
             }

      assert counts() == after_first
    end

    test "with agent: true, messages come from a second human and from an agent" do
      enable!()
      assert {:ok, %{agents: 1, messages: 5}} = DemoSeed.run(agent: true)
      assert {:ok, %{agents: 0, messages: 0, participants: 0}} = DemoSeed.run(agent: true)

      types =
        Repo.all(
          from(m in Message,
            where: fragment("? \\? 'demo_seed'", m.metadata),
            select: {m.author_participant_type, m.author_user_id, m.author_agent_id}
          )
        )

      assert Enum.any?(types, &match?({"user", id, nil} when is_binary(id), &1))
      assert Enum.any?(types, &match?({"agent", nil, id} when is_binary(id), &1))
    end

    test "re-run after the reviewer deletes their account joins the new user to the content" do
      # Someone else is an admin, so `first` is never the sole admin.
      {:ok, _} = Tenancy.promote_to_admin(member!("admin"))
      first = member!("first")
      enable!()
      {:ok, _} = DemoSeed.run()
      {:ok, _} = Accounts.delete_own_account(first)

      fresh = member!("again")
      refute member_of?(channel("general"), fresh)

      refute Map.has_key?(Accounts.get_user_preferences(fresh.id), "first_run_goal")

      assert {:ok, %{messages: 0, participants: participants, onboarding_skipped: skipped}} =
               DemoSeed.run()

      assert participants == 2
      assert skipped == 1

      # The recreated reviewer lands in chat, not on /start.
      assert Accounts.get_user_preferences(fresh.id)["first_run_goal"] == "skipped"
      refute Platform.Onboarding.FirstRunGoal.pending?(Accounts.get_user(fresh.id))

      # A third run leaves it set and writes nothing.
      assert {:ok, %{onboarding_skipped: 0, participants: 0}} = DemoSeed.run()
      assert Accounts.get_user_preferences(fresh.id)["first_run_goal"] == "skipped"
      assert member_of?(channel("general"), fresh)
      assert member_of?(channel("product"), fresh)
      refute member_of?(channel("general"), %User{id: Ecto.UUID.generate()})
    end

    test "an operator's existing General channel is reused, not duplicated" do
      org = Tenancy.get_root_org()

      {:ok, existing} =
        Chat.create_channel(%{name: "General", slug: "general-ops", org_id: org.id})

      enable!()
      {:ok, result} = DemoSeed.run()
      assert result.channels == 1

      assert Repo.aggregate(
               from(s in Space,
                 where: s.org_id == ^org.id and fragment("lower(?)", s.name) == "general"
               ),
               :count
             ) == 1

      assert Repo.exists?(from(m in Message, where: m.space_id == ^existing.id))
    end

    test "an install that already has an upcoming meeting gets no second one" do
      enable!()
      org = Tenancy.get_root_org()
      {:ok, project} = Platform.Tasks.create_project(%{name: "Ops", org_id: org.id})
      starts = DateTime.add(DateTime.utc_now(), 3600, :second)

      {:ok, _} =
        Platform.Meetings.create_meeting(%{
          project_id: project.id,
          name: "Already scheduled",
          scheduled_start_at: starts,
          scheduled_end_at: DateTime.add(starts, 1800, :second)
        })

      assert {:ok, %{meetings: 0}} = DemoSeed.run()
    end

    test "a member who already answered the goal box keeps their answer" do
      answered = member!("answered")
      {:ok, _} = Accounts.update_user_preference(answered.id, "first_run_goal", "submitted")
      enable!()
      {:ok, _} = DemoSeed.run()
      assert Accounts.get_user_preferences(answered.id)["first_run_goal"] == "submitted"
    end

    test "an install's own weekly events with the same titles are not duplicated" do
      owner = member!("owner")
      now = DateTime.utc_now()

      for title <- ["Weekly planning", "Design review", "Demo day"] do
        starts = DateTime.add(now, 86_400, :second)

        %Event{owner_id: owner.id}
        |> Event.changeset(%{
          title: title,
          starts_at: starts,
          ends_at: DateTime.add(starts, 1800, :second),
          recurrence: "FREQ=WEEKLY"
        })
        |> Repo.insert!()
      end

      enable!()
      before = Repo.aggregate(Event, :count)
      assert {:ok, %{events: 0}} = DemoSeed.run()
      assert Repo.aggregate(Event, :count) == before
    end

    test "without agent: true no agent participant or agent message is seeded" do
      enable!()
      {:ok, _} = DemoSeed.run()

      refute Repo.exists?(
               from(p in Participant,
                 join: a in Agent,
                 on: a.id == p.participant_id,
                 where: p.participant_type == "agent" and a.slug == "burrow-demo-helper"
               )
             )

      refute Repo.exists?(
               from(m in Message,
                 where:
                   fragment("? \\? 'demo_seed'", m.metadata) and
                     m.author_participant_type == "agent"
               )
             )
    end

    test "an unknown org slug is refused" do
      enable!()
      assert {:error, :org_not_found} = DemoSeed.run(org: "no-such-org")
    end
  end
end
