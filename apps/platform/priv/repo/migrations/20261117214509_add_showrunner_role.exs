defmodule Platform.Repo.Migrations.AddShowrunnerRole do
  @moduledoc """
  Admit the `showrunner` role key to `roles_key_check` (task
  `01a1eaf6-604e-7000-a018-3163ad6909b1` stage 3). Modelled on
  `20261009060918_add_janitor_role.exs`.

  This file used to seed the role, its bundle and three `showrunner.*.v1`
  prompt templates from core's descriptors. Task 01a22de1 stage 5 moved the
  showrunner out of core and deleted those descriptors, so on a fresh
  install the seeding would raise. It now only widens the CHECK, which is
  left unchanged so every install replays the same DDL;
  `20261201021000_drop_roles_key_check.exs` drops the CHECK afterwards. An
  install that ran the original version keeps its rows; see
  `20261201022000_remove_unconfigured_showrunner.exs`.

  `down/0` deletes the three template rows and the `showrunner` role (the FK
  cascade clears its bundle and assignment rows), then restores the ten-key
  CHECK.
  """

  use Ecto.Migration

  # old-code-compatible: only widens roles_key_check (adds 'showrunner'); every key the previous release writes still passes, and it reads roles.key as a plain string

  @slugs [
    "showrunner.weekly_pitch.v1",
    "showrunner.research_brief.v1",
    "showrunner.run_sheet.v1"
  ]

  @roster_with_showrunner "key IN ('designer','historian','meeting_scribe','meeting_producer'," <>
                            "'triage_officer','security_guard','architect','agents_leader'," <>
                            "'scientist','janitor','showrunner')"

  @roster_without_showrunner "key IN ('designer','historian','meeting_scribe','meeting_producer'," <>
                               "'triage_officer','security_guard','architect','agents_leader'," <>
                               "'scientist','janitor')"

  def up do
    drop(constraint(:roles, :roles_key_check))
    create(constraint(:roles, :roles_key_check, check: @roster_with_showrunner))
  end

  def down do
    Ecto.Adapters.SQL.query!(
      Platform.Repo,
      "DELETE FROM prompt_templates WHERE slug = ANY($1)",
      [@slugs]
    )

    Ecto.Adapters.SQL.query!(
      Platform.Repo,
      "DELETE FROM roles WHERE key = $1",
      ["showrunner"]
    )

    drop(constraint(:roles, :roles_key_check))
    create(constraint(:roles, :roles_key_check, check: @roster_without_showrunner))
  end

  @doc "The template slugs this migration seeded before task 01a22de1 stage 5."
  def slugs, do: @slugs
end
