defmodule Platform.Sharing.FrictionEvent do
  @moduledoc """
  One occurrence of a friction fingerprint (task 01a1b678 stage 3); see
  `Platform.Sharing.Friction`. Holds the fingerprint, its kind and a bounded
  subject (a tool name plus an error code, or a question hash), never message
  text. A `tool_failure` event also keeps its call's ledger id
  (`tool_call_id`), only the id.
  """

  use Ecto.Schema

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "sharing_friction_events" do
    field(:fingerprint, :string)
    field(:kind, :string)
    field(:subject, :string)
    field(:agent_id, Ecto.UUID)
    # The failed call's `dispatch_tool_calls` id (`context.tool_call_id`).
    # `tool_failure` only; nil for a question or a call made outside `ToolCall`.
    field(:tool_call_id, Ecto.UUID)
    field(:occurred_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end
end
