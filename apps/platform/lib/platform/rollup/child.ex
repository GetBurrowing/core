defmodule Platform.Rollup.Child do
  @moduledoc """
  Headquarters' per-location intake record (ADR 0062, task 01a23287 stage
  3): when the location's last batch arrived and the outcomes of its last
  three batches, newest first (`[%{"outcome", "at"}]`).
  """

  use Ecto.Schema

  @primary_key {:child_install_id, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "rollup_children" do
    field(:last_received_at, :utc_datetime_usec)
    field(:recent_outcomes, {:array, :map}, default: [])

    timestamps(type: :utc_datetime_usec)
  end
end
