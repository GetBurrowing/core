defmodule Platform.Repo.Migrations.RefreshCoreSkillsForPrototypeAgentWork do
  use Ecto.Migration

  @moduledoc """
  Task 01a246ee stage 3 (`0065-runtime-plugins.md § 9. Contract stability`):
  the seeded skill "Turning a prototype into a plugin"
  (`Platform.Plugins.PrototypeSkill`) gains its "Agent work" section and the
  Practice coach worked example. A seeded skill's new text reaches an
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
