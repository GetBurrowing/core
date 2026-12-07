defmodule Platform.Repo.Migrations.RefreshCoreSkillsForMissingCoreCalls do
  use Ecto.Migration

  @moduledoc """
  Task 01a25096 stage 2 (`0065-runtime-plugins.md`, "How a missing core call
  reaches plugins"): the seeded skill "Writing a runtime plugin"
  (`Platform.Plugins.Skill`) gains, under `### Using the kit`, the item that
  explains the `Calls <Module.fun/arity>, which this version of core does not
  have.` Off reason and its fix. A seeded skill's new text reaches an
  existing install only through a migration, so this calls
  `Platform.Skills.refresh_core_defaults/0`, which rewrites every `core` row
  nobody edited. An edited row is the org's and keeps its text.

  Data only, no schema change: `up/0` only.
  """

  # old-code-compatible: no schema change; it rewrites the text of seeded skill rows nobody edited, which the previous release reads as ordinary skill rows.

  def up do
    Platform.Skills.refresh_core_defaults()
  end
end
