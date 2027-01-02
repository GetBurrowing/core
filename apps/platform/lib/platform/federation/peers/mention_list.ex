defmodule Platform.Federation.Peers.MentionList do
  @moduledoc """
  The members of a shared channel an install offers the other one for
  mentioning (task 01a2b37e stage 4, ADR 0054 "Mentions between installs"):
  what `space.mentionables` carries, built (`payload/1`) and received
  (`accept/2`). `Platform.Federation.Peers.MentionListSync` sends it.

  ## What leaves this install

  Per shared channel, always the FULL list, which replaces the last one:

    * `space_id`: the RECEIVER's id of the channel;
    * `mentions`: this install's setting for the channel, so the other side can
      say why a list is empty. Left out for an archived channel;
    * `members`: at most `max_members/0` maps of `name`, `kind` (`person` or
      `agent`) and `ref`.

  `off` sends nobody, `people` people only, `people_and_agents` both. The names
  are the ones `InboundMentions.by_name/2` would resolve at this moment, so a
  name two members share is not on the list. Also left out: a name with square
  brackets, which cannot be written as a mention, one that looks like an email
  address, and one over 320 bytes. `ref` is a hash of the share and the
  participant: it identifies the entry and says nothing else. No user, agent or
  participant id leaves.

  ## What a received list may do

  It is stored on the peer's own share of that channel and offered in the
  composer. It never decides who is notified: `Ingest`, `InboundMentions` and
  `AttentionRouter` do not read it, and the other install checks every mention
  itself. It creates no participant and changes no setting here.
  """

  import Ecto.Query

  alias Platform.Chat
  alias Platform.Federation.Peers.InboundMentions
  alias Platform.Federation.Peers.Ingest
  alias Platform.Federation.Peers.Peer
  alias Platform.Federation.Peers.SharedSpace
  alias Platform.Federation.Peers.SharedSpaces
  alias Platform.Repo

  @max_members 200
  # 200 of these stay well under the 256 KB envelope limit.
  @max_name_bytes 320
  @kinds ~w(person agent)

  @doc "The most members one list may name."
  def max_members, do: @max_members

  # ── sending ───────────────────────────────────────────────────────────

  @doc "The `space.mentionables` payload for `shared` as things are now."
  @spec payload(SharedSpace.t()) :: map()
  def payload(%SharedSpace{} = shared) do
    case Chat.get_space(shared.local_space_id) do
      %{archived_at: nil} ->
        %{
          "space_id" => shared.remote_space_id,
          "mentions" => shared.inbound_mentions,
          "members" => members(shared)
        }

      _archived_or_gone ->
        %{"space_id" => shared.remote_space_id, "members" => []}
    end
  end

  defp members(shared) do
    shared.local_space_id
    |> InboundMentions.by_name(types(shared.inbound_mentions))
    |> Enum.sort_by(fn {key, _participant} -> key end)
    |> Enum.map(fn {_key, participant} -> member(shared, participant) end)
    |> Enum.filter(&sendable?(&1["name"]))
    |> Enum.take(@max_members)
  end

  defp types("people"), do: ["user"]
  defp types("people_and_agents"), do: ["user", "agent"]
  defp types(_off), do: []

  defp member(shared, participant) do
    %{
      "ref" =>
        Platform.UUID.deterministic("federation_mentionable:#{shared.id}:#{participant.id}"),
      "name" => Ingest.author_name(participant.display_name),
      "kind" => if(participant.participant_type == "agent", do: "agent", else: "person")
    }
  end

  defp sendable?(name) do
    byte_size(name) <= @max_name_bytes and mentionable?(name) and
      not Regex.match?(~r/[^\s@]+@[^\s@]+\.[^\s@]+/u, name)
  end

  # A mention token ends at the first closing bracket. A control character is
  # no part of a name, and Postgres stores no NUL in a jsonb string.
  defp mentionable?(name), do: not Regex.match?(~r/[\[\]\x00-\x1f]/, name)

  # ── receiving ─────────────────────────────────────────────────────────

  @doc """
  Stores a verified `space.mentionables` from `peer`. The channel is looked up
  among the peer's OWN active shares, so no other channel can be written. A bad
  entry is dropped; a list that is not one, or is too long, is refused whole.
  Broadcasts `{:shared_space_changed, space_id}` when something changed.
  """
  @spec accept(Peer.t(), map()) :: {:ok, atom()} | {:error, atom()}
  def accept(%Peer{status: "active"} = peer, %{"space_id" => space_id, "members" => members} = p)
      when is_binary(space_id) and is_list(members) and length(members) <= @max_members do
    if Platform.UUID.valid?(space_id) do
      case SharedSpaces.get_active(peer.id, String.downcase(space_id)) do
        nil -> {:error, :unknown_shared_space}
        shared -> store(shared, setting(p["mentions"]), clean(members))
      end
    else
      {:error, :invalid_payload}
    end
  end

  def accept(%Peer{status: "active"}, _payload), do: {:error, :invalid_payload}
  def accept(%Peer{}, _payload), do: {:error, :peer_not_active}

  # `off` always means nobody, whatever else the peer sent.
  defp store(shared, "off", [_ | _]), do: store(shared, "off", [])

  # Written only while the share is active: a revoke that got in between has
  # emptied the list and must not find it filled again.
  defp store(shared, setting, members) do
    now = DateTime.utc_now()

    from(s in SharedSpace, where: s.id == ^shared.id and s.status == "active")
    |> Repo.update_all(
      set: [
        peer_mentionables: members,
        peer_inbound_mentions: setting,
        peer_mentionables_at: now,
        updated_at: now
      ]
    )
    |> case do
      {0, _} ->
        {:error, :unknown_shared_space}

      {_one, _} ->
        if is_nil(shared.peer_mentionables_at) or
             {shared.peer_inbound_mentions, shared.peer_mentionables} != {setting, members},
           do: SharedSpaces.broadcast_changed(shared.local_space_id)

        {:ok, :mentionables_stored}
    end
  end

  # A value this version does not know is "unknown", never "off".
  defp setting(value),
    do: if(value in SharedSpace.inbound_mentions_values(), do: value, else: nil)

  defp clean(members) do
    members |> Enum.flat_map(&entry/1) |> Enum.uniq_by(&String.downcase(&1["name"]))
  end

  defp entry(%{"ref" => ref, "name" => name, "kind" => kind})
       when is_binary(ref) and is_binary(name) and kind in @kinds do
    clean = Ingest.author_name(name)

    if Platform.UUID.valid?(ref) and String.trim(name) != "" and mentionable?(clean),
      do: [%{"ref" => String.downcase(ref), "name" => clean, "kind" => kind}],
      else: []
  end

  defp entry(_bad), do: []
end
