defmodule Platform.Plugins.Directory.Version do
  @moduledoc """
  One published, immutable `(name, version)` of a plugin in the plugin
  directory (`Platform.Plugins.Directory`). Inserted once and never updated
  or deleted; the unique index on `(name, version)` refuses a second row.

  `files` maps each path relative to the plugin folder to its UTF-8 text.
  `digest` is `Platform.Plugins.Peer.fingerprint_files/1` over those files.
  `previous_current_version` is virtual: what the current pointer named
  before the call that returned this struct moved it.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  schema "plugin_directory_versions" do
    field(:name, :string)
    field(:version, :string)
    field(:digest, :string)
    field(:files, :map)
    field(:byte_size, :integer)
    field(:source_repo, :string)
    field(:source_sha, :string)
    field(:source_path, :string)
    field(:task_id, Ecto.UUID)
    field(:previous_current_version, :string, virtual: true)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @required ~w(name version digest files byte_size)a
  @optional ~w(source_repo source_sha source_path task_id)a

  @doc false
  def changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, @required ++ @optional)
    |> validate_required(@required)
    |> unique_constraint([:name, :version], name: :plugin_directory_versions_name_version_index)
  end
end
