defmodule Platform.Rollup.EntrySection do
  @moduledoc """
  One section of a rolled-up entry (ADR 0062, task 01a23287 stage 4): the
  location it came from, the feed item ids it was drawn from, and the body
  the curator returned.

  `location_name` and `location_url` are the location as the link answer
  named it when the section was written; `sources` is
  `[%{"item_id", "url"}]`, each item's URL as headquarters received it, so a
  source link survives the 90-day purge of raw items.
  """

  use Ecto.Schema

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "rollup_entry_sections" do
    field(:entry_id, Platform.Types.UUIDv7)
    field(:position, :integer, default: 0)
    field(:location_install_id, :string)
    field(:location_name, :string)
    field(:location_url, :string)
    field(:source_item_ids, {:array, :string}, default: [])
    field(:sources, {:array, :map}, default: [])
    field(:body, :string)

    timestamps(type: :utc_datetime_usec)
  end
end
