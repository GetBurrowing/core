defmodule Platform.Repo.Migrations.CreateMeetingCohostProfiles do
  @moduledoc """
  Task 01a22de1 stage 2: the install's meeting cohost profile, as data.

  Before this the persona was a JSON file compiled into
  `Platform.Meetings.CohostProfile`, so every install shipped one show's
  persona and offered its cohost button. Core is the open-source
  distribution; an install's own persona is install data. This table holds
  it, an admin sets it, and with no row the meeting offers no cohost at all.

  ## Singleton enforced by the DATABASE

  Mirrors `20260910120000_create_install_branding.exs`: `singleton` is a
  boolean pinned to `true` by a CHECK constraint and covered by a unique
  index, so the table holds at most one row.

  Supporting more than one profile later needs a new migration that drops
  the singleton CHECK and unique index and adds an ordering column. That is
  deliberately not built now: the design direction is one profile.

  ## Seeds nothing

  A fresh install has no profile and so no cohost button. An operator who
  wants one either sets it in the admin panel or points
  `COHOST_PROFILE_IMPORT_PATH` at a JSON file before boot (see
  `Platform.Meetings.CohostProfiles.import_from_env/0`).
  """

  use Ecto.Migration

  # old-code-compatible: a new table; the previous release never reads or writes meeting_cohost_profiles

  def change do
    create table(:meeting_cohost_profiles, primary_key: false) do
      add(:id, :binary_id, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:singleton, :boolean, null: false, default: true)
      add(:name, :string, null: false)
      add(:persona, :text, null: false)
      add(:briefing, :text, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(
      constraint(:meeting_cohost_profiles, :meeting_cohost_profiles_singleton_true,
        check: "singleton"
      )
    )

    create(unique_index(:meeting_cohost_profiles, [:singleton]))
  end
end
