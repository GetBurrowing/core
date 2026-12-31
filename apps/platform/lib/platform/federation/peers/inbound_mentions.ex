defmodule Platform.Federation.Peers.InboundMentions do
  @moduledoc """
  Whom a peer install's shared-channel message notifies here (task 01a2b37e,
  ADR 0054 "Mentions between installs").

  `Platform.Federation.Peers.Ingest` calls `resolve/4` after it has won the
  claim for the message and before it posts. The answer is a list of
  `chat_participants` ids of THIS channel, which the ingest hands to
  `Chat.post_message/2` as `:peer_mentions`. The message text itself never
  notifies anybody: it is stored escaped and with `"skip_mention_scan"`.

  ## The setting

  `federation_shared_spaces.inbound_mentions` is this install's own choice per
  channel. `off` (the default) answers `[]` without reading the text. `people`
  answers people. `people_and_agents` also answers agents, for a message a
  PERSON wrote.

  ## An agent never wakes an agent across installs

  Two installs whose agents name each other would answer forever, and the
  local agent-to-agent cooldown does not see a peer's author (a `system`
  participant). So for `author_kind` `agent` only people are answered, and for
  `system` nobody. The peer states the kind and could lie: the bound that holds
  regardless is `MentionLimit.wake_limit/0` per channel.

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
  agents, never `system` participants. An agent must also be on the channel's
  roster (`AttentionRouter.mention_roster_ok?/1`, the rule a local mention
  obeys). Names are compared case-insensitively
  after `Ingest.author_name/1`, the cleaning the peer applied to the name it
  shows. The match is counted across people AND agents before the setting
  filters, so a name that two participants share stays plain text.

  ## The answer wakes nobody else

  An agent woken from here does not become the channel's listening agent, so
  without a rule its answer would reach the one that is: an outside mention
  would wake a second agent, which would take it for a local agent's message.
  `answering?/2` is that rule's question, asked by `AttentionRouter`.

  A message that names more than `max_targets/0` recipients, people and agents
  together, notifies nobody, and neither does one over the sender or peer
  limit of `Platform.Federation.Peers.MentionLimit`. Over the wake limit only
  the agents are left out.
  """

  require Logger

  import Ecto.Query

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.AttentionRouter
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Federation.Peers.Ingest
  alias Platform.Federation.Peers.MentionLimit
  alias Platform.Federation.Peers.Peer
  alias Platform.Federation.Peers.SharedSpace
  alias Platform.Federation.Peers.SharedSpaces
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
  def resolve(peer, shared, space, fields),
    do: peer |> resolve_participants(shared, space, fields) |> Enum.map(& &1.id)

  @doc "`resolve/4`, as the participants themselves."
  @spec resolve_participants(Peer.t(), SharedSpace.t() | nil, Space.t(), map()) ::
          [Participant.t()]
  def resolve_participants(%Peer{} = peer, %SharedSpace{} = shared, %Space{} = space, fields) do
    case allowed_types(shared.inbound_mentions, fields.author_kind) do
      [] -> []
      types -> resolve_types(peer, space, fields, types)
    end
  end

  def resolve_participants(_peer, nil, _space, _fields), do: []

  # The participant types this message may notify.
  defp allowed_types("people_and_agents", "person"), do: ["user", "agent"]

  defp allowed_types(setting, kind)
       when setting in ["people", "people_and_agents"] and kind in ["person", "agent"],
       do: ["user"]

  defp allowed_types(_setting, _kind), do: []

  defp resolve_types(peer, space, fields, types) do
    targets = fields.content |> named_here() |> targets(space.id, types)

    if length(targets) > @max_targets do
      refuse(peer, space, targets, :too_many_targets)
    else
      limit(peer, space, fields.author_key, targets)
    end
  end

  # The wake limit first: agents it leaves out must not use up the
  # notifications of the people. One clock reading, so what is given back goes
  # to the window it was taken from.
  defp limit(peer, space, author_key, targets) do
    now = System.system_time(:millisecond)
    {agents, people} = Enum.split_with(targets, &(&1.participant_type == "agent"))

    agents =
      if agents == [] or MentionLimit.take_wakes(space.id, length(agents), now) == :ok,
        do: agents,
        else: refuse(peer, space, agents, :wake_limit)

    with [_ | _] = allowed <- people ++ agents,
         {:error, reason} <- MentionLimit.take(peer.id, author_key, length(allowed), now) do
      if agents != [], do: MentionLimit.return_wakes(space.id, length(agents), now)
      refuse(peer, space, allowed, reason)
    else
      [] -> []
      :ok -> people ++ agents
    end
  end

  defp refuse(peer, space, targets, reason) do
    Logger.warning(
      "[federation] inbound mentions not notified peer_id=#{peer.id} space_id=#{space.id} " <>
        "targets=#{length(targets)} reason=#{reason}"
    )

    []
  end

  # The names in tokens of the shape `<name> (via <label>)`.
  defp named_here(content) do
    {tokens, _legacy} = AttentionRouter.extract_bracketed_tokens(content)

    tokens
    |> Enum.map(&token_key/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  The name a token of the shape `<name> (via <label>)` means, in the form
  `name_key/1` gives; nil for any other token. The first group is greedy, so
  the split is at the last `" (via "`.
  """
  @spec token_key(String.t()) :: String.t() | nil
  def token_key(token) do
    case Regex.run(~r/\A(.+) \(via (.+)\)\z/su, token) do
      [_, name, _label] -> key(name)
      nil -> nil
    end
  end

  @doc "The form in which a participant's display name is compared with a token's."
  @spec name_key(String.t()) :: String.t()
  def name_key(display_name), do: display_name |> Ingest.author_name() |> key()

  defp targets([], _space_id, _types), do: []

  # The one participant each name means, if its type may be notified. The
  # match is counted before the type filters (see the moduledoc).
  defp targets(names, space_id, types) do
    by_name = by_name(space_id, types)
    for name <- names, participant = by_name[name], do: participant
  end

  @doc """
  Every participant of the channel a mention can mean, by the downcased name it
  has to use, when only `types` (`"user"`, `"agent"`) may be notified.
  `MentionList` offers the other install exactly these.
  """
  @spec by_name(String.t(), [String.t()]) :: %{String.t() => Participant.t()}
  def by_name(_space_id, []), do: %{}

  def by_name(space_id, types) do
    named = space_id |> candidates() |> Enum.group_by(&name_key(&1.display_name))

    for {name, [%Participant{participant_type: type} = participant]} <- named,
        type in types,
        type == "user" or AttentionRouter.mention_roster_ok?(participant),
        into: %{},
        do: {name, participant}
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

  @answer_minutes 30
  @answer_messages 200

  @doc """
  True when a peer's message in this shared channel named the agent
  `participant_id` in the last #{@answer_minutes} minutes, so what it writes
  now may be the answer. Looks at the newest #{@answer_messages} messages, and
  only in a channel that is shared.
  """
  @spec answering?(String.t(), String.t() | nil) :: boolean()
  def answering?(_space_id, nil), do: false

  def answering?(space_id, participant_id) do
    case SharedSpaces.get_by_local_space(space_id) do
      %SharedSpace{status: "active"} -> named_recently?(space_id, participant_id)
      _not_shared -> false
    end
  end

  defp named_recently?(space_id, participant_id) do
    since = DateTime.add(DateTime.utc_now(), -@answer_minutes, :minute)

    newest =
      from(m in Message,
        where: m.space_id == ^space_id,
        order_by: [desc: m.id],
        limit: @answer_messages,
        select: %{metadata: m.metadata, inserted_at: m.inserted_at}
      )

    from(m in subquery(newest),
      where: m.inserted_at >= ^since,
      where: fragment("?->>'source' = 'federation_inbound'", m.metadata),
      where: fragment("jsonb_exists(?->'peer_mentions', ?)", m.metadata, ^participant_id)
    )
    |> Repo.exists?()
  end

  defp key(name), do: name |> String.trim() |> String.downcase()
end
