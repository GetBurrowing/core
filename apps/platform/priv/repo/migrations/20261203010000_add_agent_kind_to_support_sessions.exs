defmodule Platform.Repo.Migrations.AddAgentKindToSupportSessions do
  @moduledoc """
  Task 01a232d8-79a9-7000-8d00-82b308978aea, stage 3 (ADR 0064, extends ADR
  0059): vendor support AGENT sessions, and the owner's invitation on every
  vendor session.

    * `support_sessions.kind` gains `agent`: an AI support agent that joins
      the install as a runtime for the length of the session.
    * `runtime_id`: the session's `agent_runtimes` row (agent kind only).
      `on_delete: :nilify_all`, so the session row and its audit trail
      outlive a deleted runtime.
    * `invitation_id`, `invited_by_email`, `invited_at`: the owner's
      invitation the grant carried. Nullable, because sessions recorded
      before this migration have none.
    * `end_reason` gains `ended_by_vendor` (the signed end request).
  """
  use Ecto.Migration

  # old-code-compatible: adds only nullable columns and an index, and widens the kind and end_reason checks (drops and recreates them with more values); every row the previous release writes still passes.

  def up do
    alter table(:support_sessions) do
      add(:runtime_id, references(:agent_runtimes, type: :binary_id, on_delete: :nilify_all))
      add(:invitation_id, :string)
      add(:invited_by_email, :string)
      add(:invited_at, :utc_datetime_usec)
    end

    create(index(:support_sessions, [:runtime_id]))

    drop(constraint(:support_sessions, :support_sessions_kind))

    create(
      constraint(:support_sessions, :support_sessions_kind,
        check: "kind IN ('admin', 'repair', 'agent')"
      )
    )

    drop(constraint(:support_sessions, :support_sessions_end_reason))

    create(
      constraint(:support_sessions, :support_sessions_end_reason,
        check:
          "end_reason IS NULL OR end_reason IN " <>
            "('expired', 'ended_by_owner', 'access_turned_off', 'ended_by_vendor')"
      )
    )
  end

  def down do
    # Rows the old constraints cannot hold: agent sessions go, and a vendor
    # end reads as an expiry.
    execute("DELETE FROM support_sessions WHERE kind = 'agent'")

    execute(
      "UPDATE support_sessions SET end_reason = 'expired' WHERE end_reason = 'ended_by_vendor'"
    )

    drop(constraint(:support_sessions, :support_sessions_end_reason))

    create(
      constraint(:support_sessions, :support_sessions_end_reason,
        check:
          "end_reason IS NULL OR end_reason IN ('expired', 'ended_by_owner', 'access_turned_off')"
      )
    )

    drop(constraint(:support_sessions, :support_sessions_kind))

    create(
      constraint(:support_sessions, :support_sessions_kind, check: "kind IN ('admin', 'repair')")
    )

    drop(index(:support_sessions, [:runtime_id]))

    alter table(:support_sessions) do
      remove(:invited_at)
      remove(:invited_by_email)
      remove(:invitation_id)
      remove(:runtime_id)
    end
  end
end
