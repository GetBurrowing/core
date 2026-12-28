defmodule Platform.Plugins.Kit.CanvasLive do
  @moduledoc """
  The kit's canvas block (`Platform.Plugins.Kit.canvas/1`, task 01a24f2c
  stage 2): a nested LiveView that shows one canvas inside a plugin's page.
  It is a LiveView, not a function component, so that edits land in place
  without the plugin subscribing to anything, and so that a crash here stays
  here instead of taking the plugin's page down.

  Kept under `lib/platform/plugins/`, like `Platform.Plugins.Kit`, so no
  class string written here reaches core's Tailwind build. Its own classes
  (`pk-canvas*`, `pk-still`) are styled only in `priv/plugin_kit/kit.css`.
  The canvas itself is drawn by core's renderer
  (`PlatformWeb.Chat.CanvasRenderer.canvas_document/1`), with core's classes
  and core's hooks: a deliberate dependency of this `lib/platform` module on
  `PlatformWeb`, recorded in
  `0065-runtime-plugins.md § 13. Plugin kit (task 01a24f2c, 2026-12-07)`.

  ## States (design canvas 01a24f33, "States > Canvas block")

    * C1, not connected: the reserved area with `Loading canvas…`. No
      database read happens here.
    * C1b: inside C1, `Still loading.` and a `Try again` link to the current
      page. The kit stylesheet hides that line and reveals it with a CSS
      animation after a 10 second delay, so it appears even when the socket
      never connects and no script runs. The link is a plain `href=""`, not a
      `phx-click`, for the same reason. 10 seconds is the kit's value for
      "still loading".
    * C2: the canvas, drawn as core's standalone canvas page draws it.
      `canvas_action_click` and `canvas_form_submit` are logged read-only
      no-ops, as on the Tasks steering panel. There is no click-to-open.
    * C3: the connected mount subscribes to the canvas. `{:canvas_updated, _}`
      and `{:canvas_patched, ...}` re-assign it, so an edit lands by diff
      with no toast and no remount.
    * C4: the canvas is missing, or the viewer cannot read it. Both produce
      the same one line, `This canvas isn't available.`, with no button, so
      the block reveals nothing about whether the canvas exists.
      `CanvasAccess.fetch_for_viewer/3` returns `:not_found` for one and
      `:forbidden` for the other; both map here.
    * C4b: any other result, or a raise while fetching: `Couldn't load this
      canvas.` and a `Try again` button that fetches again.

  ## Audit

  The fetch runs on the connected mount. It records the read (the
  `:audit` option of `fetch_for_viewer/3`) only on the first connected mount
  of a page load (LiveView's `_mounts` connect param is 0). A reconnect
  fetches again without minting a second audit row.

  ## Test seam

  `Application.get_env(:platform, :plugin_kit_canvas_fetch)`, read at call
  time, replaces `CanvasAccess.fetch_for_viewer/3` (same arity). Unset in
  every environment but tests.
  """
  use Phoenix.LiveView

  require Logger

  alias Platform.Chat.Canvas.Server, as: CanvasServer
  alias Platform.Chat.CanvasAccess
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias PlatformWeb.Chat.CanvasRenderer

  @default_min_height 240

  @impl true
  def mount(_params, session, socket) do
    socket =
      socket
      |> assign(:canvas_id, session["canvas_id"])
      |> assign(:user_id, session["user_id"])
      |> assign(:min_height, min_height(session["min_height"]))
      |> assign(:class, if(is_binary(session["class"]), do: session["class"]))
      |> assign(:canvas, nil)
      |> assign(:state, :loading)
      # The block's own id, so that the same canvas in two blocks of one page
      # does not draw two elements with one id.
      |> assign(:dom_id, socket.id)

    if connected?(socket) do
      # The page counts its live blocks (`Platform.Plugins.Kit.CanvasPlaces`).
      Platform.Plugins.Kit.CanvasPlaces.started(socket)
      {:ok, fetch(socket, first_mount?(socket))}
    else
      {:ok, socket}
    end
  end

  defp min_height(n) when is_integer(n) and n >= 0 and n <= 4000, do: n
  defp min_height(_), do: @default_min_height

  defp first_mount?(socket) do
    case get_connect_params(socket) do
      %{"_mounts" => n} when is_integer(n) -> n == 0
      _ -> true
    end
  end

  defp fetch(%{assigns: %{canvas_id: id, user_id: user_id}} = socket, audit?)
       when is_binary(id) and is_binary(user_id) do
    fetcher =
      Application.get_env(:platform, :plugin_kit_canvas_fetch, &CanvasAccess.fetch_for_viewer/3)

    result =
      try do
        fetcher.(id, {:user, user_id}, audit: audit?)
      rescue
        error -> {:raised, error}
      end

    case result do
      {:ok, canvas, _level} ->
        if socket.assigns.canvas == nil, do: ChatPubSub.subscribe_canvas(canvas.id)
        socket |> assign(:canvas, canvas) |> assign(:state, :ready)

      {:error, reason} when reason in [:not_found, :forbidden] ->
        assign(socket, :state, :unavailable)

      other ->
        Logger.warning(
          "[Plugins.Kit.CanvasLive] canvas fetch failed: #{inspect(other, limit: 5)}"
        )

        assign(socket, :state, :error)
    end
  end

  defp fetch(socket, _audit?), do: assign(socket, :state, :unavailable)

  @impl true
  def handle_event("retry", _params, socket), do: {:noreply, fetch(socket, true)}

  # Read-only, as on core's standalone canvas page and the Tasks steering
  # panel (`PlatformWeb.Tasks.SteeringComponent`): the click is logged and
  # changes nothing. Two literal heads, so a click never crashes the block.
  def handle_event("canvas_action_click", params, socket) do
    Logger.info(
      "[Plugins.Kit.CanvasLive] canvas_action_click ignored (read-only) canvas_id=#{inspect(params["canvas-id"])} node_id=#{inspect(params["node-id"])} action=#{inspect(params["action"])}"
    )

    {:noreply, socket}
  end

  def handle_event("canvas_form_submit", params, socket) do
    Logger.info(
      "[Plugins.Kit.CanvasLive] canvas_form_submit ignored (read-only) canvas_id=#{inspect(params["canvas-id"])} node_id=#{inspect(params["node-id"])}"
    )

    {:noreply, socket}
  end

  @impl true
  def handle_info(
        {:canvas_updated, %{id: id} = canvas},
        %{assigns: %{canvas: %{id: id}}} = socket
      ) do
    {:noreply, assign(socket, :canvas, canvas)}
  end

  def handle_info(
        {:canvas_patched, id, _revision, _ops},
        %{assigns: %{canvas: %{id: id} = canvas}} = socket
      ) do
    case CanvasServer.describe(id) do
      {:ok, %{document: document}} ->
        {:noreply, assign(socket, :canvas, %{canvas | document: document})}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:canvas_deleted, %{id: id}}, %{assigns: %{canvas: %{id: id}}} = socket) do
    ChatPubSub.unsubscribe_canvas(id)
    {:noreply, socket |> assign(:canvas, nil) |> assign(:state, :unavailable)}
  end

  # A vote or feedback on a `vote` node (task 01a2b8c9) reloads its tallies.
  def handle_info(
        {:canvas_responses_changed, id, _key},
        %{assigns: %{canvas: %{id: id}}} = socket
      ) do
    PlatformWeb.Components.Canvases.VoteNode.refresh(id)
    {:noreply, socket}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def render(%{state: :loading} = assigns) do
    ~H"""
    <div
      class={["pk-canvas pk-canvas-loading", @class]}
      role="region"
      aria-busy="true"
      aria-label="Loading canvas…"
      style={"min-height:#{@min_height}px"}
    >
      <p class="pk-canvas-line">Loading canvas…</p>
      <p class="pk-canvas-line pk-still">
        Still loading. <a href="" class="pk-canvas-retry">Try again</a>
      </p>
    </div>
    """
  end

  def render(%{state: :ready} = assigns) do
    ~H"""
    <div class={["pk-canvas pk-canvas-ready", @class]} style={"min-height:#{@min_height}px"}>
      <CanvasRenderer.canvas_document canvas={@canvas} inline={false} dom_id_base={@dom_id} />
    </div>
    """
  end

  def render(%{state: :unavailable} = assigns) do
    ~H"""
    <div class={["pk-canvas pk-canvas-empty", @class]} style={"min-height:#{@min_height}px"}>
      <p class="pk-canvas-line">This canvas isn't available.</p>
    </div>
    """
  end

  def render(%{state: :error} = assigns) do
    ~H"""
    <div class={["pk-canvas pk-canvas-empty", @class]} style={"min-height:#{@min_height}px"}>
      <p class="pk-canvas-line">
        Couldn't load this canvas.
        <button type="button" phx-click="retry" class="pk-canvas-retry">Try again</button>
      </p>
    </div>
    """
  end
end
