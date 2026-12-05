defmodule Platform.Updates.Hold do
  @moduledoc """
  One release the host updater held because it crosses an irreversible
  migration (task 01a24683 stage 1). Written only by
  `Platform.Updates.Holds`, which `Platform.Updates.HoldWatcher` drives.

  A hold is open while `resolution` is nil. It closes as `applied` when the
  updater reports `ok` or `up_to_date`, or as `replaced` when a newer release
  is held instead. `release_digest` is unique, so one release has at most
  one hold, ever.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @timestamps_opts [type: :utc_datetime_usec]

  @last_tries ~w(backup_failed update_failed)
  @resolutions ~w(applied replaced)

  @type t :: %__MODULE__{}

  schema "update_holds" do
    field(:release_digest, :string)
    field(:pending_irreversible, {:array, :string}, default: [])
    field(:held_since, :utc_datetime_usec)
    field(:auto_update, :boolean)
    field(:last_try, :string)
    field(:last_try_at, :utc_datetime_usec)
    field(:resolution, :string)
    field(:resolved_at, :utc_datetime_usec)
    field(:notified_at, :utc_datetime_usec)

    timestamps()
  end

  @doc "`last_try` values."
  def last_tries, do: @last_tries

  @doc "`resolution` values."
  def resolutions, do: @resolutions

  @doc "A change to an existing hold."
  def changeset(%__MODULE__{} = hold, attrs) do
    hold
    |> cast(attrs, [
      :pending_irreversible,
      :auto_update,
      :last_try,
      :last_try_at,
      :resolution,
      :resolved_at,
      :notified_at
    ])
    |> validate_inclusion(:last_try, @last_tries)
    |> validate_inclusion(:resolution, @resolutions)
    |> check_constraint(:last_try, name: :update_holds_last_try_check)
    |> check_constraint(:resolution, name: :update_holds_resolution_check)
  end
end
