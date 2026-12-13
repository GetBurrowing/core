defmodule Platform.Repo.Migrations.RefreshCoreSkillsForPrototypeSkill do
  use Ecto.Migration

  @moduledoc """
  Task 01a246ee stage 2 (`0065-runtime-plugins.md § 9. Contract stability`):
  keeps the seeded skill "Turning a prototype into a plugin"
  (`Platform.Plugins.PrototypeSkill`) on core's refresh, beside "Writing a
  runtime plugin".

  On a fresh database `20261205190000_seed_prototype_to_plugin_skill` seeds
  the row before `20261205210000_add_owner_to_skills` claims it. An install
  that already ran `20261205210000` runs `20261205190000` later, out of
  order, and that insert leaves the row with no owner. This migration calls
  `Platform.Skills.refresh_core_defaults/0`, which claims every seeded row
  nobody edited as `core` and brings its body up to date. An edited row is
  the org's and is never claimed or rewritten.

  Data only, no schema change: `up/0` only.
  """

  # old-code-compatible: no schema change; it sets `skills.owner` and rewrites the text of seeded rows nobody edited, which the previous release reads as ordinary skill rows.

  def up do
    Platform.Skills.refresh_core_defaults()
  end
end
