defmodule Platform.DemoSeed do
  @moduledoc """
  Demo content for an App Store review install (task 01a1934d stage 4).

  An App Store reviewer may delete their account during a review (guideline
  5.1.1(v), stage 2). Their next sign-in creates a new, empty user, so the
  install needs a way to give them something to look at again. This seeds,
  into one org (the root org unless `:org` names another by slug):

    * a demo teammate (a second human user);
    * two channels, General and Product, with messages from the teammate, so
      Report and Block have a target;
    * with `agent: true` only (default false), a demo agent in both channels
      with two messages. Off by default because an install with no agent
      runtime would leave a reviewer's reply to it unanswered, which reads as
      a broken app; the agent's lines never ask a question;
    * one upcoming meeting, only when the org has no upcoming meeting at all
      (an install that already keeps one scheduled is left alone);
    * three weekly calendar events in General, visible to its members:
      Weekly planning, Design review and Demo day. An event with the same
      title and a weekly rule anywhere in the org (in one of its channels or
      projects, or owned by one of its members) counts as already there.

  Every active human member of the org is joined to both channels, which is
  what makes a re-run after an account deletion useful: the new user lands in
  channels that already have content. Each member who has never answered the
  first-run goal box is marked as having skipped it
  (`Platform.Onboarding.FirstRunGoal.skip/1`), so they land in chat, not on
  /start.

  ## Idempotent

  Everything is found before it is made. Channels are matched by slug or by
  name (case-insensitive) within the org, so a General that an operator
  already created is reused, not duplicated. Seeded messages carry
  `metadata["demo_seed"]` and events are matched by title and weekly rule
  across the org. A second run inserts nothing.

  ## Refuses to run unless `BURROW_DEMO_SEED=1`

  Without it, `run/1` and `release_run/1` return `{:error, :not_enabled}` and
  write nothing. The variable is read in the process that runs the seed.

  ## Running it on a release

  It writes through schema changesets only (no chat broadcasts, routers or
  agent dispatch), so it runs from a one-off `eval`, beside the live node:

      BURROW_DEMO_SEED=1 bin/platform eval 'Platform.DemoSeed.release_run()'
      BURROW_DEMO_SEED=1 bin/platform eval 'Platform.DemoSeed.release_run(org: "<org slug>")'

  The one exception is the meeting, which goes through
  `Platform.Meetings.create_meeting/1` (it owns the meeting's backing space);
  `release_run/1` starts `Platform.PubSub` for its broadcasts.
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Calendar.Event
  alias Platform.Chat.{Message, Participant, Space}
  alias Platform.Meetings.Meeting
  alias Platform.Onboarding.FirstRunGoal
  alias Platform.Repo
  alias Platform.Tasks.Project
  alias Platform.Tenancy
  alias Platform.Tenancy.{Org, OrgMembership}

  @env "BURROW_DEMO_SEED"

  @teammate %{
    oidc_sub: "burrow-demo-seed-teammate",
    email: "teammate@demo.invalid",
    name: "Demo Teammate"
  }
  @agent %{slug: "burrow-demo-helper", name: "Helper"}

  @channels [
    %{slug: "general", name: "General"},
    %{slug: "product", name: "Product"}
  ]

  # {channel slug, seed key, author (:teammate | :agent), text}
  @messages [
    {"general", "general-1", :teammate, "Morning! Standup notes are pinned in Product."},
    {"general", "general-2", :agent,
     "Yesterday's build passed every check. Release notes are ready for review."},
    {"general", "general-3", :teammate, "Thanks. I'll read them before the walkthrough."},
    {"product", "product-1", :teammate, "Draft of the onboarding flow is up. Feedback welcome."},
    {"product", "product-2", :agent,
     "I summarised the three open questions from last week's feedback."}
  ]

  # {title, weekday (1 = Monday), hour UTC, minutes}
  @events [
    {"Weekly planning", 1, 15, 0},
    {"Design review", 3, 17, 0},
    {"Demo day", 5, 16, 0}
  ]

  @doc """
  Seed the org. Options: `:org` (an org slug; default the root org),
  `:agent` (seed the demo agent and its messages; default `false`) and
  `:now` (a `DateTime`, for tests). Returns `{:ok, summary}` where `summary`
  counts what this run inserted, `{:error, :not_enabled}` without the env
  guard, or `{:error, :org_not_found}`.
  """
  @spec run(keyword()) :: {:ok, map()} | {:error, :not_enabled | :org_not_found | term()}
  def run(opts \\ []) do
    with :ok <- enabled(),
         %Org{} = org <- org(Keyword.get(opts, :org)) || {:error, :org_not_found} do
      now = Keyword.get(opts, :now, DateTime.utc_now())
      agent? = Keyword.get(opts, :agent, false) == true

      Repo.transaction(fn ->
        {teammate, n_users} = ensure_teammate(org)
        {agent, n_agents} = if agent?, do: ensure_agent(), else: {nil, 0}
        {channels, n_channels} = ensure_channels(org)
        members = [teammate.id | active_member_ids(org)] |> Enum.uniq()

        participants =
          for {_slug, space} <- channels do
            ensure_participants(space, members, agent)
          end

        n_messages = ensure_messages(channels, participants, agent)
        n_events = ensure_events(org, channels["general"], teammate, now)
        n_meetings = ensure_meeting(org, teammate, now)
        n_onboarding = skip_first_run(members)

        %{
          org: org.slug,
          users: n_users,
          agents: n_agents,
          channels: n_channels,
          participants: participants |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
          messages: n_messages,
          events: n_events,
          meetings: n_meetings,
          onboarding_skipped: n_onboarding
        }
      end)
    end
  end

  @doc """
  `run/1` from `bin/platform eval`: loads the app, starts the repo and
  `Platform.PubSub` (nothing else), runs the seed and prints the summary.
  """
  @spec release_run(keyword()) :: {:ok, map()} | {:error, term()}
  def release_run(opts \\ []) do
    with :ok <- enabled() do
      Application.load(:platform)
      {:ok, _} = Application.ensure_all_started(:ecto_sql)
      {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)

      {:ok, result, _apps} =
        Ecto.Migrator.with_repo(Repo, fn _repo ->
          ensure_pubsub()
          run(opts)
        end)

      IO.puts("demo seed: #{inspect(result)}")
      result
    end
  end

  @doc "Whether `BURROW_DEMO_SEED=1` is set in this process."
  @spec enabled() :: :ok | {:error, :not_enabled}
  def enabled do
    if System.get_env(@env) == "1", do: :ok, else: {:error, :not_enabled}
  end

  # ── Steps ────────────────────────────────────────────────────────────────

  defp org(nil), do: Tenancy.get_root_org()
  defp org(slug) when is_binary(slug), do: Tenancy.get_org_by_slug(slug)

  defp ensure_pubsub do
    if is_nil(Process.whereis(Platform.PubSub)) do
      {:ok, _} = Phoenix.PubSub.Supervisor.start_link(name: Platform.PubSub)
    end

    :ok
  end

  defp ensure_teammate(%Org{} = org) do
    {user, n} =
      case Repo.one(from(u in User, where: u.oidc_sub == ^@teammate.oidc_sub)) do
        %User{} = user ->
          {user, 0}

        nil ->
          user = %User{} |> User.changeset(@teammate) |> Repo.insert!()
          {user, 1}
      end

    member? =
      Repo.exists?(from(m in OrgMembership, where: m.org_id == ^org.id and m.user_id == ^user.id))

    unless member? do
      %OrgMembership{}
      |> OrgMembership.changeset(%{user_id: user.id, org_id: org.id, role: "member"})
      |> Repo.insert!()
    end

    {user, n}
  end

  defp ensure_agent do
    case Repo.one(from(a in Agent, where: a.slug == ^@agent.slug)) do
      %Agent{} = agent -> {agent, 0}
      nil -> {Repo.insert!(%Agent{slug: @agent.slug, name: @agent.name, status: "active"}), 1}
    end
  end

  defp ensure_channels(%Org{} = org) do
    Enum.map_reduce(@channels, 0, fn %{slug: slug, name: name}, n ->
      existing =
        Repo.one(
          from(s in Space,
            where:
              s.org_id == ^org.id and s.kind == "channel" and is_nil(s.archived_at) and
                (s.slug == ^slug or fragment("lower(?)", s.name) == ^String.downcase(name)),
            order_by: [asc: s.inserted_at],
            limit: 1
          )
        )

      case existing do
        %Space{} = space ->
          {{slug, space}, n}

        nil ->
          space =
            %Space{}
            |> Space.changeset(%{kind: "channel", name: name, slug: slug, org_id: org.id})
            |> Repo.insert!()

          {{slug, space}, n + 1}
      end
    end)
    |> then(fn {pairs, n} -> {Map.new(pairs), n} end)
  end

  # Active human members of the org: not archived, not self-deleted.
  defp active_member_ids(%Org{} = org) do
    Repo.all(
      from(m in OrgMembership,
        join: u in User,
        on: u.id == m.user_id,
        where: m.org_id == ^org.id and is_nil(u.archived_at) and is_nil(u.deleted_at),
        select: u.id
      )
    )
  end

  # Returns {{space_id, participants_by_key}, inserted_count} for one space,
  # where the map is keyed by {"user", id} / {"agent", id}.
  defp ensure_participants(%Space{} = space, user_ids, agent) do
    existing =
      Repo.all(from(p in Participant, where: p.space_id == ^space.id))
      |> Map.new(&{{&1.participant_type, &1.participant_id}, &1})

    names =
      Map.new(Repo.all(from(u in User, where: u.id in ^user_ids, select: {u.id, u.name})))

    users = Enum.map(user_ids, &{"user", &1, names[&1]})
    wanted = if agent, do: [{"agent", agent.id, agent.name} | users], else: users

    Enum.reduce(wanted, {existing, 0}, fn {type, id, name}, {acc, n} ->
      if Map.has_key?(acc, {type, id}) do
        {acc, n}
      else
        participant =
          %Participant{}
          |> Participant.changeset(%{
            space_id: space.id,
            participant_type: type,
            participant_id: id,
            display_name: name,
            joined_at: DateTime.utc_now()
          })
          |> Repo.insert!()

        {Map.put(acc, {type, id}, participant), n + 1}
      end
    end)
    |> then(fn {map, n} -> {{space.id, map}, n} end)
  end

  defp ensure_messages(channels, participants, agent) do
    by_space = Map.new(participants, fn {{space_id, map}, _n} -> {space_id, map} end)

    teammate_id =
      Repo.one!(from(u in User, where: u.oidc_sub == ^@teammate.oidc_sub, select: u.id))

    messages = if agent, do: @messages, else: Enum.reject(@messages, &(elem(&1, 2) == :agent))

    Enum.count(messages, fn {slug, key, author, text} ->
      space = Map.fetch!(channels, slug)

      seeded? =
        Repo.exists?(
          from(m in Message,
            where: m.space_id == ^space.id and fragment("?->>'demo_seed' = ?", m.metadata, ^key)
          )
        )

      if seeded? do
        false
      else
        {type, id} = if author == :agent, do: {"agent", agent.id}, else: {"user", teammate_id}
        p = by_space |> Map.fetch!(space.id) |> Map.fetch!({type, id})

        %Message{}
        |> Message.changeset(%{
          space_id: space.id,
          participant_id: p.id,
          content_type: "text",
          content: text,
          metadata: %{"demo_seed" => key},
          author_display_name: p.display_name,
          author_participant_type: p.participant_type,
          author_user_id: if(type == "user", do: id),
          author_agent_id: if(type == "agent", do: id)
        })
        |> Repo.insert!()

        true
      end
    end)
  end

  defp ensure_events(%Org{} = org, %Space{} = general, %User{} = owner, now) do
    org_spaces = from(s in Space, where: s.org_id == ^org.id, select: s.id)
    org_projects = from(p in Project, where: p.org_id == ^org.id, select: p.id)
    org_members = from(m in OrgMembership, where: m.org_id == ^org.id, select: m.user_id)

    Enum.count(@events, fn {title, weekday, hour, minute} ->
      seeded? =
        Repo.exists?(
          from(e in Event,
            where:
              fragment("lower(?)", e.title) == ^String.downcase(title) and
                is_nil(e.cancelled_at) and like(e.recurrence, "FREQ=WEEKLY%") and
                (e.space_id in subquery(org_spaces) or e.project_id in subquery(org_projects) or
                   e.owner_id in subquery(org_members))
          )
        )

      if seeded? do
        false
      else
        starts_at = next_weekday_at(now, weekday, hour, minute)

        %Event{owner_id: owner.id}
        |> Event.changeset(%{
          title: title,
          starts_at: starts_at,
          ends_at: DateTime.add(starts_at, 30 * 60, :second),
          space_id: general.id,
          recurrence: "FREQ=WEEKLY"
        })
        |> Repo.insert!()

        true
      end
    end)
  end

  # Members who have never answered the first-run goal box get the same
  # "skipped" the box's own Skip button writes (FirstRunGoal.skip/1), so a
  # reviewer whose account was deleted and recreated lands in chat, not on
  # /start. A member with any value already (submitted, skipped, owner) is
  # left alone.
  defp skip_first_run(user_ids) do
    key = FirstRunGoal.pref_key()

    Enum.count(user_ids, fn id ->
      if Map.has_key?(Platform.Accounts.get_user_preferences(id), key) do
        false
      else
        FirstRunGoal.skip(%{id: id}) == :ok or
          Repo.rollback({:first_run_goal, id})
      end
    end)
  end

  # One upcoming meeting, only when the org has none.
  defp ensure_meeting(%Org{} = org, %User{} = organizer, now) do
    upcoming? =
      Repo.exists?(
        from(m in Meeting,
          join: p in Project,
          on: p.id == m.project_id,
          where:
            p.org_id == ^org.id and m.scheduled_start_at > ^now and is_nil(m.cancelled_at) and
              is_nil(m.deleted_at)
        )
      )

    if upcoming? do
      0
    else
      project = ensure_project(org)
      starts_at = next_weekday_at(DateTime.add(now, 86_400, :second), 2, 16, 0)

      case Platform.Meetings.create_meeting(%{
             project_id: project.id,
             name: "Product walkthrough",
             scheduled_start_at: starts_at,
             scheduled_end_at: DateTime.add(starts_at, 30 * 60, :second),
             created_by_user_id: organizer.id
           }) do
        {:ok, _meeting} -> 1
        {:error, reason} -> Repo.rollback({:meeting, reason})
      end
    end
  end

  defp ensure_project(%Org{} = org) do
    existing =
      Repo.one(
        from(p in Project,
          where: p.org_id == ^org.id and is_nil(p.archived_at),
          order_by: [asc: p.inserted_at],
          limit: 1
        )
      )

    existing ||
      %Project{}
      |> Project.changeset(%{name: "Demo", slug: "demo-#{org.slug}", org_id: org.id})
      |> Repo.insert!()
  end

  # The next `weekday` (1 = Monday) strictly after `now`'s date, at hour:minute UTC.
  defp next_weekday_at(now, weekday, hour, minute) do
    today = DateTime.to_date(now)
    ahead = rem(weekday - Date.day_of_week(today) + 7, 7)
    ahead = if ahead == 0, do: 7, else: ahead
    date = Date.add(today, ahead)
    DateTime.new!(date, Time.new!(hour, minute, 0), "Etc/UTC")
  end
end
