defmodule PlatformWeb.MountTiming do
  @moduledoc """
  One info line per mount of the chat page, with where the time went.
  Task 01a2ab9f stage 1 ("Back in the app faster").

  The chat page is built twice on a page load: once for the first HTML (the
  mount that is not connected) and once more when the socket connects. Until
  now only the first was visible in the log, as the request's `Sent 200 in`,
  and nothing said how long the connected mount took or how much of either
  was the database. This handler logs both:

      [lv-mount] view=chat connected=true mount_ms=41.2 params_ms=310.5
      render_ms=96.0 total_ms=455.1 db_ms=212.4 queue_ms=1.3 queries=37
      top=chat_messages:6:120.3,chat_spaces:9:40.1

  (one line; wrapped here). The fields:

    * `mount_ms`, `params_ms` - `mount/3` and the first `handle_params/3`.
    * `render_ms` - connected: the first render and diff. Not connected: the
      rest of the request, which is the HTML being built and sent.
    * `total_ms` - connected: mount start to the end of the first render.
      Not connected: the whole request.
    * `db_ms`, `queue_ms`, `queries` - time inside the database, time spent
      waiting for a database connection, and the number of queries, all
      between mount start and the end of the line's span.
    * `top` - the six tables with the most database time, as
      `table:queries:ms`.

  ## No content

  The line holds durations, counts and table names. It never holds params,
  the URI, a space, a user or query text.

  ## How

  `:telemetry` handlers run in the emitting process, so the mount, its
  queries and its render all meet in the process dictionary of the request
  process (not connected) or the LiveView channel process (connected). Repo
  queries are counted only while a chat mount is being timed in the calling
  process; for every other query the cost is one `Process.get/1`.

  ## Never crash

  `:telemetry` detaches a handler that raises, VM-wide. Every path is
  rescued and returns `:ok`.
  """

  require Logger

  @handler_id "platform-web-mount-timing"
  @key {__MODULE__, :acc}
  @view PlatformWeb.ChatLive
  @top 6

  @events [
    [:phoenix, :live_view, :mount, :start],
    [:phoenix, :live_view, :mount, :stop],
    [:phoenix, :live_view, :handle_params, :stop],
    [:phoenix, :live_view, :render, :stop],
    [:phoenix, :endpoint, :stop],
    [:platform, :repo, :query]
  ]

  @doc "Attach the handler. Idempotent."
  @spec attach() :: :ok
  def attach do
    case :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, %{}) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc "Detach the handler."
  @spec detach() :: :ok | {:error, :not_found}
  def detach, do: :telemetry.detach(@handler_id)

  @doc "The id this handler attaches under."
  @spec handler_id() :: String.t()
  def handler_id, do: @handler_id

  @doc false
  def handle_event(event, measurements, metadata, _config) do
    handle(event, measurements, metadata)
    :ok
  rescue
    _ ->
      Process.delete(@key)
      :ok
  end

  defp handle([:phoenix, :live_view, :mount, :start], _m, %{socket: %{view: @view} = socket}) do
    Process.put(@key, %{
      connected: Phoenix.LiveView.connected?(socket),
      started: System.monotonic_time(),
      mount: nil,
      params: nil,
      db: 0,
      queue: 0,
      queries: 0,
      sources: %{}
    })
  end

  defp handle([:phoenix, :live_view, :mount, :stop], %{duration: d}, %{socket: %{view: @view}}) do
    update(&%{&1 | mount: d})
  end

  defp handle([:phoenix, :live_view, :handle_params, :stop], %{duration: d}, %{
         socket: %{view: @view}
       }) do
    update(fn
      %{params: nil} = acc -> %{acc | params: d}
      acc -> acc
    end)
  end

  # Connected: the first render after the mount ends the span.
  defp handle([:phoenix, :live_view, :render, :stop], _m, %{socket: %{view: @view}}) do
    case Process.get(@key) do
      %{connected: true} = acc -> finish(acc)
      _ -> :ok
    end
  end

  # Not connected: the request ends the span.
  defp handle([:phoenix, :endpoint, :stop], _m, _meta) do
    case Process.get(@key) do
      %{connected: false} = acc -> finish(acc)
      _ -> :ok
    end
  end

  defp handle([:platform, :repo, :query], measurements, metadata) do
    case Process.get(@key) do
      nil ->
        :ok

      acc ->
        db = (measurements[:query_time] || 0) + (measurements[:decode_time] || 0)
        source = metadata[:source] || "other"

        sources =
          Map.update(acc.sources, source, {1, db}, fn {n, t} -> {n + 1, t + db} end)

        Process.put(@key, %{
          acc
          | db: acc.db + db,
            queue: acc.queue + (measurements[:queue_time] || 0),
            queries: acc.queries + 1,
            sources: sources
        })
    end
  end

  defp handle(_event, _measurements, _metadata), do: :ok

  defp update(fun) do
    case Process.get(@key) do
      nil -> :ok
      acc -> Process.put(@key, fun.(acc))
    end
  end

  defp finish(acc) do
    Process.delete(@key)
    Logger.info(line(acc, System.monotonic_time() - acc.started))
  end

  @doc """
  The log line for one timed mount. `total` and every duration in `acc` are in
  native time units.
  """
  @spec line(map(), integer()) :: String.t()
  def line(acc, total) do
    mount = acc.mount || 0
    params = acc.params || 0

    top =
      acc.sources
      |> Enum.sort_by(fn {source, {_n, t}} -> {-t, source} end)
      |> Enum.take(@top)
      |> Enum.map_join(",", fn {source, {n, t}} -> "#{source}:#{n}:#{ms(t)}" end)

    "[lv-mount] view=chat connected=#{acc.connected} mount_ms=#{ms(mount)} " <>
      "params_ms=#{ms(params)} render_ms=#{ms(max(total - mount - params, 0))} " <>
      "total_ms=#{ms(total)} db_ms=#{ms(acc.db)} queue_ms=#{ms(acc.queue)} " <>
      "queries=#{acc.queries} top=#{top}"
  end

  defp ms(native) do
    native
    |> System.convert_time_unit(:native, :microsecond)
    |> Kernel./(1000)
    |> Float.round(1)
  end
end
