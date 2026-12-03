defmodule Platform.Rollup.Intake do
  @moduledoc """
  Headquarters' intake of the feeds its locations push (ADR 0062, task
  01a23287 stage 3; the format is `docs/federation/rollup-feed-v1.md`).

  The data rests with the customer: a location pushes to its OWN
  headquarters install, and headquarters stores what arrives in its own
  database. The vendor is not in this path.

  ## Who may push

  `authenticate/1` hashes the presented `brf_` bearer (sha256, lower-case
  hex) and compares it, in constant time, against every
  `children[].feed_token_sha256` of the parent link answer
  (`Platform.Rollup.Link.state/0`). A match on a `linked` child is that
  child; a match on an `unlinked` child is `{:unlinked, install_id}` (410); anything else,
  including a token of another headquarters' child, is `:unauthorized`
  (401). This install never holds a location's plaintext token.

  ## What a batch does (`ingest/3`, one transaction)

    * item lines (`page`, `journal_entry`, `message`) are upserted into
      `rollup_feed_items`, unique per (child, item id), replaced only when
      the item's `updated_at` moves forward, so a replayed batch is a no-op;
    * `tombstone` lines DELETE the matching items at once;
    * every limit in the header DELETES the matching items at once (a space
      limit: that space's items; a category limit: every item of that kind)
      and the header's limits replace the child's `rollup_child_limits`;
    * every rolled-up section that drew on a deleted item is deleted in the
      same transaction (`Platform.Rollup.Entries.remove_items/2`, stage 4),
      with no curator call;
    * the child's `last_received_at` and last three outcomes are recorded
      (`rollup_children`).

  Raw items are purged after `config :platform, :rollup_raw_retention_days`
  (default 90) by `purge/1` (`Platform.Rollup.Sweeper`).
  """

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Rollup.{Child, ChildLimit, Entries, FeedItem, Link}

  @item_kinds ~w(page journal_entry message)
  @limit_kinds %{"messages" => "message", "journal" => "journal_entry", "pages" => "page"}
  @default_retention_days 90
  @recent 3

  @type child :: %{required(String.t()) => term()}

  @doc """
  Resolve a presented bearer to a child of this headquarters install:
  `{:ok, child_row}`, `{:error, {:unlinked, install_id}}` or
  `{:error, :unauthorized}`.
  """
  @spec authenticate(String.t() | nil) ::
          {:ok, child()} | {:error, :unauthorized | {:unlinked, String.t()}}
  def authenticate(token) when is_binary(token) and token != "" do
    presented = :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)

    match =
      case Link.state() do
        {:parent, %{"children" => children}} when is_list(children) ->
          Enum.reduce(children, nil, fn child, found ->
            expected = child["feed_token_sha256"]

            if is_binary(expected) and byte_size(expected) == byte_size(presented) and
                 Plug.Crypto.secure_compare(expected, presented),
               do: found || child,
               else: found
          end)

        _ ->
          nil
      end

    case match do
      %{"status" => "linked", "install_id" => id} = child when is_binary(id) -> {:ok, child}
      %{"install_id" => id} when is_binary(id) -> {:error, {:unlinked, id}}
      _ -> {:error, :unauthorized}
    end
  end

  def authenticate(_), do: {:error, :unauthorized}

  @doc """
  Store one pushed batch (feed v1 JSON Lines) from `child_install_id`.
  Returns `{:ok, %{items: n, deleted: n}}` or `{:error, :malformed}`; a
  malformed batch changes nothing but the child's outcome history.
  """
  @spec ingest(String.t(), binary(), DateTime.t()) ::
          {:ok, %{items: non_neg_integer(), deleted: non_neg_integer()}} | {:error, :malformed}
  def ingest(child_install_id, body, now \\ DateTime.utc_now()) when is_binary(body) do
    case parse(body) do
      {:ok, header, items} ->
        {:ok, result} =
          Repo.transaction(fn ->
            upserted = upsert_items(child_install_id, items, now)
            tombstoned = delete_tombstoned(child_install_id, items)
            limited = apply_limits(child_install_id, header["limits"] || [], now)
            # Stage 4: what a location withdrew leaves the rolled-up entries
            # here and now, without the curator.
            _ = Entries.remove_items(child_install_id, Enum.uniq(tombstoned ++ limited))
            record_outcome!(child_install_id, "accepted", now, received?: true)
            %{items: upserted, deleted: length(tombstoned) + length(limited)}
          end)

        {:ok, result}

      :error ->
        record_outcome(child_install_id, "malformed", now)
        {:error, :malformed}
    end
  end

  @doc "Record a refused batch's outcome for a known child (e.g. `\"unlinked\"`)."
  @spec record_outcome(String.t(), String.t(), DateTime.t()) :: :ok
  def record_outcome(child_install_id, outcome, now \\ DateTime.utc_now()) do
    record_outcome!(child_install_id, outcome, now, received?: false)
    :ok
  end

  @doc "The per-child intake record, or nil."
  @spec child(String.t()) :: Child.t() | nil
  def child(child_install_id), do: Repo.get(Child, child_install_id)

  @doc "The limits a child declared in its last header."
  @spec child_limits(String.t()) :: [ChildLimit.t()]
  def child_limits(child_install_id) do
    from(l in ChildLimit,
      where: l.child_install_id == ^child_install_id,
      order_by: [asc: l.category, asc: l.target_id]
    )
    |> Repo.all()
  end

  @doc "How long raw items are kept, in days."
  @spec retention_days() :: pos_integer()
  def retention_days,
    do: Application.get_env(:platform, :rollup_raw_retention_days, @default_retention_days)

  @doc "Delete raw items received before the retention window. Returns the count."
  @spec purge(DateTime.t()) :: non_neg_integer()
  def purge(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -retention_days() * 86_400, :second)
    {count, _} = Repo.delete_all(from(f in FeedItem, where: f.received_at < ^cutoff))
    count
  end

  # ── Parse ───────────────────────────────────────────────────────────────

  defp parse(body) do
    with [header_line | item_lines] <- String.split(body, "\n", trim: true),
         {:ok, %{"format" => "burrow-rollup-feed", "version" => 1} = header} <-
           Jason.decode(header_line),
         true <- valid_limits?(header["limits"]),
         {:ok, items} <- parse_items(item_lines) do
      {:ok, header, items}
    else
      _ -> :error
    end
  end

  defp parse_items(lines) do
    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, %{"kind" => kind, "id" => id} = item}
        when kind in ["tombstone" | @item_kinds] and is_binary(id) and id != "" ->
          {:cont, {:ok, [item | acc]}}

        _ ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      :error -> :error
    end
  end

  defp valid_limits?(nil), do: true

  defp valid_limits?(limits) when is_list(limits) do
    Enum.all?(limits, fn
      %{"category" => "space", "target_id" => id} when is_binary(id) -> true
      %{"category" => category} when is_map_key(@limit_kinds, category) -> true
      _ -> false
    end)
  end

  defp valid_limits?(_), do: false

  # ── Store ───────────────────────────────────────────────────────────────

  defp upsert_items(child_install_id, items, now) do
    rows =
      for %{"kind" => kind} = item <- items, kind in @item_kinds do
        %{
          id: Platform.Types.UUIDv7.generate(),
          child_install_id: child_install_id,
          item_id: item["id"],
          kind: kind,
          source_path: string(item["source_path"]),
          space_id: space_id(item),
          title: string(item["title"]),
          body: string(item["body"]),
          author_name: item |> Map.get("author") |> author_name(),
          url: string(item["url"]),
          item_created_at: timestamp(item["created_at"]),
          updated_at: timestamp(item["updated_at"]) || now,
          received_at: now
        }
      end
      |> Enum.uniq_by(& &1.item_id)

    on_conflict =
      from(f in FeedItem,
        where: fragment("EXCLUDED.updated_at > ?", f.updated_at),
        update: [
          set: [
            kind: fragment("EXCLUDED.kind"),
            source_path: fragment("EXCLUDED.source_path"),
            space_id: fragment("EXCLUDED.space_id"),
            title: fragment("EXCLUDED.title"),
            body: fragment("EXCLUDED.body"),
            author_name: fragment("EXCLUDED.author_name"),
            url: fragment("EXCLUDED.url"),
            item_created_at: fragment("EXCLUDED.item_created_at"),
            updated_at: fragment("EXCLUDED.updated_at"),
            received_at: fragment("EXCLUDED.received_at")
          ]
        ]
      )

    rows
    |> Enum.chunk_every(500)
    |> Enum.reduce(0, fn chunk, total ->
      {count, _} =
        Repo.insert_all(FeedItem, chunk,
          on_conflict: on_conflict,
          conflict_target: [:child_install_id, :item_id]
        )

      total + count
    end)
  end

  defp delete_tombstoned(child_install_id, items) do
    case for(%{"kind" => "tombstone", "id" => id} <- items, do: id) do
      [] ->
        []

      ids ->
        {_count, deleted} =
          Repo.delete_all(
            from(f in FeedItem,
              where: f.child_install_id == ^child_install_id and f.item_id in ^ids,
              select: f.item_id
            )
          )

        deleted
    end
  end

  defp apply_limits(child_install_id, limits, now) do
    deleted =
      Enum.flat_map(limits, fn limit ->
        {_count, ids} =
          FeedItem
          |> where([f], f.child_install_id == ^child_install_id)
          |> limit_scope(limit)
          |> select([f], f.item_id)
          |> Repo.delete_all()

        ids
      end)

    Repo.delete_all(from(l in ChildLimit, where: l.child_install_id == ^child_install_id))

    rows =
      Enum.map(limits, fn limit ->
        %{
          id: Platform.Types.UUIDv7.generate(),
          child_install_id: child_install_id,
          category: limit["category"],
          target_id: string(limit["target_id"]),
          set_by: limit |> Map.get("set_by") |> author_name(),
          set_at: timestamp(limit["set_at"]),
          inserted_at: now,
          updated_at: now
        }
      end)

    if rows != [], do: Repo.insert_all(ChildLimit, rows)
    deleted
  end

  defp limit_scope(query, %{"category" => "space", "target_id" => id}),
    do: where(query, [f], f.space_id == ^id)

  defp limit_scope(query, %{"category" => category}) do
    kind = Map.fetch!(@limit_kinds, category)
    where(query, [f], f.kind == ^kind)
  end

  defp record_outcome!(child_install_id, outcome, now, received?: received?) do
    existing = Repo.get(Child, child_install_id)
    entry = %{"outcome" => outcome, "at" => DateTime.to_iso8601(now)}
    recent = Enum.take([entry | (existing && existing.recent_outcomes) || []], @recent)

    case existing do
      nil ->
        Repo.insert!(%Child{
          child_install_id: child_install_id,
          last_received_at: if(received?, do: now),
          recent_outcomes: recent
        })

      %Child{} = child ->
        changes = %{recent_outcomes: recent}
        changes = if received?, do: Map.put(changes, :last_received_at, now), else: changes
        child |> Ecto.Changeset.change(changes) |> Repo.update!()
    end
  end

  defp space_id(%{"space" => %{"id" => id}}) when is_binary(id), do: id
  defp space_id(_), do: nil

  defp author_name(%{"display_name" => name}) when is_binary(name), do: name
  defp author_name(_), do: nil

  defp string(value) when is_binary(value), do: value
  defp string(_), do: nil

  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, %DateTime{microsecond: {us, _}} = dt, _offset} -> %{dt | microsecond: {us, 6}}
      _ -> nil
    end
  end

  defp timestamp(_), do: nil
end
