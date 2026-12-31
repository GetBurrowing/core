defmodule Platform.Repo.Migrations.CreateChatSpaceGoalsTest do
  @moduledoc """
  Runs the real `20261231223000_create_chat_space_goals` migration (task
  01a2cdeb-95e6 stage 1) over the states an install can be in: each cadence, a
  custom schedule, switched off, and no assignee, always beside a second space
  with goal text that must get no row.
  """
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Agents.Agent
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Repo
  alias Platform.Responsibilities.Handlers.AgentsGoalHeartbeat
  alias Platform.Responsibilities.Responsibility
  alias Platform.Roles
  alias Platform.Roles.ResponsibilityOverride
  alias Platform.SpaceGoals.Setting

  @version 20_261_231_223_000
  @migration Platform.Repo.Migrations.CreateChatSpaceGoals
  @opts [log: false, log_migrations_sql: false, migration_lock: false]
  @key "agents.goal_heartbeat"

  setup_all do
    [path] =
      Path.wildcard(Path.join(:code.priv_dir(:platform), "repo/migrations/#{@version}_*.exs"))

    unless Code.ensure_loaded?(@migration), do: Code.require_file(path)
    :ok
  end

  setup do
    :ok = Ecto.Migrator.down(Repo, @version, @migration, @opts)
    Repo.delete_all(from(o in ResponsibilityOverride, where: o.responsibility_key == ^@key))
    :ok = Roles.unassign_role("agents_leader")

    leader = agent!("role-leader")
    {:ok, _} = Roles.assign_role("agents_leader", leader.id)

    # The older space is the one the heartbeat picks; the younger one only has
    # text.
    picked = space!(~U[2026-01-01 00:00:00.000000Z], %{goal: "Close the backlog"})
    other = space!(~U[2026-02-01 00:00:00.000000Z], %{goal: "Plan the offsite"})
    space!(~U[2025-01-01 00:00:00.000000Z], %{goal: "Archived", archived_at: DateTime.utc_now()})
    space!(~U[2025-01-01 00:00:00.000000Z], %{goal: ""})

    beat!(%{"expression" => "0 * * * *"})
    %{leader: leader, picked: picked, other: other}
  end

  defp up!, do: :ok = Ecto.Migrator.up(Repo, @version, @migration, @opts)

  defp agent!(name) do
    n = System.unique_integer([:positive])
    Repo.insert!(%Agent{slug: "#{name}-#{n}", name: name, status: "active"})
  end

  defp space!(inserted_at, attrs) do
    n = System.unique_integer([:positive])

    Repo.insert!(
      struct!(
        %Space{
          kind: "channel",
          name: "Goal migration #{n}",
          slug: "goal-migration-#{n}",
          inserted_at: inserted_at
        },
        attrs
      )
    )
  end

  defp beat!(trigger_config, enabled \\ true) do
    [spec] = AgentsGoalHeartbeat.register()
    {:ok, _} = Platform.Responsibilities.upsert_by_key(spec)

    Repo.update_all(from(r in Responsibility, where: r.key == ^@key),
      set: [trigger_config: trigger_config, enabled: enabled]
    )
  end

  # The one row the data step writes, after checking it is the only one.
  defp migrated!(ctx) do
    up!()
    assert [%Setting{} = row] = Repo.all(Setting)
    assert row.space_id == ctx.picked.id
    assert row.rail
    assert row.priority == 50
    assert {row.set_at, row.set_by_type, row.set_by_id} == {nil, nil, nil}
    row
  end

  defp minutes_from_now(at), do: DateTime.diff(at, DateTime.utc_now(), :second) / 60

  for {name, expression, minutes} <- [
        {"hourly", "0 * * * *", 60},
        {"every 4 hours", "0 */4 * * *", 240},
        {"twice daily", "0  0,12 * * *", 720}
      ] do
    test "#{name} becomes every #{minutes} minutes", ctx do
      beat!(%{"expression" => unquote(expression)})
      row = migrated!(ctx)

      assert {row.mode, row.every_minutes, row.at_hour_utc} == {:every, unquote(minutes), nil}
      assert row.last_check_at == nil
      assert_in_delta minutes_from_now(row.next_check_at), unquote(minutes), 1
    end
  end

  test "daily becomes daily at the stored hour, next at its next occurrence", ctx do
    beat!(%{"expression" => "0 16 * * *", "cadence" => "daily", "hour_utc" => 16})
    row = migrated!(ctx)

    assert {row.mode, row.every_minutes, row.at_hour_utc} == {:daily, nil, 16}
    assert {row.next_check_at.hour, row.next_check_at.minute} == {16, 0}
    ahead = minutes_from_now(row.next_check_at)
    assert ahead > -1 and ahead <= 24 * 60
  end

  test "a custom schedule becomes off", ctx do
    for expression <- ["*/5 * * * *", "0 9 * * 1", "0 24 * * *", "0 0 1 * *"] do
      beat!(%{"expression" => expression})
      row = migrated!(ctx)
      assert {expression, row.mode, row.next_check_at} == {expression, :off, nil}
      :ok = Ecto.Migrator.down(Repo, @version, @migration, @opts)
    end

    up!()
  end

  test "a switched-off heartbeat becomes off", ctx do
    beat!(%{"expression" => "0 * * * *"}, false)
    row = migrated!(ctx)
    assert {row.mode, row.next_check_at} == {:off, nil}
  end

  test "no assignee becomes off and leaves the leader column alone", ctx do
    :ok = Roles.unassign_role("agents_leader")
    chosen = agent!("chosen")
    Repo.update!(Ecto.Changeset.change(ctx.picked, leader_agent_id: chosen.id))

    row = migrated!(ctx)
    assert {row.mode, row.next_check_at} == {:off, nil}
    assert Repo.reload!(ctx.picked).leader_agent_id == chosen.id
  end

  test "a second space with goal text gets no row and keeps its text", ctx do
    migrated!(ctx)

    refute Repo.exists?(from(g in Setting, where: g.space_id == ^ctx.other.id))
    other = Repo.reload!(ctx.other)
    assert {other.goal, other.leader_agent_id} == {"Plan the offsite", nil}
    assert Platform.SpaceGoals.get(other).state == :off
  end

  test "a space with a leader is picked before an older one without", ctx do
    chosen = agent!("chosen")
    Repo.update!(Ecto.Changeset.change(ctx.other, leader_agent_id: chosen.id))

    up!()
    assert [%Setting{space_id: space_id}] = Repo.all(Setting)
    assert space_id == ctx.other.id
  end

  test "the assignee becomes the leader, the override before the role, and joins no space",
       ctx do
    participants = Repo.aggregate(Participant, :count)

    migrated!(ctx)
    assert Repo.reload!(ctx.picked).leader_agent_id == ctx.leader.id

    :ok = Ecto.Migrator.down(Repo, @version, @migration, @opts)
    override = agent!("override")

    Repo.insert!(
      ResponsibilityOverride.changeset(%ResponsibilityOverride{}, %{
        responsibility_key: @key,
        agent_id: override.id
      })
    )

    migrated!(ctx)
    assert Repo.reload!(ctx.picked).leader_agent_id == override.id
    assert Repo.aggregate(Participant, :count) == participants
  end

  test "the last beat carries over: the next check-in is counted from it while still ahead",
       ctx do
    recent = DateTime.add(DateTime.utc_now(), -10, :minute)
    stamp!(ctx.picked, %{"measured_at" => DateTime.to_iso8601(recent)})
    row = migrated!(ctx)
    assert row.last_check_at == recent
    assert row.next_check_at == DateTime.add(recent, 60, :minute)

    :ok = Ecto.Migrator.down(Repo, @version, @migration, @opts)
    old = DateTime.add(DateTime.utc_now(), -5, :hour)
    stamp!(ctx.picked, %{"beat_at" => DateTime.to_iso8601(old)})
    row = migrated!(ctx)
    assert row.last_check_at == old
    assert_in_delta minutes_from_now(row.next_check_at), 60, 1

    :ok = Ecto.Migrator.down(Repo, @version, @migration, @opts)
    stamp!(ctx.picked, %{"measured_at" => "yesterday"})
    assert migrated!(ctx).last_check_at == nil
  end

  test "an install without a goal gets no row" do
    Repo.update_all(Space, set: [goal: nil])
    up!()
    assert Repo.all(Setting) == []
  end

  defp stamp!(space, beat) do
    Repo.update_all(from(s in Space, where: s.id == ^space.id),
      set: [metadata: %{"goal_heartbeat" => beat}]
    )
  end
end
