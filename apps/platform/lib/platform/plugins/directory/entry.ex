defmodule Platform.Plugins.Directory.Entry do
  @moduledoc """
  The current pointer of one plugin in the plugin directory
  (`Platform.Plugins.Directory`): which published version is the current
  one. Moving it is the only mutable act in the directory.
  """

  use Ecto.Schema

  @primary_key {:name, :string, autogenerate: false}

  schema "plugin_directory_entries" do
    field(:current_version, :string)
    field(:updated_by_task_id, Ecto.UUID)

    timestamps(type: :utc_datetime_usec, inserted_at: false)
  end
end
