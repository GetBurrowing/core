defmodule Platform.Federation.Peers.MentionNames do
  @moduledoc """
  How a person sees the mentions in a peer install's message.

  Such a message is stored with every `@[` escaped to the fullwidth
  `＠[` (`ExternalContent.escape_mentions/1`), so its text can never notify
  anybody. Whom it did notify is in its metadata, written once by the ingest:
  `"peer_mentions"`, the `chat_participants` ids, and `"peer_mention_names"`,
  the name each was meant by (`InboundMentions.name_key/1`). A message from
  before the second key is matched by the participants' present names.

  `reader/2` answers for one token. A token that notified somebody is
  `{:mention, name}` with that participant's name as it is now. Any other is
  `{:text, text}`, the token with an ordinary at-sign and without brackets.

  This only reads. Nothing here resolves a name to a participant, notifies, or
  changes the stored text.
  """

  import Ecto.Query

  alias Platform.Chat.Participant
  alias Platform.Federation.Peers.InboundMentions
  alias Platform.Repo

  @type reader :: (String.t() -> {:mention, String.t()} | {:text, String.t()})

  @doc "A mention token as an ingested message stores it; the group is its text."
  def token_pattern, do: ~r/＠\[([^\[\]]+)\]/u

  @doc """
  The present names of the participants the messages with these metadata maps
  notified, by id. No query when there are none.
  """
  @spec names([map() | nil]) :: %{optional(String.t()) => String.t()}
  def names(metadata) do
    case metadata |> Enum.flat_map(&ids/1) |> Enum.uniq() do
      [] ->
        %{}

      ids ->
        from(p in Participant,
          where: p.id in ^ids and not is_nil(p.display_name),
          select: {p.id, p.display_name}
        )
        |> Repo.all()
        |> Map.new()
    end
  end

  @doc "Answers for the tokens of the message with this metadata; `names` as in `names/1`."
  @spec reader(map(), %{optional(String.t()) => String.t()}) :: reader()
  def reader(metadata, names) do
    by_key = by_key(metadata, names)

    fn token ->
      case Map.get(by_key, InboundMentions.token_key(token)) do
        nil -> {:text, "@" <> token}
        name -> {:mention, name}
      end
    end
  end

  @doc "`text` with every token as plain text, behind the at-sign `at`."
  @spec plain(String.t(), reader(), String.t()) :: String.t()
  def plain(text, reader, at \\ "@") do
    Regex.replace(token_pattern(), text, fn _whole, token ->
      case reader.(token) do
        {:mention, name} -> at <> name
        {:text, "@" <> rest} -> at <> rest
      end
    end)
  end

  defp by_key(metadata, names) do
    present = for id <- ids(metadata), name = names[id], String.trim(name) != "", do: {id, name}

    case metadata do
      %{"peer_mention_names" => %{} = meant} ->
        present = Map.new(present)
        for {key, id} <- meant, name = present[id], into: %{}, do: {key, name}

      _ ->
        Map.new(present, fn {_id, name} -> {InboundMentions.name_key(name), name} end)
    end
  end

  defp ids(%{"source" => "federation_inbound", "peer_mentions" => ids}) when is_list(ids),
    do: Enum.filter(ids, &Platform.UUID.valid?/1)

  defp ids(_metadata), do: []
end
