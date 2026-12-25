defmodule Platform.Plugins.Kit do
  @moduledoc """
  The plugin kit: core's own blocks, for a runtime plugin's page (ADR 0065,
  task 01a24f2c). The one named front door for plugin authors, beside
  `Platform.Plugins.Store` and `Platform.Plugins.Spaces`. A plugin places a
  kit block; core draws what is inside it, so agent-written text in a plugin
  looks and behaves as it does in core and no plugin ships a lookalike.

  ## Components

    * `markdown/1` - agent-written markdown through core's chat pipeline.
    * `canvas/1` - one canvas, live, as a nested core LiveView
      (`Platform.Plugins.Kit.CanvasLive`).

  ## Why this module lives under `lib/platform/plugins/`

  Core's main stylesheet (`assets/css/app.css`) is built by Tailwind from the
  sources it names with `@source`, and this directory is not one of them. So
  nothing written here, classes or words, can reach that build or change the
  stylesheet's digest, and `/admin` and every page of an install without
  plugins stay byte-identical. The kit's own rules live in
  `priv/plugin_kit/kit.css`, served at `/plugin-kit/kit.css`. On an install
  with a runtime plugin on, the root layout links it in the document head
  for a signed-in, non-external person (`Platform.Plugins.kit_in_head?/1`,
  task 01a25388), so the kit is applied before a plugin's page first paints;
  a plugin's page links it again in its body (`PlatformWeb.ExtensionPageLive`,
  same URL). An install without plugins links it nowhere. It is a
  `Phoenix.Component` outside `lib/platform_web/` on purpose: a deliberate
  exception to the web/non-web split, pinned by
  `test/platform_web/plugin_kit_isolation_test.exs`.

  ## The stylesheet

  Every rule is scoped under `.pk-markdown` (or `.pk-canvas`), plus one
  `@keyframes pk-still-reveal`, and uses only core's CSS custom properties.
  Nothing in it matches outside a kit block, which is what lets the head link
  above sit on every core page of a plugins-on install without changing how
  that page looks. A plugin's own stylesheet links after it and
  styles the outside of a kit block only (its root's width and margin),
  never what is inside.
  """
  use Phoenix.Component

  alias Platform.Chat.CanvasAccess
  alias Platform.Chat.ContentRenderer
  alias Platform.Plugins.Kit.CanvasPlaces

  @stylesheet_path Path.expand("../../../priv/plugin_kit/kit.css", __DIR__)
  @external_resource @stylesheet_path
  @stylesheet File.read!(@stylesheet_path)
  @stylesheet_version :sha256
                      |> :crypto.hash(@stylesheet)
                      |> Base.encode16(case: :lower)
                      |> binary_part(0, 12)

  # Core's chat markdown wrapper, as `Platform.Chat.Canvas.Kinds.Markdown`
  # renders it. Already in app.css: that kinds directory is a Tailwind source.
  @compact_classes "prose prose-sm max-w-none text-sm text-base-content chat-markdown"

  @doc "The kit stylesheet's contents (`priv/plugin_kit/kit.css`)."
  @spec stylesheet() :: String.t()
  def stylesheet, do: @stylesheet

  @doc "The first 12 hex characters of the stylesheet's sha256."
  @spec stylesheet_version() :: String.t()
  def stylesheet_version, do: @stylesheet_version

  @doc """
  The words for a kit component, for a person reading the Admin > Plugins
  row of a plugin a kit change switched off (`Platform.Plugins.Loader.Checks`):
  `"the markdown block"`, `"the canvas block"`. A component without words
  here answers nil, and the reason then says "a kit component". A new
  component gets its words here, where it is defined. Never a module path.
  """
  @spec component_label(atom()) :: String.t() | nil
  def component_label(:markdown), do: "the markdown block"
  def component_label(:canvas), do: "the canvas block"
  def component_label(_component), do: nil

  @doc "The path the stylesheet is served at, cache-busted by its version."
  @spec stylesheet_url() :: String.t()
  def stylesheet_url, do: "/plugin-kit/kit.css?v=" <> @stylesheet_version

  @doc """
  Agent-written markdown, rendered by core's chat pipeline
  (`Platform.Chat.ContentRenderer.render_message/2`: Earmark, sanitising,
  mentions, code blocks).

    * `text` - the markdown. `nil`, `""` or only whitespace renders nothing
      at all: no element. The plugin's own empty state says what is missing.
    * `density` - `:compact` (default), core's chat look, for a short note;
      or `:reading`, base size, full ink, line height 1.6 and a measure of
      68ch, for a document.
    * `heading_level` - the level (1 to 5) of the plugin's page heading the
      block sits under; default 1. Every heading moves down by it, capped at
      `h6`: at the default an agent's `#` becomes `h2`.
    * `class` - added to the block's root element only. Style the block's
      outside (width, margin) with it, never its inside.
    * `id` - the root element's id.

  The block has no frame: no border, header or background. It never clamps
  or scrolls as a whole. A wide table scrolls sideways inside its own
  focusable region, a code block inside itself, and links wrap. Unsafe html
  is removed silently, as in chat.
  """
  attr :text, :string, required: true
  attr :density, :atom, default: :compact, values: [:compact, :reading]
  attr :heading_level, :integer, default: 1, values: [1, 2, 3, 4, 5]
  attr :class, :string, default: nil
  attr :id, :string, default: nil

  def markdown(assigns) do
    assigns = assign(assigns, :html, markdown_html(assigns.text, assigns.heading_level))

    ~H"""
    <div :if={@html} id={@id} class={[root_classes(@density), @class]}>{@html}</div>
    """
  end

  @doc """
  One canvas, live, inside a plugin's page: a nested LiveView
  (`Platform.Plugins.Kit.CanvasLive`) that reads the canvas for the viewer,
  draws it with core's renderer and keeps it current as people edit it.

    * `socket` - the plugin page's `@socket`.
    * `id` - unique on the page; the nested view's id is `"pk-canvas-" <> id`.
    * `canvas_id` - the canvas to show.
    * `user_id` - the viewer: the `"user_id"` from the plugin page's session.
      The canvas is read with that person's access, never more.
    * `min_height` - pixels reserved while it loads and when it cannot show;
      default 240.
    * `class` - added to the block's root element only (the `.pk-canvas`
      element inside the nested view: LiveView's own container for a nested
      view is `display: contents`, so it has no box to style).

  While loading it says `Loading canvas…`, and after 10 seconds adds
  `Still loading.` with `Try again`. A canvas that is missing or that the
  viewer cannot open shows `This canvas isn't available.`; a failed load
  shows `Couldn't load this canvas.` with `Try again`. The block has no frame
  of its own.
  """
  attr :socket, :any, required: true
  attr :id, :string, required: true
  attr :canvas_id, :string, required: true
  attr :user_id, :string, required: true
  attr :min_height, :integer, default: 240
  attr :class, :string, default: nil

  def canvas(assigns) do
    # A page shows at most 200 canvases live; see `CanvasPlaces` for why.
    assigns = assign(assigns, :place, CanvasPlaces.request(assigns.socket, assigns.id))

    ~H"""
    <%= if @place == :live do %>
      {live_render(@socket, Platform.Plugins.Kit.CanvasLive,
        id: "pk-canvas-" <> @id,
        session: %{
          "canvas_id" => @canvas_id,
          "user_id" => @user_id,
          "min_height" => @min_height,
          "class" => @class
        }
      )}
    <% else %>
      <.canvas_card
        id={@id}
        canvas_id={@canvas_id}
        title={card_title(@canvas_id, @user_id)}
        min_height={@min_height}
        class={@class}
      />
    <% end %>
    """
  end

  # The card a block is drawn as when the page already shows 200 canvases
  # live: the canvas's title and a link that opens the canvas on its own
  # page. It is plain markup and opens no channel. For a viewer who may not
  # open the canvas, or a canvas that is gone, it is the same element with
  # the same one line as the live block in that case
  # (`CanvasLive`'s unavailable state), so a card reveals nothing more.
  attr :id, :string, required: true
  attr :canvas_id, :string, required: true
  attr :title, :string, default: nil
  attr :min_height, :integer, default: 240
  attr :class, :string, default: nil

  defp canvas_card(%{title: nil} = assigns) do
    ~H"""
    <div class={["pk-canvas pk-canvas-empty", @class]} style={"min-height:#{@min_height}px"}>
      <p class="pk-canvas-line">This canvas isn't available.</p>
    </div>
    """
  end

  defp canvas_card(assigns) do
    ~H"""
    <div
      id={"pk-canvas-card-" <> @id}
      class={["pk-canvas pk-canvas-empty pk-canvas-card", @class]}
    >
      <p class="pk-canvas-line">{@title}</p>
      <p class="pk-canvas-line">
        <a href={"/canvases/" <> @canvas_id} class="pk-canvas-retry">Open canvas</a>
      </p>
    </div>
    """
  end

  # Read with the viewer's own access, once per page process, and never
  # audited: a card is not a read of the canvas's content.
  defp card_title(canvas_id, user_id) when is_binary(canvas_id) and is_binary(user_id) do
    key = {__MODULE__, :card_title, canvas_id, user_id}

    with nil <- Process.get(key) do
      fetch =
        Application.get_env(:platform, :plugin_kit_canvas_fetch, &CanvasAccess.fetch_for_viewer/3)

      title =
        try do
          case fetch.(canvas_id, {:user, user_id}, audit: false) do
            {:ok, %{title: title}, _level} when is_binary(title) and title != "" -> title
            {:ok, _canvas, _level} -> "Canvas"
            _refused -> false
          end
        rescue
          _error -> false
        end

      Process.put(key, title)
      title
    end || nil
  end

  defp card_title(_canvas_id, _user_id), do: nil

  defp root_classes(:reading), do: "pk-markdown pk-reading"
  defp root_classes(_compact), do: "pk-markdown pk-compact " <> @compact_classes

  defp markdown_html(text, heading_level) when is_binary(text) do
    if String.trim(text) == "" do
      nil
    else
      text
      |> ContentRenderer.render_message(headings: :keep)
      |> Phoenix.HTML.safe_to_string()
      |> shift_headings(heading_level)
      |> wrap_tables()
      |> focusable_code()
      |> Phoenix.HTML.raw()
    end
  end

  defp markdown_html(_text, _heading_level), do: nil

  # Real heading tags only, opening and closing: escaped text inside a code
  # block is `&lt;h1&gt;`, which this never matches.
  defp shift_headings(html, by) do
    Regex.replace(~r/<(\/?)h([1-6])(?=[\s>])/i, html, fn _tag, slash, level ->
      "<#{slash}h#{min(String.to_integer(level) + by, 6)}"
    end)
  end

  defp wrap_tables(html) do
    Regex.replace(~r/<table\b.*?<\/table>/is, html, fn table ->
      ~s(<div class="pk-scroll" tabindex="0" role="region" aria-label="Table">) <>
        table <> "</div>"
    end)
  end

  defp focusable_code(html) do
    Regex.replace(~r/<pre(?=[\s>])/i, html, ~s(<pre tabindex="0" aria-label="Code"))
  end
end
