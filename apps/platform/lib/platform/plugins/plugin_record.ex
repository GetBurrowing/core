defmodule Platform.Plugins.PluginRecord do
  @moduledoc """
  One record a runtime plugin stores (ADR 0065, section 7). Written and read
  only through `Platform.Plugins.Store`, which stamps `schema_version` and
  runs the collection's upgrade steps.

  There is no org, space or owner column: every member sees every record a
  plugin stores.
  """

  use Ecto.Schema

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  schema "plugin_records" do
    field(:plugin, :string)
    field(:collection, :string)
    field(:record_id, :string)
    field(:body, :map, default: %{})
    field(:schema_version, :integer)

    timestamps(type: :utc_datetime_usec)
  end
end
