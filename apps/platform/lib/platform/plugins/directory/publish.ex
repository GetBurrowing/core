defmodule Platform.Plugins.Directory.Publish do
  @moduledoc """
  One publish request queued by a `plugin` deploy stage and drained by the
  directory's publisher after the enqueuing transaction commits.

  `kind` is `"publish"` (package a source commit and publish it) or
  `"republish"` (move the current pointer back to `republish_version`,
  a rollback). `status` moves `queued` -> `running` -> `published` |
  `failed`; `result_version` / `result_digest` or `reason` record the
  outcome.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  @kinds ~w(publish republish)
  @statuses ~w(queued running published failed)

  schema "plugin_directory_publishes" do
    field(:task_id, Ecto.UUID)
    field(:stage_id, Ecto.UUID)
    field(:validation_id, Ecto.UUID)
    field(:kind, :string)
    field(:name, :string)
    field(:source_repo, :string)
    field(:source_sha, :string)
    field(:source_path, :string)
    field(:branch, :string)
    field(:republish_version, :string)
    field(:status, :string, default: "queued")
    field(:result_version, :string)
    field(:result_digest, :string)
    field(:reason, :string)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The request kinds."
  def kinds, do: @kinds

  @doc "The request statuses."
  def statuses, do: @statuses

  @fields ~w(task_id stage_id validation_id kind name source_repo source_sha source_path
             branch republish_version status result_version result_digest reason)a

  @doc false
  def changeset(publish \\ %__MODULE__{}, attrs) do
    publish
    |> cast(attrs, @fields)
    |> validate_required([:kind, :name, :status])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:status, @statuses)
    |> require_republish_version()
    |> check_constraint(:kind, name: :plugin_directory_publishes_kind_check)
    |> check_constraint(:status, name: :plugin_directory_publishes_status_check)
  end

  defp require_republish_version(changeset) do
    if get_field(changeset, :kind) == "republish",
      do: validate_required(changeset, [:republish_version]),
      else: changeset
  end
end
