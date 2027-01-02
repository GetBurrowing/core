defmodule Platform.Repo.Migrations.CreateChatSpaceGoals do
  @moduledoc """
  Task 01a2cdeb-95e6 stage 1: `chat_space_goals`, the settings of a space's
  goal (`Platform.SpaceGoals`): cadence, priority, who set it, and the
  check-in clock. One row per space. The goal text and its leader stay on
  `chat_spaces` (`goal`, `leader_agent_id`): the previous release reads them
  there, and a second copy could disagree.

  The data step carries over the ONE goal that is prodded today. It picks the
  space the heartbeat picks (a leader first, then the oldest) and translates
  the install-wide cadence of `agents.goal_heartbeat`:

    * hourly, every 4 hours, twice a day: every 60, 240, 720 minutes;
    * daily: once a day at the stored UTC hour;
    * switched off, no assignee, no row, or a custom schedule: off. A custom
      schedule can be rarer than any stop, so off is the only value that can
      never prod more often than before.

  The heartbeat's assignee (the override first, then the `agents_leader`
  role) becomes the space's leader when there is one; otherwise the column is
  left alone. No participant is added.

  Every OTHER space that already has goal text gets no row. A goal without a
  row reads as off, so old text does not start check-ins on release.

  Plain SQL throughout: no application module is called.
  """
  use Ecto.Migration

  # old-code-compatible: one new table no earlier release reads or writes, whose constraints cover only its own rows; the data step writes one existing nullable column the earlier release already reads.

  def up do
    create table(:chat_space_goals, primary_key: false) do
      add(:id, :binary_id, primary_key: true, default: fragment("gen_random_uuid()"))

      add(:space_id, references(:chat_spaces, type: :binary_id, on_delete: :delete_all),
        null: false
      )

      add(:mode, :string, null: false)
      add(:every_minutes, :integer)
      add(:at_hour_utc, :integer)
      add(:priority, :integer, null: false, default: 50)
      add(:rail, :boolean, null: false, default: false)

      # A user or an agent, so no foreign key.
      add(:set_by_type, :string)
      add(:set_by_id, :binary_id)
      add(:set_at, :utc_datetime_usec)
      add(:changed_by_type, :string)
      add(:changed_by_id, :binary_id)
      add(:changed_at, :utc_datetime_usec)

      add(:next_check_at, :utc_datetime_usec)
      add(:last_check_at, :utc_datetime_usec)
      add(:answered_at, :utc_datetime_usec)
      add(:unanswered_since, :utc_datetime_usec)
      add(:passed_over_since, :utc_datetime_usec)

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:chat_space_goals, [:space_id]))

    create(
      unique_index(:chat_space_goals, [:rail],
        where: "rail",
        name: :chat_space_goals_one_rail_index
      )
    )

    create(index(:chat_space_goals, [:next_check_at]))

    create(
      constraint(:chat_space_goals, :chat_space_goals_cadence_valid,
        check:
          "(mode = 'every' AND every_minutes IS NOT NULL) OR " <>
            "(mode = 'daily' AND at_hour_utc IS NOT NULL) OR mode = 'off'"
      )
    )

    create(
      constraint(:chat_space_goals, :chat_space_goals_every_minutes_valid,
        check: "every_minutes BETWEEN 1 AND 2880"
      )
    )

    create(
      constraint(:chat_space_goals, :chat_space_goals_at_hour_utc_valid,
        check: "at_hour_utc BETWEEN 0 AND 23"
      )
    )

    create(
      constraint(:chat_space_goals, :chat_space_goals_priority_valid,
        check: "priority BETWEEN 1 AND 100"
      )
    )

    create(
      constraint(:chat_space_goals, :chat_space_goals_actors_valid,
        check: "set_by_type IN ('user', 'agent') AND changed_by_type IN ('user', 'agent')"
      )
    )

    execute("""
    WITH clock AS (
      SELECT now() AT TIME ZONE 'UTC' AS at
    ),
    picked AS (
      SELECT id,
             coalesce(
               metadata->'goal_heartbeat'->>'measured_at',
               metadata->'goal_heartbeat'->>'beat_at'
             ) AS stamp
      FROM chat_spaces
      WHERE goal IS NOT NULL AND goal <> '' AND archived_at IS NULL
      ORDER BY (leader_agent_id IS NOT NULL) DESC, inserted_at ASC, id ASC
      LIMIT 1
    ),
    beat AS (
      SELECT picked.id AS space_id,
             CASE
               WHEN picked.stamp ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}'
               THEN picked.stamp::timestamptz AT TIME ZONE 'UTC'
             END AS last_at,
             (SELECT btrim(regexp_replace(r.trigger_config->>'expression', '[[:space:]]+', ' ', 'g'))
                FROM responsibilities r
               WHERE r.key = 'agents.goal_heartbeat'
                 AND r.enabled
                 AND (
                   EXISTS (SELECT 1 FROM responsibility_overrides o
                            WHERE o.responsibility_key = 'agents.goal_heartbeat')
                   OR EXISTS (SELECT 1 FROM role_assignments a
                               WHERE a.role_key = 'agents_leader')
                 )
             ) AS expression
      FROM picked
    ),
    cadence AS (
      SELECT space_id,
             last_at,
             CASE expression
               WHEN '0 * * * *' THEN 60
               WHEN '0 */4 * * *' THEN 240
               WHEN '0 0,12 * * *' THEN 720
             END AS minutes,
             substring(expression from '^0 ([0-9]{1,2}) [*] [*] [*]$')::integer AS hour
      FROM beat
    ),
    setting AS (
      SELECT space_id,
             last_at,
             minutes,
             CASE WHEN hour BETWEEN 0 AND 23 THEN hour END AS hour,
             CASE
               WHEN minutes IS NOT NULL THEN 'every'
               WHEN hour BETWEEN 0 AND 23 THEN 'daily'
               ELSE 'off'
             END AS mode
      FROM cadence
    )
    INSERT INTO chat_space_goals
      (space_id, mode, every_minutes, at_hour_utc, priority, rail,
       last_check_at, next_check_at, inserted_at, updated_at)
    SELECT s.space_id,
           s.mode,
           s.minutes,
           s.hour,
           50,
           true,
           s.last_at,
           CASE s.mode
             WHEN 'every' THEN
               CASE
                 WHEN s.last_at + make_interval(mins => s.minutes) > clock.at
                 THEN s.last_at + make_interval(mins => s.minutes)
                 ELSE clock.at + make_interval(mins => s.minutes)
               END
             WHEN 'daily' THEN
               CASE
                 WHEN date_trunc('day', clock.at) + make_interval(hours => s.hour) > clock.at
                 THEN date_trunc('day', clock.at) + make_interval(hours => s.hour)
                 ELSE date_trunc('day', clock.at) + make_interval(days => 1, hours => s.hour)
               END
           END,
           clock.at,
           clock.at
    FROM setting s CROSS JOIN clock
    """)

    execute("""
    WITH assignee AS (
      SELECT coalesce(
        (SELECT agent_id FROM responsibility_overrides
          WHERE responsibility_key = 'agents.goal_heartbeat'),
        (SELECT agent_id FROM role_assignments WHERE role_key = 'agents_leader')
      ) AS agent_id
    )
    UPDATE chat_spaces
       SET leader_agent_id = assignee.agent_id
      FROM assignee, chat_space_goals g
     WHERE g.rail
       AND chat_spaces.id = g.space_id
       AND assignee.agent_id IS NOT NULL
    """)
  end

  def down do
    drop(table(:chat_space_goals))
  end
end
