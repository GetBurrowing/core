defmodule Platform.Repo.Migrations.EnsureFrontDoorAgent do
  use Ecto.Migration

  @moduledoc """
  Task 01a2239d stage 3: every install gets the Voice front door, the
  `meeting-assistant` agent that `Platform.Meetings.VoiceFrontDoor` answers
  text turns for, on its next deploy, with no manual step.

  Plain SQL, insert-only: `INSERT ... WHERE NOT EXISTS` on the slug in ANY
  workspace, so an install that already has the row (Kobo's
  01a0db75-037c-7001-96ff-d2a14fdb707f, seeded with its voice runtime) is
  never touched. The row is the bare agent (`kind: native`, `status:
  active`, `accepts_chat: true`, name "Burrow"); every other column takes
  its database default.

  The SOUL/IDENTITY workspace files are NOT written here. The front door's
  text answers never read them (`VoiceFrontDoor.answer/1` routes; it has no
  prompt of its own), and `VoiceFrontDoor.ensure_agent/0` backfills any
  missing file the next time `Platform.Agents.Burrow.ensure/2` or the seed
  task runs.

  `agents` has no row-level security and the migrating role owns it
  (checked 2026-11-28: `relrowsecurity = f`, no `pg_policies` rows), so the
  WHERE'd insert cannot silently no-op. `down/0` deletes nothing: the row
  may hold DMs by then.
  """

  @sql """
  INSERT INTO agents (slug, name, status, kind, runtime_type, accepts_chat, inserted_at, updated_at)
  SELECT 'meeting-assistant', 'Burrow', 'active', 'native', 'built_in', true, now(), now()
  WHERE NOT EXISTS (SELECT 1 FROM agents WHERE slug = 'meeting-assistant')
  """

  def up do
    Platform.Repo.query!(@sql)
    :ok
  end

  def down, do: :ok
end
