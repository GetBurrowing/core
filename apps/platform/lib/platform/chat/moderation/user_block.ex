defmodule Platform.Chat.Moderation.UserBlock do
  @moduledoc """
  One person's block of another person, or mute of an agent (task 01a1934d
  stage 3). Exactly one of `blocked_user_id` / `blocked_agent_id` is set; the
  table's checks enforce that and refuse a self-block. Written only by
  `Platform.Chat.Moderation`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  schema "user_blocks" do
    field(:blocker_user_id, :binary_id)
    field(:blocked_user_id, :binary_id)
    field(:blocked_agent_id, :binary_id)

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  @type t :: %__MODULE__{}

  @doc false
  def changeset(block, attrs) do
    block
    |> cast(attrs, [:blocker_user_id, :blocked_user_id, :blocked_agent_id])
    |> validate_required([:blocker_user_id])
    |> unique_constraint([:blocker_user_id, :blocked_user_id],
      name: :user_blocks_blocker_user_unique
    )
    |> unique_constraint([:blocker_user_id, :blocked_agent_id],
      name: :user_blocks_blocker_agent_unique
    )
    |> check_constraint(:blocked_user_id, name: :user_blocks_one_target)
    |> check_constraint(:blocked_user_id, name: :user_blocks_not_self)
  end
end
