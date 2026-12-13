defmodule Platform.Repo.Migrations.AddOwnerToSkills do
  use Ecto.Migration

  @moduledoc """
  Task 01a246e2 stage 3: who keeps a skill row.

  Adds a nullable `owner :text` to `skills`, with an index:

    * NULL — written by the org (every existing row starts here);
    * `plugin:<folder name>` — bundled by a runtime plugin
      (`Platform.Plugins.BundledSkills`), removed when the plugin is;
    * `core` — seeded by core and refreshed when core's body changes.

  Then `Platform.Skills.refresh_core_defaults/0` claims every seeded default
  row nobody ever edited (`updated_at == inserted_at`) as `core` and brings
  its body up to date. A row anyone edited stays the org's and is never
  overwritten.

  Ownership is bookkeeping for precedence and display, not a security
  boundary. Additive only: no column is dropped, renamed or retyped, so
  `up/0` only.
  """

  # old-code-compatible: adds one nullable column and a plain index; the previous release has no schema field for it, never selects it and inserts NULL, which is the org's own row.

  def up do
    alter table(:skills) do
      add(:owner, :text)
    end

    create(index(:skills, [:owner]))

    flush()

    Platform.Skills.refresh_core_defaults()
  end
end
