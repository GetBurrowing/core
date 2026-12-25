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
      render_ms=96.0 total_ms=455.1 ext_ms=0.0 ext_calls=0 db_ms=212.4
      queue_ms=1.3 queries=37 top=chat_messages:6:120.3,chat_spaces:9:40.1

  (one line; wrapped here). The fields:

    * `mount_ms`, `params_ms` - `mount/3` and the first `handle_params/3`.
    * `render_ms` - connected: the first render and diff. Not connected: the
      rest of the request, which is the HTML being built and sent.
    * `total_ms` - connected: mount start to the end of the first render.
      Not connected: the whole request.
    * `db_ms`, `queue_ms`, `queries` - time inside the database, time spent
      waiting for a database connection, and the number of queries, all
      between mount start and the end of the line's span.
    * `ext_ms`, `ext_calls` - time in, and number of, HTTP calls to
      somewhere outside the app made by the mounting process itself (Finch
      requests, which is what `Req` sends through). Task 01a2abe6 stage 1.
    * `top` - the six tables with the most database time, as
      `table:queries:ms`.

  ## By caller (off by default)

  With `MOUNT_TIMING_CALLERS=1` in the environment a second line follows,
  naming the functions that ran the queries, slowest first, as
  `function:queries:ms`:

      [lv-mount-callers] view=chat connected=true callers=24
      top=Platform.Chat.count_unread/4<PlatformWeb.ShellLive.on_mount/4:84:31.0,...

  The name before `<` is the nearest function of this app above the Repo
  call, the name after it the nearest web-layer function above that (left
  out when there is none in the stacktrace). It needs the Repo's
  `stacktrace: true`, which only the dev config sets; without a stacktrace
  every query is counted under `unknown`. Function names only: no query
  text, no ids. Task 01a2abe6 stage 1.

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
  @top_callers 30
  @callers_env "MOUNT_TIMING_CALLERS"

  @events [
    [:phoenix, :live_view, :mount, :start],
    [:phoenix, :live_view, :mount, :stop],
    [:phoenix, :live_view, :handle_params, :stop],
    [:phoenix, :live_view, :render, :stop],
    [:phoenix, :endpoint, :stop],
    [:platform, :repo, :query],
    [:finch, :request, :stop]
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
      sources: %{},
      ext: 0,
      ext_calls: 0,
      callers: if(System.get_env(@callers_env) == "1", do: %{})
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
            sources: sources,
            callers: count_caller(acc.callers, metadata, db)
        })
    end
  end

  # A call outside the app, made by the mounting process. Finch runs the
  # request in the calling process, so its stop event lands here.
  defp handle([:finch, :request, :stop], %{duration: d}, _metadata) do
    update(&%{&1 | ext: &1.ext + d, ext_calls: &1.ext_calls + 1})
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
    if is_map(acc.callers), do: Logger.info(callers_line(acc))
  end

  defp count_caller(nil, _metadata, _db), do: nil

  defp count_caller(callers, metadata, db) do
    Map.update(callers, caller(metadata[:stacktrace]), {1, db}, fn {n, t} -> {n + 1, t + db} end)
  end

  # The nearest function of this app above the Repo call, and the nearest
  # web-layer function above that.
  defp caller(stacktrace) when is_list(stacktrace) do
    frames =
      for {module, function, arity, _location} <- stacktrace,
          name = Atom.to_string(module),
          String.starts_with?(name, ["Elixir.Platform.", "Elixir.PlatformWeb."]),
          module not in [Platform.Repo, __MODULE__],
          do: {name, function, arity}

    case frames do
      [] ->
        "unknown"

      [inner | outer] ->
        web =
          Enum.find(outer, fn {name, _f, _a} ->
            String.starts_with?(name, "Elixir.PlatformWeb.")
          end)

        if web, do: mfa(inner) <> "<" <> mfa(web), else: mfa(inner)
    end
  end

  defp caller(_stacktrace), do: "unknown"

  defp mfa({"Elixir." <> module, function, arity}) do
    arity = if is_list(arity), do: length(arity), else: arity
    "#{module}.#{function}/#{arity}"
  end

  @doc """
  The by-caller line for one timed mount: at most #{@top_callers} callers, the
  slowest first, as `function:queries:ms`. Function names only.
  """
  @spec callers_line(map()) :: String.t()
  def callers_line(acc) do
    top =
      acc.callers
      |> Enum.sort_by(fn {caller, {_n, t}} -> {-t, caller} end)
      |> Enum.take(@top_callers)
      |> Enum.map_join(",", fn {caller, {n, t}} -> "#{caller}:#{n}:#{ms(t)}" end)

    "[lv-mount-callers] view=chat connected=#{acc.connected} " <>
      "callers=#{map_size(acc.callers)} top=#{top}"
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
      "total_ms=#{ms(total)} ext_ms=#{ms(Map.get(acc, :ext, 0))} " <>
      "ext_calls=#{Map.get(acc, :ext_calls, 0)} db_ms=#{ms(acc.db)} " <>
      "queue_ms=#{ms(acc.queue)} queries=#{acc.queries} top=#{top}"
  end

  defp ms(native) do
    native
    |> System.convert_time_unit(:native, :microsecond)
    |> Kernel./(1000)
    |> Float.round(1)
  end
end
