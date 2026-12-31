defmodule Platform.Federation.Peers.SharedSpace do
  @moduledoc """
  A local chat space shared with one peer install (task 01a0d90f stage 5,
  ADR 0054 section 3).

    * `role` — `owner`: this install shared the space and is authoritative
      for it (it sends `message.replicate`). `replica`: the peer shared it and
      this install holds a copy (it sends `message.submit`).
    * `remote_space_id` — the peer's id for the same space. Every relay
      payload names the RECEIVER's space id, so each side resolves an
      incoming message by `(peer_id, local_space_id)` and a peer can reach
      only spaces shared with it.
    * `outbound_cursor_message_id` — the newest local message the peer has
      acknowledged. Advanced only from a 2xx, never optimistically.
    * `status` — `active` or `revoked` (the relationship was revoked).
    * `inbound_mentions` — this install's own setting for mentions arriving
      from the peer: `off` (default), `people` or `people_and_agents` (task
      01a2b37e). Written only by `SharedSpaces.set_inbound_mentions/3` and
      the `:inbound_mentions` option of `Peers.share_space/3`, never from a
      payload. `inbound_mentions_set_at` is nil until somebody has chosen;
      `inbound_mentions_set_by_user_id` is who chose last.
    * `peer_mentionables` — the members of the peer's side it allows us to
      mention, as it last sent them, `peer_inbound_mentions` its own setting
      for the channel, and `peer_mentionables_at` when. All three are nil or
      empty until it has sent a list (an older install never does). Written
      only by `MentionList.accept/2` and emptied by a revoke; they feed the
      composer and never decide who is notified.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @roles ~w(owner replica)
  @statuses ~w(active revoked)
  @inbound_mentions ~w(off people people_and_agents)

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id
  @timestamps_opts [type: :utc_datetime_usec]

  schema "federation_shared_spaces" do
    field(:peer_id, :binary_id)
    field(:local_space_id, :binary_id)
    field(:remote_space_id, Ecto.UUID)
    field(:role, :string)
    field(:status, :string, default: "active")
    field(:outbound_cursor_message_id, Ecto.UUID)
    field(:inbound_mentions, :string, default: "off")
    field(:inbound_mentions_set_at, :utc_datetime_usec)
    field(:inbound_mentions_set_by_user_id, :binary_id)
    field(:peer_mentionables, {:array, :map}, default: [])
    field(:peer_mentionables_at, :utc_datetime_usec)
    field(:peer_inbound_mentions, :string)

    timestamps()
  end

  @doc "The values `inbound_mentions` may take."
  @spec inbound_mentions_values() :: [String.t()]
  def inbound_mentions_values, do: @inbound_mentions

  @doc false
  def inbound_mentions_changeset(shared, attrs) do
    shared
    |> cast(attrs, [
      :inbound_mentions,
      :inbound_mentions_set_at,
      :inbound_mentions_set_by_user_id
    ])
    |> validate_required([:inbound_mentions])
    |> validate_inclusion(:inbound_mentions, @inbound_mentions)
    |> foreign_key_constraint(:inbound_mentions_set_by_user_id)
    |> check_constraint(:inbound_mentions, name: :federation_shared_spaces_inbound_mentions_check)
  end

  @doc false
  def create_changeset(shared, attrs) do
    shared
    |> cast(attrs, [
      :peer_id,
      :local_space_id,
      :remote_space_id,
      :role,
      :status,
      :outbound_cursor_message_id
    ])
    |> validate_required([:peer_id, :local_space_id, :remote_space_id, :role])
    |> validate_inclusion(:role, @roles)
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint(:local_space_id)
    |> unique_constraint([:peer_id, :remote_space_id])
    |> foreign_key_constraint(:peer_id)
    |> foreign_key_constraint(:local_space_id)
    |> check_constraint(:role, name: :federation_shared_spaces_role_check)
    |> check_constraint(:status, name: :federation_shared_spaces_status_check)
  end
end
