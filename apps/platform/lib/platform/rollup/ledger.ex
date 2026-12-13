defmodule Platform.Rollup.Ledger do
  @moduledoc """
  A location's literal record of what it pushed to headquarters (ADR 0062,
  task 01a23287 stage 3): one `rollup_sent_batches` row per push attempt,
  holding the exact bytes POSTed (gzipped), the cursor window, the item
  count and the outcome. Rows are kept 90 days (`purge/1`).

  `export/1` writes the ledger back out in the documented
  `burrow-rollup-feed` v1 format: each batch's bytes are the feed v1 JSON
  Lines that went over the wire, unchanged, so the export of a batch is
  byte-equal to what was POSTed (`ledger_test.exs`).

  The ledger is also how the feed knows what was SENT (`sent_item_ids/0`):
  a newly set limit then retracts only items headquarters actually holds.
  """

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Rollup.SentBatch

  @retention_days 90

  @doc "How long a ledger row is kept, in days."
  @spec retention_days() :: pos_integer()
  def retention_days, do: @retention_days

  @doc """
  Record one push attempt. `attrs`: `:body` (iodata, the bytes POSTed; nil
  for `not_sending`), `:outcome`, `:cursor_from`, `:cursor_to`,
  `:item_count`, optional `:sent_at`.
  """
  @spec record(map()) :: {:ok, SentBatch.t()} | {:error, term()}
  def record(attrs) do
    outcome = Map.fetch!(attrs, :outcome)
    true = outcome in SentBatch.outcomes()

    body_gz =
      case Map.get(attrs, :body) do
        nil -> nil
        body -> :zlib.gzip(IO.iodata_to_binary(body))
      end

    Repo.insert(%SentBatch{
      sent_at: Map.get(attrs, :sent_at) || DateTime.utc_now(),
      cursor_from: Map.get(attrs, :cursor_from),
      cursor_to: Map.get(attrs, :cursor_to),
      item_count: Map.get(attrs, :item_count, 0),
      outcome: outcome,
      body_gz: body_gz
    })
  end

  @doc """
  Record `not_sending` unless the newest row already says so: one row marks
  the moment a location stopped sending, not one per tick.
  """
  @spec record_not_sending() :: :ok
  def record_not_sending do
    case latest() do
      %SentBatch{outcome: "not_sending"} -> :ok
      _ -> with({:ok, _} <- record(%{outcome: "not_sending"}), do: :ok)
    end
  end

  @doc "The newest row, or nil."
  @spec latest() :: SentBatch.t() | nil
  def latest do
    from(b in SentBatch, order_by: [desc: b.sent_at, desc: b.id], limit: 1)
    |> Repo.one()
  end

  @doc """
  The cursor the next push starts from: the `cursor_to` of the newest
  ACCEPTED batch, or nil (the whole history) when none was accepted.
  """
  @spec cursor() :: DateTime.t() | nil
  def cursor do
    from(b in SentBatch,
      where: b.outcome == "accepted",
      order_by: [desc: b.cursor_to, desc: b.id],
      limit: 1,
      select: b.cursor_to
    )
    |> Repo.one()
  end

  @doc "Rows newest first (without bodies), at most `limit`."
  @spec list(pos_integer()) :: [SentBatch.t()]
  def list(limit \\ 50) do
    from(b in SentBatch,
      order_by: [desc: b.sent_at, desc: b.id],
      limit: ^limit,
      select: struct(b, [:id, :sent_at, :cursor_from, :cursor_to, :item_count, :outcome])
    )
    |> Repo.all()
  end

  @doc """
  The bytes a batch POSTed, exactly: feed v1 JSON Lines. `target` is a
  batch, its id, or `:all` for every accepted batch, oldest first, one
  after another (each batch keeps its own header line).
  """
  @spec export(SentBatch.t() | binary() | :all) :: {:ok, binary()} | {:error, :not_found}
  def export(%SentBatch{body_gz: nil}), do: {:error, :not_found}
  def export(%SentBatch{body_gz: gz}), do: {:ok, :zlib.gunzip(gz)}

  def export(:all) do
    bodies =
      from(b in SentBatch,
        where: b.outcome == "accepted" and not is_nil(b.body_gz),
        order_by: [asc: b.sent_at, asc: b.id],
        select: b.body_gz
      )
      |> Repo.all()
      |> Enum.map(&:zlib.gunzip/1)

    {:ok, IO.iodata_to_binary(bodies)}
  end

  def export(id) when is_binary(id) do
    case Platform.UUID.cast(id) do
      {:ok, uuid} ->
        case Repo.get(SentBatch, uuid) do
          nil -> {:error, :not_found}
          batch -> export(batch)
        end

      :error ->
        {:error, :not_found}
    end
  end

  @doc """
  Every item id headquarters accepted, read back from the accepted batches'
  bodies. Tombstoned ids drop out again. Used to narrow a new limit's
  tombstones to what was actually sent.
  """
  @spec sent_item_ids() :: MapSet.t()
  def sent_item_ids do
    from(b in SentBatch,
      where: b.outcome == "accepted" and not is_nil(b.body_gz),
      order_by: [asc: b.sent_at, asc: b.id],
      select: b.body_gz
    )
    |> Repo.all()
    |> Enum.reduce(MapSet.new(), fn gz, acc ->
      gz
      |> :zlib.gunzip()
      |> String.split("\n", trim: true)
      |> Enum.drop(1)
      |> Enum.reduce(acc, &fold_item/2)
    end)
  end

  defp fold_item(line, acc) do
    case Jason.decode(line) do
      {:ok, %{"kind" => "tombstone", "id" => id}} -> MapSet.delete(acc, id)
      {:ok, %{"id" => id}} when is_binary(id) -> MapSet.put(acc, id)
      _ -> acc
    end
  end

  @doc "Delete rows older than the retention window. Returns the count deleted."
  @spec purge(DateTime.t()) :: non_neg_integer()
  def purge(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@retention_days * 86_400, :second)
    {count, _} = Repo.delete_all(from(b in SentBatch, where: b.sent_at < ^cutoff))
    count
  end
end
