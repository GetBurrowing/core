defmodule Platform.Plugins.KitCanvasTest do
  @moduledoc """
  `Platform.Plugins.Kit.canvas/1` and `Platform.Plugins.Kit.CanvasLive`
  (task 01a24f2c stage 2, design canvas 01a24f33 "States > Canvas block"),
  driven through the `kit_probe` fixture's page at `/m/kit_probe`, with the
  plugin loaded by the real loader. The page shows the canvases its query
  names (`?c1=<id>`), each in a nested view `pk-canvas-<key>` inside the
  plugin's own nested view.

  POSITIVE CONTROL: a member of the canvas's space sees its content (C2), so
  each C4 below is a refusal on a page that can show a canvas.

  NOT async: the plugins directory, the active plugin list and the
  `:plugin_kit_canvas_fetch` seam are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.ExternalUserFixtures

  alias Platform.Audit
  alias Platform.Chat
  alias Platform.PluginFixtures
  alias Platform.Plugins.Loader
  alias Platform.Tenancy

  setup do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "kit_probe")
    {:ok, _module} = Loader.load(root, "kit_probe")

    on_exit(fn -> Application.delete_env(:platform, :plugin_kit_canvas_fetch) end)

    org = Tenancy.get_org_by_slug!("globex")
    space = channel!(%{org_id: org.id})
    %{org: org, space: space}
  end

  defp bee_canvas!(space, text) do
    author = add_user!(space.id, create_user!().id)

    {:ok, canvas} =
      Chat.create_canvas(%{
        "space_id" => space.id,
        "created_by" => author.id,
        "title" => "Honey harvest",
        "document" => doc(text)
      })

    canvas
  end

  defp doc(text) do
    %{
      "version" => 1,
      "revision" => 1,
      "root" => %{
        "id" => "root",
        "type" => "stack",
        "props" => %{},
        "children" => [
          %{"id" => "md", "type" => "markdown", "props" => %{"content" => text}},
          %{
            "id" => "go",
            "type" => "action_row",
            "props" => %{"actions" => [%{"label" => "Extract the frames", "value" => "extract"}]}
          }
        ]
      }
    }
  end

  # A member of the canvas's space, and of its org (to open the plugin page).
  defp member!(space, org) do
    user = create_user!()
    plain_member!(user, org)
    add_user!(space.id, user.id)
    user
  end

  # A member of another org: no grant on the canvas at all.
  defp outsider! do
    user = create_user!()

    plain_member!(user, %{
      id:
        Platform.TenancyFixtures.tenant_org_id("kit-canvas-#{System.unique_integer([:positive])}")
    })

    user
  end

  defp open(conn, user, canvas_id) do
    {:ok, view, html} = live(login(conn, user.id), "/m/kit_probe?c1=#{canvas_id}")
    page = find_live_child(view, "ext-page-kit_probe")
    assert page, "the plugin's page is nested"
    block = find_live_child(page, "pk-canvas-c1")
    assert block, "the kit canvas block is nested in the plugin's page"
    %{view: view, page: page, block: block, html: html}
  end

  # The block's own element, which is what a person sees. The nested view's
  # container carries per-view session tokens, so compare inside it.
  defp block_markup(block) do
    block
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".pk-canvas")
    |> LazyHTML.to_html()
  end

  describe "C1: the disconnected render" do
    test "reserves the area with the loading words and aria-busy, and reads no canvas",
         %{conn: conn, space: space, org: org} do
      canvas = bee_canvas!(space, "Capped frames: twelve")
      user = member!(space, org)

      html = conn |> login(user.id) |> get("/m/kit_probe?c1=#{canvas.id}") |> html_response(200)
      doc = LazyHTML.from_document(html)

      loading =
        LazyHTML.query(doc, "#pk-canvas-c1 .pk-canvas.pk-canvas-loading[aria-busy='true']")

      assert Enum.count(loading) == 1
      [style] = LazyHTML.attribute(loading, "style")
      assert style =~ "min-height:240px"
      assert LazyHTML.text(loading) =~ "Loading canvas…"
      assert LazyHTML.text(loading) =~ "Still loading."
      # C1b's Try again is a plain link to this page: no socket is needed.
      assert doc |> LazyHTML.query("#pk-canvas-c1 .pk-still a[href='']") |> Enum.count() == 1
      refute html =~ "Capped frames: twelve"
    end
  end

  describe "C2 and C3: a canvas the viewer can read" do
    test "a member of the space sees the canvas content with no kit frame",
         %{conn: conn, space: space, org: org} do
      canvas = bee_canvas!(space, "Capped frames: twelve")
      %{block: block} = open(conn, member!(space, org), canvas.id)

      assert has_element?(block, ".pk-canvas.pk-canvas-ready", "Capped frames: twelve")
      # `class` lands on the block's root, once.
      assert has_element?(block, ".pk-canvas.kit-probe-canvas")

      assert block
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(".kit-probe-canvas")
             |> Enum.count() == 1

      refute has_element?(block, "[aria-busy='true']")
      refute render(block) =~ "border-dashed"
    end

    test "an edit lands in place without remounting the block",
         %{conn: conn, space: space, org: org} do
      canvas = bee_canvas!(space, "Capped frames: twelve")
      %{block: block} = open(conn, member!(space, org), canvas.id)
      pid = block.pid

      {:ok, updated} =
        Chat.update_canvas(:system, canvas, %{"document" => doc("Capped frames: twenty")})

      Chat.publish_canvas_updated(updated)

      assert render(block) =~ "Capped frames: twenty"
      refute render(block) =~ "Capped frames: twelve"
      assert block.pid == pid
      assert Process.alive?(pid)
    end

    test "an action click and a form submit leave the block alive",
         %{conn: conn, space: space, org: org} do
      canvas = bee_canvas!(space, "Capped frames: twelve")
      %{block: block} = open(conn, member!(space, org), canvas.id)

      render_hook(block, "canvas_action_click", %{
        "canvas-id" => canvas.id,
        "node-id" => "go",
        "action" => "extract"
      })

      render_hook(block, "canvas_form_submit", %{"canvas-id" => canvas.id, "node-id" => "go"})

      assert Process.alive?(block.pid)
      assert render(block) =~ "Capped frames: twelve"
    end
  end

  describe "C4: missing or not readable" do
    test "a viewer with no grant gets one line and no button", %{conn: conn, space: space} do
      canvas = bee_canvas!(space, "Capped frames: twelve")
      %{block: block} = open(conn, outsider!(), canvas.id)

      assert has_element?(block, ".pk-canvas", "This canvas isn't available.")
      refute has_element?(block, "button")
      refute has_element?(block, "a")
      refute render(block) =~ "Capped frames"
    end

    test "a canvas that does not exist renders markup byte-identical to a denied one",
         %{conn: conn, space: space} do
      canvas = bee_canvas!(space, "Capped frames: twelve")
      outsider = outsider!()

      denied = conn |> open(outsider, canvas.id) |> Map.fetch!(:block) |> block_markup()

      missing =
        build_conn()
        |> open(outsider, Ecto.UUID.generate())
        |> Map.fetch!(:block)
        |> block_markup()

      assert denied =~ "This canvas isn&#39;t available."
      assert denied == missing
    end
  end

  describe "C4b: a failed load" do
    test "a raise while fetching shows the error line and Try again, which then loads it",
         %{conn: conn, space: space, org: org} do
      canvas = bee_canvas!(space, "Capped frames: twelve")

      Application.put_env(:platform, :plugin_kit_canvas_fetch, fn _id, _viewer, _opts ->
        raise "db down"
      end)

      %{block: block} = open(conn, member!(space, org), canvas.id)
      assert has_element?(block, ".pk-canvas", "Couldn't load this canvas.")
      assert has_element?(block, "button[phx-click='retry']", "Try again")
      refute render(block) =~ "Capped frames"

      Application.delete_env(:platform, :plugin_kit_canvas_fetch)
      block |> element("button[phx-click='retry']") |> render_click()

      assert has_element?(block, ".pk-canvas.pk-canvas-ready", "Capped frames: twelve")
    end
  end

  describe "audit" do
    test "an org reader's page load mints exactly one read row",
         %{conn: conn, space: space, org: org} do
      canvas = bee_canvas!(space, "Capped frames: twelve")
      reader = create_user!()
      plain_member!(reader, org)

      %{block: block} = open(conn, reader, canvas.id)
      assert has_element?(block, ".pk-canvas-ready", "Capped frames: twelve")
      assert [row] = Audit.list(resource_type: "canvas", resource_id: canvas.id)
      assert row.actor_id == reader.id

      # LiveViewTest always joins with `_mounts` 0, so the reconnect case is
      # driven below against the mount itself.
    end

    test "only the first connected mount asks for the audit; a reconnect fetches without it" do
      test_pid = self()

      Application.put_env(:platform, :plugin_kit_canvas_fetch, fn id, viewer, opts ->
        send(test_pid, {:fetched, id, viewer, opts})
        {:error, :not_found}
      end)

      session = %{"canvas_id" => "c-1", "user_id" => "u-1", "min_height" => 240}

      for {mounts, audit?} <- [{0, true}, {1, false}, {3, false}] do
        socket = %Phoenix.LiveView.Socket{
          transport_pid: self(),
          private: %{connect_params: %{"_mounts" => mounts}, live_temp: %{}}
        }

        {:ok, socket} = Platform.Plugins.Kit.CanvasLive.mount(%{}, session, socket)
        assert socket.assigns.state == :unavailable
        assert_received {:fetched, "c-1", {:user, "u-1"}, opts}
        assert Keyword.fetch!(opts, :audit) == audit?, "_mounts #{mounts}"
      end

      # Not connected: no fetch at all (C1 reads nothing).
      {:ok, socket} =
        Platform.Plugins.Kit.CanvasLive.mount(%{}, session, %Phoenix.LiveView.Socket{
          private: %{live_temp: %{}}
        })

      assert socket.assigns.state == :loading
      refute_received {:fetched, _, _, _}
    end
  end
end
