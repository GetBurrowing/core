defmodule Platform.Rollup.RollupLimit do
  @moduledoc """
  One limit on what this install's rollup feed carries (ADR 0062, task
  01a23287 stage 1). Written only through `Platform.Rollup.Limits`.

  `category` is one of `"space"` (a single channel, `target_id` = its space
  id), `"messages"`, `"journal"` or `"pages"` (the whole category,
  `target_id` nil). A row with `cleared_at` set is history: the feed reads it
  to resend what a cleared limit had withheld.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @categories ~w(space messages journal pages)

  @type t :: %__MODULE__{}

  schema "rollup_limits" do
    field(:category, :string)
    field(:target_id, :binary_id)
    field(:set_by_user_id, :binary_id)
    field(:set_at, :utc_datetime_usec)
    field(:cleared_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The four limit categories, in the order the feed doc lists them."
  @spec categories() :: [String.t()]
  def categories, do: @categories

  @doc false
  def create_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:category, :target_id, :set_by_user_id, :set_at])
    |> validate_required([:category, :set_at])
    |> validate_inclusion(:category, @categories)
    |> validate_target()
    |> check_constraint(:category, name: :rollup_limits_category_check)
    |> unique_constraint([:category, :target_id], name: :rollup_limits_active_index)
  end

  @doc false
  def clear_changeset(%__MODULE__{} = limit, %DateTime{} = at) do
    change(limit, cleared_at: at)
  end

  defp validate_target(changeset) do
    case {get_field(changeset, :category), get_field(changeset, :target_id)} do
      {"space", nil} -> add_error(changeset, :target_id, "is required for a space limit")
      {"space", _} -> changeset
      {_, nil} -> changeset
      {_, _} -> add_error(changeset, :target_id, "must be empty for a category limit")
    end
  end
end
