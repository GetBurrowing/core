defmodule Platform.Chat.CanvasResponse do
  @moduledoc """
  One reader response to a proposal on a canvas (task 01a2b8c9): a `vote`
  (the user's current choice, one per user per proposal) or a piece of
  written `feedback` (append-only). Written only through
  `Platform.Chat.CanvasResponses`, which owns the authorization.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @kinds ~w(vote feedback)

  # Bounds. `choice` and `proposal_key` are author-declared identifiers on the
  # `vote` node, so they stay short; `body` is free text a person types.
  @max_key 200
  @max_choice 100
  @max_body 2_000

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  schema "canvas_responses" do
    field(:canvas_id, :binary_id)
    field(:user_id, :binary_id)
    field(:proposal_key, :string)
    field(:kind, :string)
    field(:choice, :string)
    field(:body, :string)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "Longest feedback body accepted, in characters."
  @spec max_body() :: pos_integer()
  def max_body, do: @max_body

  @doc "Longest `proposal_key` accepted."
  @spec max_key() :: pos_integer()
  def max_key, do: @max_key

  @doc "Longest choice value accepted."
  @spec max_choice() :: pos_integer()
  def max_choice, do: @max_choice

  @doc false
  def vote_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:canvas_id, :user_id, :proposal_key, :choice])
    |> put_change(:kind, "vote")
    |> validate_required([:canvas_id, :user_id, :proposal_key, :choice])
    |> validate_length(:proposal_key, max: @max_key)
    |> validate_length(:choice, max: @max_choice)
    |> validate_inclusion(:kind, @kinds)
  end

  @doc false
  def feedback_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [:canvas_id, :user_id, :proposal_key, :body], empty_values: [])
    |> update_change(:body, &trim/1)
    |> put_change(:kind, "feedback")
    |> validate_required([:canvas_id, :user_id, :proposal_key, :body])
    |> validate_length(:proposal_key, max: @max_key)
    |> validate_length(:body, min: 1, max: @max_body)
    |> validate_inclusion(:kind, @kinds)
  end

  defp trim(body) when is_binary(body) do
    case String.trim(body) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim(other), do: other
end
