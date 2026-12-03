defmodule Platform.Rollup.ChildLimit do
  @moduledoc """
  A limit a location declared in its last feed header, as headquarters
  holds it (ADR 0062, task 01a23287 stage 3): category, target id, who set
  it and when. Never a space name, never content.
  """

  use Ecto.Schema

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "rollup_child_limits" do
    field(:child_install_id, :string)
    field(:category, :string)
    field(:target_id, :string)
    field(:set_by, :string)
    field(:set_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end
end
