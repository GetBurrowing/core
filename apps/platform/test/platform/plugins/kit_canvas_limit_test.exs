defmodule Platform.Plugins.KitCanvasLimitTest do
  @moduledoc """
  A plugin page with more canvas blocks than it may show live (task 01a2abf4
  stage 3), through a real plugin page loaded by the real loader: the first
  200 blocks are live nested views, every later one is a card with the
  canvas's title and an `Open canvas` link, and the page's own button keeps
  working. Before this, one block too many left the whole page in an error
  state (measured in a browser on 25 Dec 2026; `PlatformWeb.Endpoint` allows
  250 channels per connection, and each live block is one).

  The page shows ONE canvas in every block, so these cases are also "the same
  canvas many times on one page": each block takes its own place, because
  each opens its own channel.

  The counting rules themselves (paging, a removed block, a crashed view) are
  in `Platform.Plugins.Kit.CanvasPlacesTest`, which needs no page.

  NOT async: the plugins directory and the active plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.ExternalUserFixtures

  alias Platform.Chat
  alias Platform.PluginFixtures
  alias Platform.Plugins.Loader
  alias Platform.Tenancy

  @extension """
  defmodule Plugins.KitWall.Extension do
    @moduledoc false
    @behaviour Platform.Extension

    @impl true
    def version, do: "1.0.0"
    @impl true
    def children, do: []
    @impl true
    def canvas_kinds, do: []
    @impl true
    def mcp_tool_bundles, do: []
    @impl true
    def runtime_channel_events, do: []
    @impl true
    def handle_runtime_event(_event, _runtime_id, _payload), do: :ok
    @impl true
    def runtime_disconnected(_runtime_id), do: :ok
    @impl true
    def live_hooks, do: []
    @impl true
    def experiment_surfaces, do: []
    @impl true
    def experiment_metrics, do: %{}
    @impl true
    def migrations_path, do: nil
    @impl true
    def permissions, do: []
    @impl true
    def rail_items, do: []

    @impl true
    def live_pages do
      [
        %{
          prefix: "kit_wall",
          live_view: Plugins.KitWall.Page,
          title: "Kit wall",
          module: :skills,
          permission: "skills.read"
        }
      ]
    end
  end
  """

  # `?canvas=<id>&n=<blocks>&p=<id prefix>`: n blocks of one canvas, in two
  # sections, and a button of the page's own.
  @page """
  defmodule Plugins.KitWall.Page do
    @moduledoc false
    use Phoenix.LiveView

    @impl true
    def mount(_params, session, socket) do
      query = if is_map(session["query"]), do: session["query"], else: %{}
      n = String.to_integer(query["n"] || "1")

      {:ok,
       assign(socket,
         user_id: session["user_id"],
         canvas_id: query["canvas"],
         prefix: query["p"] || "w",
         first: Enum.to_list(1..div(n, 2)//1),
         second: Enum.to_list((div(n, 2) + 1)..n//1),
         presses: 0
       )}
    end

    @impl true
    def handle_event("press", _params, socket),
      do: {:noreply, update(socket, :presses, &(&1 + 1))}

    @impl true
    def render(assigns) do
      ~H\"\"\"
      <div id="kit-wall">
        <button id="kit-wall-press" phx-click="press">Pressed {@presses}</button>
        <section :for={{name, blocks} <- [{"first", @first}, {"second", @second}]} id={"kit-wall-" <> name}>
          <Platform.Plugins.Kit.canvas
            :for={i <- blocks}
            socket={@socket}
            id={@prefix <> Integer.to_string(i)}
            canvas_id={@canvas_id}
            user_id={@user_id}
            min_height={40}
          />
        </section>
      </div>
      \"\"\"
    end
  end
  """

  setup do
    root = PluginFixtures.plugins_dir!()

    PluginFixtures.write_plugin!(root, "kit_wall", [
      {"lib/kit_wall/extension.ex", @extension},
      {"lib/kit_wall/page.ex", @page}
    ])

    {:ok, _module} = Loader.load(root, "kit_wall")

    org = Tenancy.get_org_by_slug!("globex")
    space = channel!(%{org_id: org.id})
    author = add_user!(space.id, create_user!().id)

    {:ok, canvas} =
      Chat.create_canvas(%{
        "space_id" => space.id,
        "created_by" => author.id,
        "title" => "Honey harvest",
        "document" => %{
          "version" => 1,
          "revision" => 1,
          "root" => %{
            "id" => "root",
            "type" => "markdown",
            "props" => %{"content" => "Capped frames: twelve"}
          }
        }
      })

    %{org: org, space: space, canvas: canvas}
  end

  # A member of the canvas's space, and of its org (to open the plugin page).
  defp member!(space, org) do
    user = create_user!()
    plain_member!(user, org)
    add_user!(space.id, user.id)
    user
  end

  # A member of another org: no grant on the canvas at all. (A member of the
  # canvas's own org may read a canvas that lives in one of its channels.)
  defp without_access! do
    user = create_user!()
    slug = "kit-limit-#{System.unique_integer([:positive])}"
    plain_member!(user, %{id: Platform.TenancyFixtures.tenant_org_id(slug)})
    user
  end

  defp open(conn, user, canvas, n, prefix \\ "w") do
    path = "/m/kit_wall?canvas=#{canvas.id}&n=#{n}&p=#{prefix}"
    {:ok, view, _html} = live(login(conn, user.id), path)
    page = find_live_child(view, "ext-page-kit_wall")
    assert page, "the plugin's page is nested"
    page
  end

  defp cards(page) do
    page |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(".pk-canvas-card")
  end

  test "200 blocks are all live", %{conn: conn, space: space, org: org, canvas: canvas} do
    page = open(conn, member!(space, org), canvas, 200)

    assert length(live_children(page)) == 200
    assert Enum.count(cards(page)) == 0
    assert has_element?(find_live_child(page, "pk-canvas-w200"), ".pk-canvas-ready")
  end

  for n <- [201, 300] do
    test "#{n} blocks: 200 are live, the rest are cards, and the page's button works",
         %{conn: conn, space: space, org: org, canvas: canvas} do
      n = unquote(n)
      page = open(conn, member!(space, org), canvas, n)

      assert length(live_children(page)) == 200
      assert Enum.count(cards(page)) == n - 200

      # The live ones show the canvas: nothing was refused.
      assert has_element?(find_live_child(page, "pk-canvas-w1"), ".pk-canvas-ready")
      assert has_element?(find_live_child(page, "pk-canvas-w200"), ".pk-canvas-ready")
      refute find_live_child(page, "pk-canvas-w201")

      # The card: the title and a plain link to the canvas's own page.
      card = "#pk-canvas-card-w#{n}"
      assert has_element?(page, card <> " .pk-canvas-line", "Honey harvest")
      assert has_element?(page, card <> ~s( a[href="/canvases/#{canvas.id}"]), "Open canvas")
      refute render(page) =~ "isn't available"

      # The page itself is alive, before and after.
      assert page |> element("#kit-wall-press") |> render_click() =~ "Pressed 1"
      assert page |> element("#kit-wall-press") |> render_click() =~ "Pressed 2"
      assert length(live_children(page)) == 200
      assert Enum.count(cards(page)) == n - 200
    end
  end

  test "without access, a card is the same element as a live block without access",
       %{conn: conn, canvas: canvas} do
    page = open(conn, without_access!(), canvas, 201)
    assert length(live_children(page)) == 200

    unavailable =
      page
      |> find_live_child("pk-canvas-w200")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(".pk-canvas")
      |> LazyHTML.to_html()

    assert unavailable =~ "pk-canvas-empty"
    assert unavailable =~ "available."
    refute unavailable =~ "pk-canvas-ready"

    last_section =
      page
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#kit-wall-second > .pk-canvas")

    # The one block of the second section that is not a nested view.
    assert Enum.count(last_section) == 1
    assert LazyHTML.to_html(last_section) == unavailable

    html = render(page)
    refute html =~ "Honey harvest"
    refute html =~ "Open canvas"
    refute html =~ "/canvases/"
    assert Enum.count(cards(page)) == 0
  end

  test "two people on the same page do not count towards each other",
       %{conn: conn, space: space, org: org, canvas: canvas} do
    # Each person's page names its blocks differently, as a page that shows
    # each person their own items does: 300 different blocks in all.
    first = open(conn, member!(space, org), canvas, 150, "mine")
    second = open(conn, member!(space, org), canvas, 150, "yours")

    for page <- [first, second] do
      assert length(live_children(page)) == 150
      assert Enum.count(cards(page)) == 0
    end
  end
end
