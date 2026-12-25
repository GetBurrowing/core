defmodule Platform.Rollup.Pusher do
  @moduledoc """
  A location's push of its rollup feed to its headquarters install (ADR
  0062, task 01a23287 stage 3). Location installs ONLY: `start_link/1`
  returns `:ignore` unless `Platform.Rollup.Link.role/0` is `:child`, so a
  never-linked install and a headquarters install never run it.

  Every `config :platform, :rollup_push_ms` (default 15 minutes) it builds
  `Platform.Rollup.Feed.build(cursor)` from the ledger's cursor (the newest
  ACCEPTED batch's `cursor_to`) and POSTs the JSON Lines to the link
  answer's `hq.feed_url` with the `brf_` bearer, bounded at 10 s. Every
  attempt, accepted or not, is recorded in `Platform.Rollup.Ledger` with its
  exact bytes, so a refused batch is resent from the same cursor next time.

  While the link says `unlinked` it sends nothing and records `not_sending`
  once. An install that is not a location records nothing at all.

  The data goes to the customer's own headquarters install, never to the
  vendor. Nothing on a request path calls this module; `push_now/1` is the
  operator and test seam and works with or without the process.
  """

  # A normal end is "not this install's role" (`Supervision.confirm/4`): not started
  # again, and not counted as a restart.
  use GenServer, restart: :transient

  require Logger

  alias Platform.BackgroundSweep
  alias Platform.Rollup.{Feed, Ledger, Link, Supervision}

  @default_push_ms 15 * 60 * 1000
  @timeout_ms 10_000

  @type outcome ::
          :accepted
          | :not_sending
          | :unauthorized
          | :unlinked
          | :refused
          | :unreachable
          | :error

  # ── Client API ────────────────────────────────────────────────────────

  @doc "Starts the pusher, or `:ignore` unless this install is a rollup location."
  def start_link(opts \\ []), do: Supervision.start_link(__MODULE__, :child, opts)

  @doc """
  Push once, now, in the caller's process. Returns the outcome recorded in
  the ledger.
  """
  @spec push_now(keyword()) :: outcome()
  def push_now(opts \\ []) do
    case Link.state!() do
      {:child, %{"status" => "linked", "hq" => %{"feed_url" => url}}} when is_binary(url) ->
        case Link.child_feed_token() do
          token when is_binary(token) -> push(url, token, opts)
          nil -> not_sending()
        end

      {:child, _unlinked} ->
        not_sending()

      # Not a location (never linked, or the record aged out): nothing to
      # record either.
      _ ->
        :not_sending
    end
  end

  # ── Server ────────────────────────────────────────────────────────────

  @impl GenServer
  def init(opts) do
    interval =
      Keyword.get(opts, :push_ms) ||
        Application.get_env(:platform, :rollup_push_ms, @default_push_ms)

    schedule(Keyword.get(opts, :first_push_ms, 1_000))
    {:ok, %{interval: interval, role: Keyword.get(opts, :role, :child)}}
  end

  @impl GenServer
  def handle_info(:push, %{role: :unread} = state),
    do: Supervision.confirm(__MODULE__, :child, :push, state)

  def handle_info(:push, state) do
    BackgroundSweep.turn(__MODULE__, fn ->
      _ = safe_push()
      safe_purge()
    end)

    schedule(state.interval)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ── Push ──────────────────────────────────────────────────────────────

  defp push(url, token, opts) do
    cursor_from = Ledger.cursor()
    now = Keyword.get(opts, :now) || DateTime.utc_now()

    feed = Feed.build(cursor_from, now: now, sent_item_ids: sent_item_ids(cursor_from, now))
    body = feed |> Feed.encode() |> IO.iodata_to_binary()

    outcome = post(url, token, body)

    {:ok, _} =
      Ledger.record(%{
        body: body,
        outcome: Atom.to_string(outcome),
        cursor_from: cursor_from,
        cursor_to: now,
        item_count: length(feed.items),
        sent_at: now
      })

    if outcome != :accepted, do: log(outcome)
    outcome
  end

  # The ledger narrows a new limit's tombstones to items that were sent;
  # read it only when a limit was actually set in the window.
  defp sent_item_ids(cursor_from, now) do
    case Platform.Rollup.Limits.changed_since(cursor_from, now) do
      %{newly_set: []} -> nil
      _ -> Ledger.sent_item_ids()
    end
  end

  defp post(url, token, body) do
    case Req.post(req(token), url: url, body: body) do
      {:ok, %{status: status}} when status in 200..299 -> :accepted
      {:ok, %{status: 401}} -> :unauthorized
      {:ok, %{status: 410}} -> :unlinked
      {:ok, %{status: status}} when status in 400..499 -> :refused
      {:ok, %{status: _}} -> :error
      {:error, _} -> :unreachable
    end
  rescue
    _ -> :unreachable
  end

  defp req(token) do
    [
      retry: false,
      receive_timeout: @timeout_ms,
      connect_options: [timeout: @timeout_ms],
      headers: [
        {"authorization", "Bearer " <> token},
        {"content-type", "application/x-ndjson"}
      ]
    ]
    |> Keyword.merge(Application.get_env(:platform, :rollup_req_options, []))
    |> Req.new()
  end

  defp not_sending do
    :ok = Ledger.record_not_sending()
    :not_sending
  end

  defp safe_push do
    push_now()
  rescue
    error ->
      BackgroundSweep.pass_on_away(error, __STACKTRACE__)
      Logger.warning("[rollup] push_failed #{inspect(error.__struct__)}")
      :error
  end

  defp safe_purge do
    Ledger.purge()
  rescue
    error ->
      BackgroundSweep.pass_on_away(error, __STACKTRACE__)
      0
  end

  defp schedule(ms), do: Process.send_after(self(), :push, ms)

  defp log(outcome), do: Logger.warning("[rollup] push #{outcome}")
end
