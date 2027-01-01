defmodule Platform.Analytics.UsageReport do
  @moduledoc """
  Ingest of one usage report, reached through
  `Platform.Analytics.record_usage_report/2` (task 01a2acfd stage 2).

  ## Running totals are differenced

  The Claude Code hook (`scripts/agent-hooks/claude-code-dispatch-usage.py`)
  sums the WHOLE transcript on every Stop, so each of its reports is the
  session's running total. Storing each one as sent counts the session again
  on every report. A report is a RUNNING TOTAL when it arrives over HTTP and
  either carries `"running_total": true`, or carries no `"running_total"` key
  at all and has `metadata.harness == "claude-code"` (the hook before this
  fix). Everything else over HTTP, including `"running_total": false`, is
  stored as sent. Nothing that arrives over the runtime channel is ever
  differenced: dsh and pi send per-turn values there. A channel report marked
  `running_total: true` is stored as sent, with one warning.

  ## The base is the last REPORTED total, never a sum of rows

  One base per exact `session_key` (string equality: a helper's
  `"<session>:<agent>"` key and its main session's key are independent). The
  base is the NEWEST row with that key (by `inserted_at`, then `id`) among
  rows that came from running totals: rows whose metadata has
  `"reported_total"`, or whose `metadata.harness` is `"claude-code"`. If that
  row has `reported_total`, that is the base. A row from before this fix has
  none, but it IS a running total, so its own columns and metadata counters
  are the base, with `started_at` unknown. No such row: the base is zero.

  Every row written from a running total carries, under
  `metadata["reported_total"]`, the report's full top-level totals (four token
  fields, `turns`, `client_tool_calls`, `wall_ms`, `started_at`), written by
  the server. A client-sent `reported_total` is discarded on every path, as
  are the other server-owned keys `catch_up`, `covers_from`,
  `covers_from_unknown` and `running_total_restart`.

  ## Segments

  A report may carry `"segments"`: runs of consecutive turns with the same
  `(task_id, stage_id, model)`, whose values are CUMULATIVE over all models
  from the transcript start; the last equals the top level. Each segment
  writes one row holding, per field, `max(0, segment - max(base, previous
  segment))`, under its own task, stage and model, so each row is priced by
  its own model. A list longer than #{100} entries, one that decreases in any
  field, or one whose last entry differs from the top level is refused with
  an error on `:segments`. A report without segments is one segment with the
  top-level task, stage and model. Every difference zero writes nothing
  (`{:ok, []}`).

  A differenced row drops any client-sent `cost_usd` (it priced the whole
  total): a model the pricing table covers is priced by the changeset, any
  other model is stored at 0.0.

  ## Late reports and restarts

  When any of the four token totals is below the base: if `started_at` is
  known on both sides and equal, the report is an older one arriving late and
  writes nothing (one info line). Otherwise the session started over: the
  segments are walked against zero, the rows carry
  `"running_total_restart": true` (and no catch-up mark), and one warning
  names the session. The next report is differenced against the new, smaller `reported_total`.
  KNOWN LIMIT: the hook before this fix sends no `started_at`, so a late
  report from it is taken as a restart and counted again.

  ## Catch-up and rows that do not fit a column

  When the base row is older than #{div(86_400, 3600)} hours (application config
  `:platform, #{inspect(__MODULE__)}, catch_up_after_seconds:` overrides it),
  or there is no base row and `started_at` is older than that, every row
  written carries `"catch_up": true` and `"covers_from"` (the base row's
  `inserted_at`, or `started_at`). `inserted_at` stays the storing time. A
  catch-up row whose values do not fit the integer columns is SPLIT into
  `ceil(max(field, total_tokens) / 2_147_483_647)` rows with each field
  divided evenly (remainder on the last). A first-ever report (no base row)
  whose difference does not fit is treated as catch-up too, with
  `"covers_from_unknown": true` when `started_at` is unknown, because refusing
  it would refuse every later report of that session as well. Anything else
  that does not fit (a difference from a recent base, or a restart) is refused
  with the changeset error naming the field, and a warning names the session.

  ## Concurrency

  The base read and every insert run in one transaction that first takes
  `pg_advisory_xact_lock(hashtextextended("agent_usage_events:" <> session_key, 0))`,
  so two copies of one report never both difference against the same base.
  The base query has no index on `session_key` (a sequential scan, accepted by
  the architect on 1 Jan 2027; an index is a migration).
  """

  import Ecto.Changeset
  import Ecto.Query

  require Logger

  alias Platform.Analytics.UsageEvent
  alias Platform.Repo

  @token_fields ~w(input_tokens output_tokens cache_read_tokens cache_write_tokens)
  @counter_fields ~w(turns client_tool_calls wall_ms)
  @value_fields @token_fields ++ @counter_fields
  @server_owned_metadata ~w(
    reported_total catch_up covers_from covers_from_unknown running_total_restart
  )
  @max_segments 100
  @int4_max 2_147_483_647
  @catch_up_after_seconds 86_400
  @lock_prefix "agent_usage_events:"

  @report_types %{
    input_tokens: :integer,
    output_tokens: :integer,
    cache_read_tokens: :integer,
    cache_write_tokens: :integer,
    started_at: :utc_datetime_usec,
    segments: {:array, :map}
  }

  @type result :: {:ok, [UsageEvent.t()]} | {:error, Ecto.Changeset.t()}

  @doc "See `Platform.Analytics.record_usage_report/2`."
  @spec record(map(), :http | :channel) :: result()
  def record(attrs, :channel) when is_map(attrs) do
    if Map.get(attrs, "running_total") == true do
      Logger.warning(
        "[UsageReport] channel usage_event marked running_total is stored as sent, " <>
          "never differenced: session_key=#{inspect(Map.get(attrs, "session_key"))}"
      )
    end

    attrs |> discard_server_owned() |> insert_one()
  end

  def record(attrs, :http) when is_map(attrs) do
    attrs = discard_server_owned(attrs)

    if running_total?(attrs), do: record_running_total(attrs), else: insert_one(attrs)
  end

  @doc "True when an HTTP report is a running total (see the moduledoc)."
  @spec running_total?(map()) :: boolean()
  def running_total?(attrs) do
    case Map.fetch(attrs, "running_total") do
      {:ok, marked} -> marked == true
      :error -> harness(attrs) == "claude-code"
    end
  end

  @doc false
  # The base query, public so a test can EXPLAIN ANALYZE it.
  def base_query(session_key) do
    from(e in UsageEvent,
      where: e.session_key == ^session_key,
      where:
        fragment("(?->'reported_total') IS NOT NULL", e.metadata) or
          fragment("?->>'harness' = 'claude-code'", e.metadata),
      order_by: [desc: e.inserted_at, desc: e.id],
      limit: 1
    )
  end

  # ── plain rows ──────────────────────────────────────────────────

  defp insert_one(attrs) do
    case %UsageEvent{} |> UsageEvent.changeset(attrs) |> Repo.insert() do
      {:ok, event} -> {:ok, [event]}
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp discard_server_owned(attrs) do
    case Map.get(attrs, "metadata") do
      %{} = metadata -> Map.put(attrs, "metadata", Map.drop(metadata, @server_owned_metadata))
      _ -> attrs
    end
  end

  defp harness(attrs) do
    case Map.get(attrs, "metadata") do
      %{"harness" => harness} -> harness
      _ -> nil
    end
  end

  # ── running totals ──────────────────────────────────────────────

  defp record_running_total(attrs) do
    session_key = Map.get(attrs, "session_key")

    with true <- is_binary(session_key) and session_key != "",
         {:ok, report} <- parse_report(attrs) do
      lock_key = @lock_prefix <> session_key

      Repo.transaction(fn ->
        Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [lock_key])

        base = load_base(session_key)

        case plan(report, base, session_key) do
          :late ->
            []

          {:write, rows} ->
            insert_all!(rows, session_key)
        end
      end)
    else
      # No usable key: the plain changeset refuses it with its own error.
      false -> insert_one(attrs)
      {:error, changeset} -> {:error, changeset}
    end
  end

  defp insert_all!(rows, session_key) do
    Enum.map(rows, fn row ->
      case %UsageEvent{} |> UsageEvent.changeset(row) |> Repo.insert() do
        {:ok, event} ->
          event

        {:error, changeset} ->
          Logger.warning(
            "[UsageReport] running total refused: session_key=#{inspect(session_key)} " <>
              "fields=#{inspect(Keyword.keys(changeset.errors))}"
          )

          Repo.rollback(changeset)
      end
    end)
  end

  # ── parsing ─────────────────────────────────────────────────────

  defp parse_report(attrs) do
    changeset = cast({%{}, @report_types}, attrs, Map.keys(@report_types))
    metadata = if is_map(attrs["metadata"]), do: attrs["metadata"], else: %{}

    top =
      @token_fields
      |> Map.new(fn f -> {f, get_field(changeset, String.to_existing_atom(f)) || 0} end)
      |> Map.merge(counters(metadata))

    with true <- changeset.valid?,
         {:ok, segments} <- parse_segments(changeset, attrs, metadata, top) do
      {:ok,
       %{
         attrs: attrs,
         metadata: metadata,
         top: top,
         started_at: get_field(changeset, :started_at),
         segments: segments
       }}
    else
      false -> {:error, changeset}
      {:error, message} -> {:error, add_error(changeset, :segments, message)}
    end
  end

  defp counter(value) when is_integer(value) and value >= 0, do: value
  defp counter(_), do: 0

  defp counters(metadata), do: Map.new(@counter_fields, &{&1, counter(metadata[&1])})

  defp parse_segments(changeset, attrs, metadata, top) do
    case get_field(changeset, :segments) do
      nil ->
        {:ok,
         [
           %{
             task_id: attrs["task_id"],
             stage_id: metadata["stage_id"],
             model: attrs["model"],
             values: top
           }
         ]}

      [] ->
        {:error, "must not be empty"}

      list when length(list) > @max_segments ->
        {:error, "must have at most #{@max_segments} entries"}

      list ->
        with {:ok, segments} <- collect_segments(list, attrs),
             :ok <- non_decreasing(segments),
             :ok <- last_equals_top(segments, top) do
          {:ok, segments}
        end
    end
  end

  defp collect_segments(list, attrs) do
    Enum.reduce_while(list, {:ok, []}, fn raw, {:ok, acc} ->
      values = Map.new(@value_fields, fn f -> {f, Map.get(raw, f, 0)} end)

      if Enum.all?(values, fn {_f, v} -> is_integer(v) and v >= 0 end) do
        segment = %{
          task_id: raw["task_id"],
          stage_id: raw["stage_id"],
          model: raw["model"] || attrs["model"],
          values: values
        }

        {:cont, {:ok, [segment | acc]}}
      else
        {:halt, {:error, "must hold non-negative integer values"}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp non_decreasing(segments) do
    segments
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.all?(fn [a, b] -> Enum.all?(@value_fields, &(b.values[&1] >= a.values[&1])) end)
    |> if(do: :ok, else: {:error, "must not decrease in any field"})
  end

  defp last_equals_top(segments, top) do
    if List.last(segments).values == top,
      do: :ok,
      else: {:error, "last entry must equal the top-level totals"}
  end

  # ── the base ────────────────────────────────────────────────────

  defp load_base(session_key) do
    summed =
      from(e in UsageEvent,
        where: e.session_key == ^session_key,
        where:
          fragment("(?->'reported_total') IS NOT NULL", e.metadata) or
            fragment("?->>'harness' = 'claude-code'", e.metadata),
        select: %{
          input_tokens: sum(e.input_tokens),
          output_tokens: sum(e.output_tokens),
          cache_read_tokens: sum(e.cache_read_tokens),
          cache_write_tokens: sum(e.cache_write_tokens),
          inserted_at: type(max(e.inserted_at), :utc_datetime_usec)
        }
      )

    case Repo.one(summed) do
      %{inserted_at: nil} ->
        nil

      agg ->
        %{
          values: Map.merge(zero(), Map.new(@token_fields, &{&1, Map.fetch!(agg, String.to_existing_atom(&1))})),
          started_at: nil,
          inserted_at: agg.inserted_at
        }
    end
  end

  def unused_old_load_base(session_key) do
    case base_query(session_key) |> Repo.all() |> List.first() do
      nil ->
        nil

      %UsageEvent{metadata: %{"reported_total" => %{} = reported}} = row ->
        %{
          values: Map.new(@value_fields, fn f -> {f, counter(reported[f])} end),
          started_at: parse_time(reported["started_at"]),
          inserted_at: row.inserted_at
        }

      %UsageEvent{} = row ->
        metadata = row.metadata || %{}

        tokens = Map.new(@token_fields, &{&1, column(row, &1)})

        %{
          values: Map.merge(tokens, counters(metadata)),
          started_at: nil,
          inserted_at: row.inserted_at
        }
    end
  end

  defp column(row, field), do: Map.fetch!(row, String.to_existing_atom(field)) || 0

  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp parse_time(_), do: nil

  # ── the plan ────────────────────────────────────────────────────

  defp plan(report, base, session_key) do
    base_values = if base, do: base.values, else: zero()

    smaller? = Enum.any?(@token_fields, &(report.top[&1] < base_values[&1]))

    cond do
      smaller? and same_start?(report.started_at, base && base.started_at) ->
        Logger.info(
          "[UsageReport] late running total ignored: session_key=#{inspect(session_key)} " <>
            "base_total_tokens=#{total(base_values)} reported_total_tokens=#{total(report.top)}"
        )

        :late

      smaller? ->
        Logger.warning(
          "[UsageReport] running total restarted: session_key=#{inspect(session_key)} " <>
            "base_total_tokens=#{total(base_values)} reported_total_tokens=#{total(report.top)}"
        )

        {:write, rows(report, zero(), %{"running_total_restart" => true}, false)}

      true ->
        {marks, first_ever?} = catch_up_marks(report, base)
        {:write, rows(report, base_values, marks, first_ever?)}
    end
  end

  defp same_start?(%DateTime{} = a, %DateTime{} = b), do: DateTime.compare(a, b) == :eq
  defp same_start?(_a, _b), do: false

  defp zero, do: Map.new(@value_fields, &{&1, 0})

  defp total(values), do: Enum.reduce(@token_fields, 0, &(values[&1] + &2))

  defp catch_up_marks(report, nil) do
    case report.started_at do
      %DateTime{} = started_at ->
        if older_than_threshold?(started_at),
          do: {%{"catch_up" => true, "covers_from" => DateTime.to_iso8601(started_at)}, true},
          else: {%{}, true}

      nil ->
        {%{}, true}
    end
  end

  defp catch_up_marks(_report, base) do
    if older_than_threshold?(base.inserted_at),
      do: {%{"catch_up" => true, "covers_from" => DateTime.to_iso8601(base.inserted_at)}, false},
      else: {%{}, false}
  end

  defp older_than_threshold?(datetime) do
    DateTime.diff(DateTime.utc_now(), datetime, :second) > catch_up_after_seconds()
  end

  defp catch_up_after_seconds do
    :platform
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:catch_up_after_seconds, @catch_up_after_seconds)
  end

  # Walk the segments against `base_values`; one row per segment with
  # anything new, split when it is catch-up (or first-ever) and too big.
  defp rows(report, base_values, marks, first_ever?) do
    {rows, _prev} =
      Enum.flat_map_reduce(report.segments, zero(), fn segment, prev ->
        diff =
          Map.new(@value_fields, fn f ->
            {f, max(0, segment.values[f] - max(base_values[f], prev[f]))}
          end)

        rows =
          if Enum.all?(diff, fn {_f, v} -> v == 0 end) do
            []
          else
            diff
            |> split(marks, first_ever?, report.started_at)
            |> Enum.map(fn {values, m} -> row_attrs(report, segment, values, m) end)
          end

        {rows, segment.values}
      end)

    rows
  end

  defp split(diff, marks, first_ever?, started_at) do
    cond do
      fits?(diff) ->
        [{diff, marks}]

      Map.has_key?(marks, "catch_up") ->
        pieces(diff) |> Enum.map(&{&1, marks})

      first_ever? ->
        marks =
          if started_at,
            do: %{"catch_up" => true, "covers_from" => DateTime.to_iso8601(started_at)},
            else: %{"catch_up" => true, "covers_from_unknown" => true}

        pieces(diff) |> Enum.map(&{&1, marks})

      true ->
        # Refused by the changeset, naming the field.
        [{diff, marks}]
    end
  end

  defp fits?(values),
    do: total(values) <= @int4_max and Enum.all?(@token_fields, &(values[&1] <= @int4_max))

  defp pieces(diff) do
    largest = Enum.max([total(diff) | Enum.map(@token_fields, &diff[&1])])
    pieces(diff, div(largest + @int4_max - 1, @int4_max))
  end

  defp pieces(diff, n) do
    split =
      for i <- 1..n do
        Map.new(@value_fields, fn f ->
          share = div(diff[f], n)
          {f, if(i == n, do: share + rem(diff[f], n), else: share)}
        end)
      end

    if Enum.all?(split, &fits?/1), do: split, else: pieces(diff, n + 1)
  end

  defp row_attrs(report, segment, values, marks) do
    metadata =
      report.metadata
      |> Map.merge(Map.take(values, @counter_fields))
      |> Map.merge(marks)
      |> Map.put("reported_total", reported_total(report))
      |> put_or_drop("stage_id", segment.stage_id)

    report.attrs
    |> Map.drop(["segments", "running_total", "started_at", "cost_usd", "total_tokens"])
    |> Map.merge(Map.take(values, @token_fields))
    |> Map.put("task_id", segment.task_id)
    |> Map.put("model", segment.model)
    |> Map.put("metadata", metadata)
  end

  # The report's full top-level totals, the same on every row it writes.
  defp reported_total(report) do
    started_at = report.started_at && DateTime.to_iso8601(report.started_at)
    Map.put(report.top, "started_at", started_at)
  end

  defp put_or_drop(map, key, nil), do: Map.delete(map, key)
  defp put_or_drop(map, key, value), do: Map.put(map, key, value)
end
