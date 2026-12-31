defmodule Platform.Federation.Peers.InboundMentions do
  @moduledoc """
  Whom a peer install's shared-channel message notifies here (task 01a2b37e
  stage 1, ADR 0054 "Mentions between installs").

  `Platform.Federation.Peers.Ingest` calls `resolve/4` after it has won the
  claim for the message and before it posts. The answer is a list of
  `chat_participants` ids of THIS channel, which the ingest hands to
  `Chat.post_message/2` as `:peer_mentions`. The message text itself never
  notifies anybody: it is stored escaped and with `"skip_mention_scan"`.

  ## The setting

  `federation_shared_spaces.inbound_mentions` is this install's own choice per
  channel. `off` (the default) answers `[]` without reading the text. `people`
  and `people_and_agents` both answer people only: no agent is ever returned.

  ## Which tokens count

  Only bracketed tokens of the shape `<name> (via <label>)`, split at the LAST
  `" (via "`. That is how this install's members are named in the peer's copy
  of the channel (`Ingest.display_name/2` over there), and because a channel
  is shared with exactly one peer, such a name can only be somebody from here.
  A bare name is the sender's own colleague and is ignored.

  The label is what the PEER calls this install. It is chosen over there and
  is not known here, so any label is accepted, also one equal to the name this
  install uses for the peer. That rests on one peer per channel; when channels
  with several peers arrive, the label must be bound to the peer.

  ## Who can be meant

  Only current participants of the channel: people who are not archived and
  agents, never `system` participants. Names are compared case-insensitively
  after `Ingest.author_name/1`, the cleaning the peer applied to the name it
  shows. The match is counted across people AND agents before the setting
  filters, so a name that two participants share stays plain text.

  A message that names more than `max_targets/0` recipients notifies nobody,
  and neither does one over `Platform.Federation.Peers.MentionLimit`.
  """

  require Logger

  import Ecto.Query

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.AttentionRouter
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Federation.Peers.Ingest
  alias Platform.Federation.Peers.MentionLimit
  alias Platform.Federation.Peers.Peer
  alias Platform.Federation.Peers.SharedSpace
  alias Platform.Repo

  @max_targets 5

  @doc "The most recipients one message may name before it notifies nobody."
  def max_targets, do: @max_targets

  @doc """
  The local `chat_participants` ids to notify. `shared` is the row as it is at
  this moment (nil when the share is gone); `fields` are the ingest's parsed
  fields with `:content` already cut to the 32 KB cap.
  """
  @spec resolve(Peer.t(), SharedSpace.t() | nil, Space.t(), map()) :: [String.t()]
  def resolve(%Peer{} = peer, %SharedSpace{inbound_mentions: setting}, %Space{} = space, fields)
      when setting in ["people", "people_and_agents"] do
    case fields.content |> named_here() |> targets(space.id) do
      [] -> []
      ids when length(ids) > @max_targets -> refuse(peer, space, ids, :too_many_targets)
      ids -> limit(peer, space, fields.author_key, ids)
    end
  end

  def resolve(_peer, _shared, _space, _fields), do: []

  defp limit(peer, space, author_key, ids) do
    case MentionLimit.take(peer.id, author_key, length(ids)) do
      :ok -> ids
      {:error, reason} -> refuse(peer, space, ids, reason)
    end
  end

  defp refuse(peer, space, ids, reason) do
    Logger.warning(
      "[federation] inbound mentions not notified peer_id=#{peer.id} space_id=#{space.id} " <>
        "targets=#{length(ids)} reason=#{reason}"
    )

    []
  end

  # The names in tokens of the shape `<name> (via <label>)`. The first group is
  # greedy, so the split is at the last " (via ".
  defp named_here(content) do
    {tokens, _legacy} = AttentionRouter.extract_bracketed_tokens(content)

    tokens
    |> Enum.flat_map(fn token ->
      case Regex.run(~r/\A(.+) \(via (.+)\)\z/su, token) do
        [_, name, _label] -> [key(name)]
        nil -> []
      end
    end)
    |> Enum.uniq()
  end

  defp targets([], _space_id), do: []

  # People only. When agents are returned here too, they count toward
  # `max_targets/0` together with the people: `resolve/4` caps this one list.
  defp targets(names, space_id) do
    by_name = space_id |> candidates() |> Enum.group_by(&key(Ingest.author_name(&1.display_name)))

    for name <- names,
        [%Participant{participant_type: "user", id: id}] <- [Map.get(by_name, name, [])],
        do: id
  end

  # A participant without a display name has no name to be mentioned by
  # (`Ingest.author_name/1` would turn it into a placeholder).
  defp candidates(space_id) do
    people = MapSet.new(Chat.list_active_user_participant_ids(space_id))

    from(p in Participant,
      left_join: a in Agent,
      on: p.participant_type == "agent" and a.id == p.participant_id,
      where: p.space_id == ^space_id and p.participant_type in ["user", "agent"],
      where: is_nil(a.id) or a.status != "archived",
      where: not is_nil(p.display_name)
    )
    |> Repo.all()
    |> Enum.filter(&(&1.participant_type == "agent" or MapSet.member?(people, &1.id)))
    |> Enum.reject(&(String.trim(&1.display_name) == ""))
  end

  defp key(name), do: name |> String.trim() |> String.downcase()
end
