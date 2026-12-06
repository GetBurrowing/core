defmodule Platform.Repo.Migrations.RefreshCoreSkillsForPrototypeReplyMatching do
  use Ecto.Migration

  @moduledoc """
  Task 01a246ee stage 4 (`0065-runtime-plugins.md § 9. Contract stability`):
  the seeded skill "Turning a prototype into a plugin"
  (`Platform.Plugins.PrototypeSkill`) now teaches matching an agent's reply
  to the request it answers (the agent's seat is reused across asks), and
  its Practice coach worked example stores the request's message id and
  accepts only a later reply. A seeded skill's new text reaches an existing
  install only through a migration, so this calls
  `Platform.Skills.refresh_core_defaults/0`, which rewrites every `core` row
  nobody edited. An edited row is the org's and keeps its text.

  A new migration rather than an edit of 20261206010000: an install that
  already ran that version would never see the edited text.

  Data only, no schema change: `up/0` only.
  """

  # old-code-compatible: no schema change; it rewrites the text of seeded skill rows nobody edited, which the previous release reads as ordinary skill rows.

  def up do
    Platform.Skills.refresh_core_defaults()
  end
end
