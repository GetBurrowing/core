defmodule Platform.Repo.Migrations.RefreshCoreSkillsForPluginJobsAndInbox do
  use Ecto.Migration

  @moduledoc """
  Task 01a25b38 stage 5 (`0065-runtime-plugins.md § 15. Scheduled jobs`,
  `0065-runtime-plugins.md § 16. Publishing to the inbox`): the seeded skill
  "Writing a runtime plugin" (`Platform.Plugins.Skill`) gains
  `## Scheduled jobs, the inbox and the plugin API version`: declaring
  `plugin_api/0`, the `jobs/0` rules (once per install per scheduled time,
  survives a restart, late and missed runs, failures shown to the owner), the
  inbox publish call, and that a plugin never subscribes to core's PubSub
  topics. "Turning a prototype into a plugin" (`Platform.Plugins.PrototypeSkill`)
  gains the same rules in short under "Work on a schedule". A seeded skill's
  new text reaches an existing install only through a migration, so this
  calls `Platform.Skills.refresh_core_defaults/0`, which rewrites every
  `core` row nobody edited. An edited row is the org's and keeps its text.

  Data only, no schema change: `up/0` only.
  """

  # old-code-compatible: no schema change; it rewrites the text of seeded skill rows nobody edited, which the previous release reads as ordinary skill rows.

  def up do
    Platform.Skills.refresh_core_defaults()
  end
end
