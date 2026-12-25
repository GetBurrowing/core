defmodule Platform.Rollup.Curation do
  @moduledoc """
  Headquarters' calls to the curator (ADR 0062, task 01a23287 stage 4; the
  contract is `curator_api` 1 in `docs/federation/rollup-feed-v1.md`).

  Headquarters installs ONLY: `start_link/1` returns `:ignore` unless
  `Platform.Rollup.Link.role/0` is `:parent`, so a never-linked install and
  a location never run it.

  Core is a CLIENT. It sends feed items and the entries they may touch, and
  stores whatever comes back (`Platform.Rollup.Entries.apply_response/3`).
  It holds no merge, dedupe or grooming logic and no prompts; the method is
  the curator's. The licence is enforced by the curator, server-side.

  ## A pass (`curate_now/1`)

    1. Take up to 200 queued `rollup_feed_items` (never curated, or
       received again since) of locations the parent link answer names,
       oldest first, within a request budget below the curator's 5 MB cap.
    2. Add `context_entries`: the stored entries that cite any item in the
       batch first, then every other entry, newest first, while the request
       stays within budget. Which of them the items touch is the curator's
       call, so headquarters offers what it has rather than guessing.
    3. `POST <curator.base_url>/curate` with the `brl_` bearer, bounded at
       10 s.
    4. On 200, apply the upserts and deletes and mark the batch curated.
       Repeat while items are queued (at most 20 batches a pass).

  On `409 rollup_lapsed`, a 401, any other refusal, a malformed answer, a
  timeout or an unreachable curator, the pass stops: `curation_paused_since`
  is recorded (`Platform.Rollup.CurationState`), the items stay queued, and
  the next attempt backs off (30 s doubling, at most 1 h). The next success
  drains the queue and clears the pause. Nothing else on the install is
  affected: chat, tasks and memory never wait on this module.

  A single item too large for the budget on its own is skipped (marked
  curated) with a count-only warning, so it cannot block the queue.

  Nothing from a request or response body, and no token, is logged.
  """

  # A normal end is "not this install's role" (`Supervision.confirm/4`): not started
  # again, and not counted as a restart.
  use GenServer, restart: :transient

  import Ecto.Query

  require Logger

  alias Platform.BackgroundSweep
  alias Platform.Repo
  alias Platform.Rollup.{CurationState, Entries, Entry, EntrySection, FeedItem, Link, Supervision}

  @state_name "curation"
  @default_curate_ms 5 * 60 * 1000
  @default_backoff_ms 30_000
  @max_backoff_ms 60 * 60 * 1000
  @timeout_ms 10_000
  @batch_items 200
  @max_batches 20
  # The curator refuses bodies over 5 MB; stay well inside it.
  @items_budget 3_000_000
  @request_budget 4_500_000

  @type reason :: :lapsed | :unauthorized | :refused | :unreachable | :error | :no_token
  @type result ::
          {:ok,
           %{
             batches: non_neg_integer(),
             items: non_neg_integer(),
             upserts: non_neg_integer(),
             deletes: non_neg_integer(),
             more: boolean()
           }}
          | {:paused, reason()}
          | :not_parent

  # ── Client API ────────────────────────────────────────────────────────

  @doc "Starts the worker, or `:ignore` unless this install is rollup headquarters."
  def start_link(opts \\ []), do: Supervision.start_link(__MODULE__, :parent, opts)

  @doc """
  Run one curation pass now, in the caller's process. The operator and
  test seam; works with or without the process.
  """
  @spec curate_now(keyword()) :: result()
  def curate_now(opts \\ []) do
    case Link.state!() do
      {:parent, answer} ->
        base_url = get_in(answer, ["curator", "base_url"])
        token = Link.curator_token()

        if is_binary(base_url) and base_url != "" and is_binary(token) do
          run(base_url, token, opts)
        else
          pause(:no_token, now(opts))
          {:paused, :no_token}
        end

      _ ->
        :not_parent
    end
  end

  @doc """
  The curation status: `%{paused_since, paused_reason, failures,
  last_success_at}`, all nil / 0 before the first pass.
  """
  @spec status() :: %{
          paused_since: DateTime.t() | nil,
          paused_reason: String.t() | nil,
          failures: non_neg_integer(),
          last_success_at: DateTime.t() | nil
        }
  def status do
    case load_state() do
      %CurationState{} = s ->
        %{
          paused_since: s.paused_since,
          paused_reason: s.paused_reason,
          failures: s.failures || 0,
          last_success_at: s.last_success_at
        }

      nil ->
        %{paused_since: nil, paused_reason: nil, failures: 0, last_success_at: nil}
    end
  end

  @doc "When curation paused, or nil while it is running normally."
  @spec paused_since() :: DateTime.t() | nil
  def paused_since, do: status().paused_since

  @doc "How many feed items wait for curation."
  @spec queued_count() :: non_neg_integer()
  def queued_count, do: Repo.aggregate(queued_query(), :count)

  # ── Server ────────────────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    interval =
      Keyword.get(opts, :curate_ms) ||
        Application.get_env(:platform, :rollup_curate_ms, @default_curate_ms)

    schedule(Keyword.get(opts, :first_curate_ms, 5_000))
    {:ok, %{interval: interval, role: Keyword.get(opts, :role, :parent)}}
  end

  @impl GenServer
  def handle_info(:curate, %{role: :unread} = state),
    do: Supervision.confirm(__MODULE__, :parent, :curate, state)

  def handle_info(:curate, state) do
    case BackgroundSweep.turn(__MODULE__, fn -> curate_and_wait(state.interval) end) do
      {:ok, delay} -> schedule(delay)
      :database_away -> schedule(state.interval)
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp curate_and_wait(interval) do
    case safe_curate() do
      {:ok, %{more: true}} -> 1_000
      {:ok, _} -> interval
      {:paused, _} -> backoff_ms(status().failures)
      _ -> interval
    end
  end

  @doc "The delay before the next attempt after `failures` failures in a row."
  @spec backoff_ms(non_neg_integer()) :: pos_integer()
  def backoff_ms(failures) do
    base = Application.get_env(:platform, :rollup_curate_backoff_ms, @default_backoff_ms)
    exp = max(failures - 1, 0) |> min(16)
    min(base * Integer.pow(2, exp), @max_backoff_ms)
  end

  # ── A pass ────────────────────────────────────────────────────────────

  defp run(base_url, token, opts) do
    locations = Entries.locations()
    url = String.trim_trailing(base_url, "/") <> "/curate"
    acc = %{batches: 0, items: 0, upserts: 0, deletes: 0, more: false}
    loop(url, token, locations, opts, acc)
  end

  defp loop(_url, _token, _locations, _opts, %{batches: n} = acc) when n >= @max_batches do
    {:ok, %{acc | more: queued_for(Entries.locations()) != []}}
  end

  defp loop(url, token, locations, opts, acc) do
    case next_batch(locations) do
      [] ->
        {:ok, acc}

      batch ->
        {items, oversized} = within_budget(batch, locations)
        if oversized != [], do: skip_oversized(oversized)

        if items == [] do
          loop(url, token, locations, opts, acc)
        else
          case call(url, token, items, locations) do
            {:ok, response, present} ->
              now = now(opts)
              applied = Entries.apply_response(response, present, now)
              mark_curated(items)
              resume(now)

              acc = %{
                acc
                | batches: acc.batches + 1,
                  items: acc.items + length(items),
                  upserts: acc.upserts + applied.upserts,
                  deletes: acc.deletes + applied.deletes
              }

              loop(url, token, locations, opts, acc)

            {:error, reason} ->
              pause(reason, now(opts))
              Logger.warning("[rollup] curation paused reason=#{reason} items=#{length(items)}")
              {:paused, reason}
          end
        end
    end
  end

  defp queued_query do
    from(f in FeedItem,
      where: is_nil(f.curated_at) or f.curated_at < f.received_at
    )
  end

  defp queued_for(locations) do
    ids = Map.keys(locations)

    from(f in queued_query(),
      where: fragment("lower(?)", f.child_install_id) in ^ids,
      select: f.id,
      limit: 1
    )
    |> Repo.all()
  end

  defp next_batch(locations) do
    ids = Map.keys(locations)

    from(f in queued_query(),
      where: fragment("lower(?)", f.child_install_id) in ^ids,
      order_by: [asc: f.received_at, asc: f.id],
      limit: @batch_items
    )
    |> Repo.all()
  end

  defp within_budget(batch, locations) do
    {items, oversized, _bytes} =
      Enum.reduce(batch, {[], [], 0}, fn item, {kept, big, bytes} ->
        size = item |> request_item(locations) |> Jason.encode!() |> byte_size()

        cond do
          size > @items_budget -> {kept, [item | big], bytes}
          bytes + size > @items_budget -> {kept, big, bytes}
          true -> {[item | kept], big, bytes + size}
        end
      end)

    {Enum.reverse(items), Enum.reverse(oversized)}
  end

  defp skip_oversized(items) do
    Logger.warning("[rollup] curation skipped oversized items=#{length(items)}")
    mark_curated(items)
  end

  # ── The request ───────────────────────────────────────────────────────

  defp call(url, token, items, locations) do
    request_items = Enum.map(items, &request_item(&1, locations))
    items_bytes = request_items |> Jason.encode!() |> byte_size()
    context = context_entries(items, @request_budget - items_bytes)

    body = %{"curator_api" => 1, "items" => request_items, "context_entries" => context}
    present = present(items, context)

    case post(url, token, body) do
      {:ok, response} -> {:ok, response, present}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  # The feed v1 item (section 1.2) plus the location it came from.
  def request_item(%FeedItem{} = f, locations) do
    loc = Map.get(locations, String.downcase(f.child_install_id), %{})

    %{
      "kind" => f.kind,
      "id" => f.item_id,
      "source_path" => f.source_path,
      "space" => if(f.space_id, do: %{"id" => f.space_id}),
      "title" => f.title,
      "body" => f.body,
      "author" => %{"display_name" => f.author_name},
      "created_at" => iso(f.item_created_at),
      "updated_at" => iso(f.updated_at),
      "url" => f.url,
      "location" => %{
        "install_id" => String.downcase(f.child_install_id),
        "name" => loc["name"],
        "base_url" => loc["base_url"]
      }
    }
  end

  # Entries that cite a batch item first, then the rest newest first, while
  # the request stays inside `budget` bytes.
  defp context_entries(items, budget) do
    batch_ids = items |> Enum.map(& &1.item_id) |> Enum.uniq()

    citing =
      from(s in EntrySection,
        where: fragment("? && ?", s.source_item_ids, type(^batch_ids, {:array, :string})),
        select: s.entry_id,
        distinct: true
      )
      |> Repo.all()
      |> MapSet.new()

    entries =
      from(e in Entry, order_by: [desc: e.updated_at, asc: e.key])
      |> Repo.all()
      |> Enum.sort_by(&if(MapSet.member?(citing, &1.id), do: 0, else: 1))

    sections = Entries.sections_by_entry(entries)

    {kept, _} =
      Enum.reduce_while(entries, {[], 0}, fn entry, {acc, bytes} ->
        context = Entries.context_entry(entry, Map.get(sections, entry.id, []))
        size = context |> Jason.encode!() |> byte_size()

        if bytes + size > budget,
          do: {:halt, {acc, bytes}},
          else: {:cont, {[context | acc], bytes + size}}
      end)

    Enum.reverse(kept)
  end

  # Every {location, item id} the request refers to that headquarters holds
  # now; a section citing one that is gone when the answer arrives is not
  # written back (`Entries.apply_response/3`).
  defp present(items, context) do
    from_items = MapSet.new(items, &{String.downcase(&1.child_install_id), &1.item_id})

    cited =
      for entry <- context,
          s <- entry["sections"],
          is_binary(s["location_install_id"]),
          id <- s["source_item_ids"],
          do: {String.downcase(s["location_install_id"]), id}

    case cited do
      [] ->
        from_items

      pairs ->
        ids = pairs |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

        held =
          from(f in FeedItem, where: f.item_id in ^ids, select: {f.child_install_id, f.item_id})
          |> Repo.all()
          |> MapSet.new(fn {child, id} -> {String.downcase(child), id} end)

        pairs |> MapSet.new() |> MapSet.intersection(held) |> MapSet.union(from_items)
    end
  end

  defp post(url, token, body) do
    case Req.post(req(token), url: url, json: body) do
      {:ok, %{status: 200, body: %{} = response}} -> validate(response)
      {:ok, %{status: 409}} -> {:error, :lapsed}
      {:ok, %{status: 401}} -> {:error, :unauthorized}
      {:ok, %{status: status}} when status in 400..499 -> {:error, :refused}
      {:ok, %{status: _}} -> {:error, :error}
      {:error, _} -> {:error, :unreachable}
    end
  rescue
    _ -> {:error, :unreachable}
  end

  defp req(token) do
    [
      retry: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms],
      headers: [{"authorization", "Bearer " <> token}]
    ]
    |> Keyword.merge(Application.get_env(:platform, :rollup_curator_req_options, []))
    |> Req.new()
  end

  # The response's shape (curator_api 1). Content is not judged here.
  defp validate(%{"upserts" => upserts, "deletes" => deletes} = response)
       when is_list(upserts) and is_list(deletes) do
    if Enum.all?(upserts, &valid_upsert?/1) and Enum.all?(deletes, &is_binary/1),
      do: {:ok, response},
      else: {:error, :error}
  end

  defp validate(_), do: {:error, :error}

  defp valid_upsert?(%{"key" => key, "sections" => sections})
       when is_binary(key) and key != "" and is_list(sections) do
    Enum.all?(sections, fn
      %{"location_install_id" => loc, "source_item_ids" => ids} when is_binary(loc) ->
        is_list(ids) and Enum.all?(ids, &is_binary/1)

      _ ->
        false
    end)
  end

  defp valid_upsert?(_), do: false

  # Marks exactly the versions sent: a row received again while the call
  # was out keeps its newer `received_at` and stays queued.
  defp mark_curated(items) do
    Repo.transaction(fn ->
      Enum.each(items, fn %FeedItem{id: id, received_at: at} ->
        Repo.update_all(
          from(f in FeedItem, where: f.id == ^id and f.received_at == ^at),
          set: [curated_at: at]
        )
      end)
    end)

    :ok
  end

  # ── State ─────────────────────────────────────────────────────────────

  defp load_state do
    from(s in CurationState, where: s.name == @state_name) |> Repo.all() |> List.first()
  end

  defp pause(reason, now) do
    current = load_state()

    put_state(%{
      paused_since: (current && current.paused_since) || now,
      paused_reason: Atom.to_string(reason),
      failures: ((current && current.failures) || 0) + 1,
      last_success_at: current && current.last_success_at
    })
  end

  defp resume(now) do
    put_state(%{paused_since: nil, paused_reason: nil, failures: 0, last_success_at: now})
  end

  defp put_state(fields) do
    now = DateTime.utc_now()

    Repo.insert!(
      struct(CurationState, Map.merge(fields, %{name: @state_name})),
      on_conflict: [set: Enum.to_list(Map.put(fields, :updated_at, now))],
      conflict_target: [:name]
    )

    :ok
  end

  defp safe_curate do
    curate_now()
  rescue
    error ->
      BackgroundSweep.pass_on_away(error, __STACKTRACE__)
      Logger.warning("[rollup] curation_failed #{inspect(error.__struct__)}")
      :error
  end

  defp schedule(ms), do: Process.send_after(self(), :curate, ms)

  defp now(opts), do: Keyword.get(opts, :now) || DateTime.utc_now()

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
end
