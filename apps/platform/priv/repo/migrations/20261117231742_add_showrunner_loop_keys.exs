defmodule Platform.Repo.Migrations.AddShowrunnerLoopKeys do
  @moduledoc """
  Originally appended three keys (`showrunner.recording_prep`,
  `showrunner.post_show`, `showrunner.retro`) to the `showrunner` bundle and
  seeded their three prompt templates (task
  `01a1eaf6-604e-7000-a018-3163ad6909b1` stage 4).

  Task 01a22de1 stage 5 moved the showrunner out of core and deleted the
  role's seed entry and the template descriptors, so on a fresh install the
  seeding would raise (and the bundle seed was already a no-op). `up/0` now
  does nothing. An install that ran the original version keeps its rows; see
  `20261201022000_remove_unconfigured_showrunner.exs`.

  `down/0` deletes the three bundle rows and the three template rows.
  """

  use Ecto.Migration

  @keys ["showrunner.recording_prep", "showrunner.post_show", "showrunner.retro"]

  @slugs [
    "showrunner.recording_prep.v1",
    "showrunner.post_show.v1",
    "showrunner.retro.v1"
  ]

  def up do
    # Deliberately empty since task 01a22de1 stage 5; see the moduledoc.
    :ok
  end

  def down do
    Ecto.Adapters.SQL.query!(
      Platform.Repo,
      "DELETE FROM prompt_templates WHERE slug = ANY($1)",
      [@slugs]
    )

    Ecto.Adapters.SQL.query!(
      Platform.Repo,
      "DELETE FROM role_responsibilities WHERE role_key = $1 AND responsibility_key = ANY($2)",
      ["showrunner", @keys]
    )
  end

  @doc "The template slugs this migration seeded before task 01a22de1 stage 5."
  def slugs, do: @slugs

  @doc "The bundle keys this migration appended before task 01a22de1 stage 5."
  def keys, do: @keys
end
