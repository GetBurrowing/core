defmodule Platform.SpaceGoals.Setting do
  @moduledoc """
  One row of `chat_space_goals`: the settings of a space's goal (task
  01a2cdeb-95e6). The goal text and its leader are NOT here; they stay on
  `chat_spaces`. Written only through `Platform.SpaceGoals`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  alias Platform.SpaceGoals.Cadence

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  schema "chat_space_goals" do
    field(:space_id, :binary_id)
    field(:mode, Ecto.Enum, values: [:every, :daily, :off])
    field(:every_minutes, :integer)
    field(:at_hour_utc, :integer)
    field(:priority, :integer, default: 50)

    # The one space the agents rail block shows (a partial unique index).
    field(:rail, :boolean, default: false)

    field(:set_by_type, :string)
    field(:set_by_id, :binary_id)
    field(:set_at, :utc_datetime_usec)
    field(:changed_by_type, :string)
    field(:changed_by_id, :binary_id)
    field(:changed_at, :utc_datetime_usec)

    field(:next_check_at, :utc_datetime_usec)
    field(:last_check_at, :utc_datetime_usec)
    field(:answered_at, :utc_datetime_usec)
    field(:unanswered_since, :utc_datetime_usec)
    field(:passed_over_since, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc """
  The settings a person or an agent chooses. `every_minutes` must be in
  1..2880 and is stored as the nearest stop (`Cadence.snap/1`). Turning on
  `:every` without an interval keeps the stored one, or takes the default.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(setting, attrs) do
    setting
    |> cast(attrs, [:mode, :every_minutes, :at_hour_utc, :priority])
    |> validate_required([:space_id, :mode, :priority])
    |> validate_number(:every_minutes,
      greater_than_or_equal_to: 1,
      less_than_or_equal_to: Cadence.max_minutes()
    )
    |> validate_number(:at_hour_utc, greater_than_or_equal_to: 0, less_than_or_equal_to: 23)
    |> validate_number(:priority, greater_than_or_equal_to: 1, less_than_or_equal_to: 100)
    |> require_mode_value()
    |> snap_minutes()
    |> unique_constraint(:space_id)
    |> foreign_key_constraint(:space_id)
  end

  defp require_mode_value(changeset) do
    case {get_field(changeset, :mode), get_field(changeset, :every_minutes)} do
      {:every, nil} -> put_change(changeset, :every_minutes, Cadence.default_minutes())
      {:daily, _} -> validate_required(changeset, [:at_hour_utc])
      _ -> changeset
    end
  end

  # `put_change/3` rather than `update_change/3`, so a value that snaps to the
  # stored one is no change at all.
  defp snap_minutes(%Ecto.Changeset{valid?: true} = changeset) do
    case fetch_change(changeset, :every_minutes) do
      {:ok, minutes} when is_integer(minutes) ->
        put_change(changeset, :every_minutes, Cadence.snap(minutes))

      _ ->
        changeset
    end
  end

  defp snap_minutes(changeset), do: changeset
end
