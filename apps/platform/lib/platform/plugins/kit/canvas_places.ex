defmodule Platform.Plugins.Kit.CanvasPlaces do
  @moduledoc """
  How many canvas blocks one plugin page shows live (task 01a2abf4 stage 3):
  200. `Platform.Plugins.Kit.canvas/1` asks here for a place for each block
  and draws the live canvas when it gets one and a card when it does not.

  ## Why there is a number

  A live block is a nested view, and a nested view is one channel on the
  page's connection. `/live` allows 250 channels per connection
  (`PlatformWeb.Endpoint`), and LiveView's client answers one refused view by
  putting the whole page into an error state. Measured on 25 Dec 2026: a page
  asking for 251 channels showed no canvas at all and its own buttons stopped
  working. A block holds exactly one channel, also after its buttons and its
  form were used (measured the same day), so 200 live blocks leave 50
  channels for the page itself and for whatever else opens one.

  ## What is counted, and where

  Places are kept in the process that renders the plugin's page, which is
  where every block passes through. So the count is for the whole page (not
  per section), for one viewer (two people on the same page are two
  processes) and by block id (the same canvas shown twice is two blocks and
  two channels, so two places).

    * A block that has a place keeps it across re-renders.
    * A place is free again once its view has ended, or if its view did not
      start within ten seconds of the block last being rendered. So a page that shows 20 canvases at a time and
      lets people page through them always shows all 20 live.
    * A view that crashes while its block is still on the page is started
      again by the browser. Its block keeps the place when the page renders
      it again; if another block asked first, that one has the place and the
      crashed block becomes the card. Either way one place is given once.

  ## One limit of this count

  It is kept per page process. A plugin page that nests views of its own,
  each of which shows canvases, has one count in each of those views: each
  shows up to 200 live by itself, and together they could ask for more than
  the 250 channels the connection allows. Nothing here adds them up. A
  plugin that needs many canvases keeps them in one view.

  The page's process learns that a view is running from
  `Platform.Chat.Registry`: the view registers itself under its page and its
  id on the connected mount (`started/1`), and the entry goes when it ends.

  A page that has cards logs one line per page load, with the plugin's name
  and the number of blocks.
  """

  require Logger

  @limit 200
  @start_grace_ms 10_000
  @refresh_every_ms 100
  @key {__MODULE__, :places}

  @doc "How many canvas blocks one page shows live."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc """
  A place for block `id` on the page `socket` renders, asked from the page's
  own process: `:live`, or `:card` when all places are taken.
  """
  @spec request(Phoenix.LiveView.Socket.t(), String.t(), keyword()) :: :live | :card
  def request(socket, id, opts \\ []) when is_binary(id) do
    now = Keyword.get_lazy(opts, :now, fn -> System.monotonic_time(:millisecond) end)
    state = scope() |> load() |> refresh(now)
    {answer, places} = place(state.places, id, now)

    cards =
      if answer == :live, do: MapSet.delete(state.cards, id), else: MapSet.put(state.cards, id)

    log? = answer == :card and not state.logged? and is_pid(socket.transport_pid)
    if log?, do: log_soon(socket.view)

    Process.put(@key, %{state | places: places, cards: cards, logged?: state.logged? or log?})
    answer
  end

  @doc """
  Called by the block's nested view on its connected mount, so the page's
  process can tell a view that is running from one that has ended.
  """
  @spec started(Phoenix.LiveView.Socket.t()) :: :ok
  def started(%Phoenix.LiveView.Socket{parent_pid: page, id: view_id}) when is_pid(page) do
    Registry.register(Platform.Chat.Registry, {:kit_canvas, page, view_id}, nil)
    :ok
  end

  def started(_socket), do: :ok

  # The scope of one count. A connected page is one process for its whole
  # life. A first, not yet connected render runs in a web server process that
  # serves one request after another, so there the count belongs to the
  # request.
  defp scope, do: Logger.metadata()[:request_id]

  defp load(scope) do
    case Process.get(@key) do
      %{scope: ^scope} = state ->
        state

      _other ->
        %{scope: scope, places: %{}, cards: MapSet.new(), refreshed_at: nil, logged?: false}
    end
  end

  # Notes which waiting views have started, while they are running: a view
  # that ended can only be told from one that has not started yet if it was
  # seen running. At most once per 100 ms, so a render of many blocks does it
  # once.
  defp refresh(%{refreshed_at: at} = state, now)
       when is_integer(at) and now - at < @refresh_every_ms,
       do: state

  defp refresh(state, now) do
    places =
      Map.new(state.places, fn
        {id, {:waiting, _since}} = waiting -> if running?(id), do: {id, :started}, else: waiting
        started -> started
      end)

    %{state | places: places, refreshed_at: now}
  end

  defp place(places, id, now) do
    case places do
      # Its view ended and the page renders the block again: it starts again.
      %{^id => :started} ->
        {:live, if(running?(id), do: places, else: Map.put(places, id, {:waiting, now}))}

      # Not started yet and rendered again: the block is still on the page,
      # so it goes on waiting.
      %{^id => {:waiting, _since}} ->
        {:live, Map.put(places, id, {:waiting, now})}

      _none when map_size(places) < @limit ->
        {:live, Map.put(places, id, {:waiting, now})}

      _full ->
        places = Map.reject(places, fn {held, state} -> ended?(held, state, now) end)

        if map_size(places) < @limit,
          do: {:live, Map.put(places, id, {:waiting, now})},
          else: {:card, places}
    end
  end

  defp ended?(id, :started, _now), do: not running?(id)

  defp ended?(id, {:waiting, since}, now),
    do: now - since > @start_grace_ms and not running?(id)

  # The registry forgets a view a moment after it ends, so ask the process too.
  defp running?(id) do
    case Registry.lookup(Platform.Chat.Registry, {:kit_canvas, self(), "pk-canvas-" <> id}) do
      [{view, _value}] -> Process.alive?(view)
      [] -> false
    end
  end

  # One line per page load, a moment after the first card, so that it can say
  # how many blocks the page has.
  defp log_soon(view) do
    page = self()

    Task.start(fn ->
      Process.sleep(1_000)

      with {:dictionary, dictionary} <- Process.info(page, :dictionary),
           {_key, %{places: places, cards: cards}} <- List.keyfind(dictionary, @key, 0) do
        live = map_size(places)
        cards = MapSet.size(cards)

        Logger.warning(
          "[Plugins.Kit] plugin #{plugin(view)}: #{live + cards} canvas blocks on one page, " <>
            "#{live} live and #{cards} as cards (a page shows at most #{@limit} live)"
        )
      end
    end)

    :ok
  end

  defp plugin(view) do
    case Module.split(view) do
      ["Plugins", name | _rest] -> Macro.underscore(name)
      _other -> inspect(view)
    end
  end
end
