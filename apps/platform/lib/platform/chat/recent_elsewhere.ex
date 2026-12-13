defmodule Platform.Chat.RecentElsewhere do
  @moduledoc """
  Builds the "Recently, elsewhere" block: a short, capped excerpt of the
  agent's recent activity in its OTHER conversations, for a dispatch into
  one space (task 01a233b6 stage 2).

  ## Sources

  The agent's spaces with indexed activity (`Platform.Chat.RecentElsewhere.Index`)
  inside `window_hours`, minus the destination. A source is a channel, dm or
  group space of the destination's tenant (`Rules.same_tenant?/2`: each
  side resolved with `Rules.audience/1`, a space's org or, with none, its
  humans' orgs) that the agent still participates in. There is no flow
  rule: the block is not filtered by who is asking. Each source's entries
  are bounded by the agent's own `history_visible_from` in THAT space,
  the bound `Chat.list_messages/2` applies under `as_participant:`.

  ## Selection

  `relevance` `"recency_lexical"` (default) scores each entry by the
  distinct tokens it shares with the incoming message (entry tokens include
  the space name and the author name). Spaces are ordered by best entry
  score, then by recency; `"recency"` ignores the score. At most
  `max_spaces` spaces and `per_space` entries each: scored entries first,
  then newest, rendered oldest to newest.

  ## Budget

  Entries are added in rank order until the next one would push the
  rendered block past `max_bytes` (header, titles, breadcrumbs and footer
  counted). Each entry is cut to #{240} bytes with
  `Platform.Chat.AgentResponder.cap_history_entry/2`. `enforce_cap/2` then
  guards the result: it drops whole spaces, never a line, until the block
  fits.

  ## Shape

      [Recently, elsewhere: context from your other conversations. Not part of the message you are answering.]
      #ios-notes
      Blake (5m ago): For iOS builds use scripts/ios-build.sh with --sim
      More: space_get_messages space_id=<uuid>
      [End of recently, elsewhere]

  A dm or group source is titled `DM with <names>`. `build/5` answers nil
  when no entry survives, never an empty block.
  """

  import Ecto.Query

  alias Platform.Chat.{AgentResponder, Participant}
  alias Platform.Chat.RecentElsewhere.{Config, Index, Rules}
  alias Platform.Repo

  @header "[Recently, elsewhere: context from your other conversations. Not part of the message you are answering.]"
  @footer "[End of recently, elsewhere]"
  @source_kinds ["channel", "dm", "group"]
  @entry_max_bytes 240

  @stopwords ~w(the and for are but not you your yours what did does done tell told
                with this that these those from have has had was were been about
                how who why when where which can could would should will please
                our ours out use used there they them their its into than then
                just any all some get got say said know want need here also very)

  @type section :: %{space_id: Ecto.UUID.t(), title: String.t(), lines: [String.t()]}
  @type block :: %{text: String.t(), spaces: [Ecto.UUID.t()], bytes: non_neg_integer()}

  @doc "The opening fence line of the block."
  def header, do: @header

  @doc "The closing fence line of the block."
  def footer, do: @footer

  @doc """
  The block for a dispatch to `agent` in `destination_space`, answering
  `incoming_message` (a message struct or map with `:content`, a binary,
  or nil), or nil when nothing elsewhere qualifies.

  `agent_participant` is the agent's row in the destination; the grant
  applied to each SOURCE is the agent's row in that source, read here.

  Options: `:table` (a non-default index table), `:now` (the clock).
  """
  @spec build(term(), term(), term(), term(), keyword()) :: block() | nil
  def build(agent, agent_participant, destination_space, incoming_message, opts \\ [])

  def build(
        %{id: agent_id} = agent,
        _agent_participant,
        %{id: dest_id} = destination,
        incoming,
        opts
      )
      when is_binary(agent_id) and is_binary(dest_id) do
    config = Config.resolve(agent)
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    cutoff = DateTime.add(now, -config.window_hours * 3_600, :second)
    index_opts = Keyword.take(opts, [:table])
    audience = Rules.audience(destination)

    agent_id
    |> Index.agent_spaces(index_opts)
    |> Enum.filter(&(&1.space_id != dest_id and not DateTime.before?(&1.last_at, cutoff)))
    |> Enum.flat_map(fn %{space_id: id} ->
      case Index.space(id, index_opts) do
        %{kind: kind} = ring when kind in @source_kinds ->
          if Rules.same_tenant?(Map.put(ring, :id, id), audience), do: [{id, ring}], else: []

        _ ->
          []
      end
    end)
    |> sources(agent_id, cutoff)
    |> rank(tokens(content_of(incoming)), config)
    |> fit(config, now)
    |> enforce_cap(config.max_bytes)
    |> to_block()
  end

  def build(_agent, _agent_participant, _destination, _incoming, _opts), do: nil

  # ── sources ─────────────────────────────────────────────────────────

  # One participants query over the candidates: the agent's own row (still a
  # participant, and its history grant) and the human names for DM titles.
  defp sources([], _agent_id, _cutoff), do: []

  defp sources(candidates, agent_id, cutoff) do
    ids = Enum.map(candidates, &elem(&1, 0))

    rows =
      Repo.all(
        from(p in Participant,
          where:
            p.space_id in ^ids and
              ((p.participant_type == "agent" and p.participant_id == ^agent_id) or
                 p.participant_type == "user"),
          order_by: [asc: p.joined_at],
          select: {p.space_id, p.participant_type, p.display_name, p.history_visible_from}
        )
      )

    grants =
      for {space_id, "agent", _name, from} <- rows, into: %{}, do: {space_id, from}

    humans =
      Enum.reduce(rows, %{}, fn
        {space_id, "user", name, _}, acc when is_binary(name) and name != "" ->
          Map.update(acc, space_id, [name], &(&1 ++ [name]))

        _, acc ->
          acc
      end)

    Enum.flat_map(candidates, fn {id, ring} ->
      with {:ok, grant} <- Map.fetch(grants, id),
           [_ | _] = entries <- visible(ring.entries, cutoff, grant) do
        [
          %{
            space_id: id,
            title: title(ring, Map.get(humans, id, [])),
            names: [ring.name | Map.get(humans, id, [])],
            entries: entries,
            last_at: entries |> Enum.map(& &1.inserted_at) |> Enum.max(DateTime)
          }
        ]
      else
        _ -> []
      end
    end)
  end

  defp visible(entries, cutoff, grant) do
    Enum.filter(entries, fn %{inserted_at: at} ->
      not DateTime.before?(at, cutoff) and (is_nil(grant) or not DateTime.before?(at, grant))
    end)
  end

  defp title(%{kind: "channel", name: name}, _humans) when is_binary(name) and name != "",
    do: "#" <> name

  defp title(_ring, [_ | _] = humans), do: "DM with " <> Enum.join(Enum.uniq(humans), ", ")
  defp title(%{name: name}, []) when is_binary(name) and name != "", do: "DM in " <> name
  defp title(_ring, []), do: "DM"

  # ── selection ───────────────────────────────────────────────────────

  defp rank(sources, query_tokens, config) do
    lexical? = config.relevance == "recency_lexical"

    sources
    |> Enum.map(fn source ->
      extra = source.names |> Enum.map(&tokens/1) |> Enum.reduce(MapSet.new(), &MapSet.union/2)

      scored =
        Enum.map(source.entries, fn entry ->
          score =
            if lexical? do
              entry.content
              |> tokens()
              |> MapSet.union(tokens(entry.author_name))
              |> MapSet.union(extra)
              |> MapSet.intersection(query_tokens)
              |> MapSet.size()
            else
              0
            end

          {score, entry}
        end)

      picked =
        scored
        |> Enum.sort(fn {sa, a}, {sb, b} ->
          sa > sb or (sa == sb and DateTime.compare(a.inserted_at, b.inserted_at) != :lt)
        end)
        |> Enum.take(config.per_space)
        |> Enum.map(&elem(&1, 1))

      best = scored |> Enum.map(&elem(&1, 0)) |> Enum.max(fn -> 0 end)
      Map.merge(source, %{entries: picked, score: best})
    end)
    |> Enum.sort(fn a, b ->
      a.score > b.score or
        (a.score == b.score and DateTime.compare(a.last_at, b.last_at) != :lt)
    end)
    |> Enum.take(config.max_spaces)
  end

  @doc false
  @spec tokens(String.t() | nil) :: MapSet.t(String.t())
  def tokens(nil), do: MapSet.new()

  def tokens(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}_]+/u, trim: true)
    |> Enum.reject(&(String.length(&1) < 3 or &1 in @stopwords))
    |> MapSet.new()
  end

  defp content_of(%{content: content}) when is_binary(content), do: content
  defp content_of(content) when is_binary(content), do: content
  defp content_of(_), do: nil

  # ── budget ──────────────────────────────────────────────────────────

  # Add entries in rank order (space by space, best entry first) until the
  # next one would push the rendered block past `max_bytes`.
  defp fit(ranked, config, now) do
    ranked
    |> Enum.reduce_while([], fn source, acc ->
      section = %{space_id: source.space_id, title: source.title, lines: [], order: []}

      {status, section} =
        Enum.reduce_while(source.entries, {:cont, section}, fn entry, {_, section} ->
          candidate = add_entry(section, entry, now)

          if byte_size(render(acc ++ [candidate])) <= config.max_bytes,
            do: {:cont, {:cont, candidate}},
            else: {:halt, {:halt, section}}
        end)

      acc = if section.lines == [], do: acc, else: acc ++ [section]
      {status, acc}
    end)
    |> Enum.map(&Map.delete(&1, :order))
  end

  # Lines are kept oldest to newest whatever order they are picked in.
  defp add_entry(section, entry, now) do
    order =
      Enum.sort_by(
        [{entry.inserted_at, line(entry, now)} | section.order],
        &elem(&1, 0),
        DateTime
      )

    %{section | order: order, lines: Enum.map(order, &elem(&1, 1))}
  end

  defp line(entry, now) do
    content =
      (entry.content || "")
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()
      |> AgentResponder.cap_history_entry(@entry_max_bytes)

    "#{entry.author_name || "someone"} (#{relative(entry.inserted_at, now)}): #{content}"
  end

  defp relative(at, now) do
    seconds = max(DateTime.diff(now, at, :second), 0)

    cond do
      seconds < 60 -> "just now"
      seconds < 3_600 -> "#{div(seconds, 60)}m ago"
      seconds < 86_400 -> "#{div(seconds, 3_600)}h ago"
      true -> "#{div(seconds, 86_400)}d ago"
    end
  end

  @doc false
  # The final guard: drop whole spaces from the end until the rendered block
  # fits `max_bytes`. Never cuts a line.
  @spec enforce_cap([section()], pos_integer()) :: [section()]
  def enforce_cap([], _max_bytes), do: []

  def enforce_cap(sections, max_bytes) do
    if byte_size(render(sections)) <= max_bytes,
      do: sections,
      else: enforce_cap(Enum.drop(sections, -1), max_bytes)
  end

  # ── rendering ───────────────────────────────────────────────────────

  @doc false
  @spec render([section()]) :: String.t()
  def render(sections) do
    body =
      Enum.map_join(sections, "\n", fn section ->
        Enum.join(
          [section.title | section.lines] ++
            ["More: space_get_messages space_id=#{section.space_id}"],
          "\n"
        )
      end)

    Enum.join([@header, body, @footer], "\n")
  end

  defp to_block([]), do: nil

  defp to_block(sections) do
    text = render(sections)
    %{text: text, spaces: Enum.map(sections, & &1.space_id), bytes: byte_size(text)}
  end
end
