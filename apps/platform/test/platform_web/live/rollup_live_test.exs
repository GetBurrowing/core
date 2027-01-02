defmodule PlatformWeb.RollupLiveTest do
  @moduledoc """
  Headquarters' rollup screens (task 01a23287 stage 5): every inventory
  string of the stage, verbatim, in each state, plus role gating and the
  knowledge-base export. `async: false`: the link state cache is node-wide.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.InsightFixtures
  import Platform.TenancyFixtures

  alias Platform.Repo
  alias Platform.Rollup.{Child, ChildLimit, CurationState, Entry, EntrySection, FeedItem, Link}
  alias Platform.Rollup.RollupFixtures

  @a "0b7f1c4e-0000-4000-8000-00000000000a"
  @b "0b7f1c4e-0000-4000-8000-00000000000b"
  @c "0b7f1c4e-0000-4000-8000-00000000000c"
  @d "0b7f1c4e-0000-4000-8000-00000000000d"
  @e "0b7f1c4e-0000-4000-8000-00000000000e"
  # The space that Location B's one limit names.
  @limit_target "0b7f1c4e-0000-4000-8000-00000000beef"

  setup do
    Link.reset_cache()
    on_exit(&Link.reset_cache/0)
    :ok
  end

  defp conn_for(conn, user), do: init_test_session(conn, %{"current_user_id" => user.id})

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp children do
    [
      %{
        "install_id" => @a,
        "name" => "Location A",
        "linked_by" => "An Operator",
        "linked_at" => "2026-11-20T10:00:00Z"
      },
      %{"install_id" => @b, "name" => "Location B"},
      %{"install_id" => @c, "name" => "Location C"},
      %{"install_id" => @d, "name" => "Location D"},
      %{
        "install_id" => @e,
        "name" => "Location E",
        "status" => "unlinked",
        "unlinked_by" => "An Operator",
        "unlinked_at" => "2026-11-30T09:00:00Z"
      }
    ]
  end

  defp intake!(id, last, outcomes \\ ["accepted"]) do
    Repo.insert!(%Child{
      child_install_id: id,
      last_received_at: last,
      recent_outcomes:
        Enum.map(outcomes, &%{"outcome" => &1, "at" => DateTime.to_iso8601(ago(3600))})
    })
  end

  defp limit!(id, category, target \\ nil) do
    Repo.insert!(%ChildLimit{
      child_install_id: id,
      category: category,
      target_id: target,
      set_by: "B. Admin",
      set_at: ago(600)
    })
  end

  # HQ linked to A (current), B (one space limit), C (late), D (failing),
  # E (unlinked record).
  defp four_locations!(opts \\ []) do
    RollupFixtures.parent!(children(), opts)
    intake!(@a, ago(2 * 3600 - 60))
    intake!(@b, ago(3 * 60))
    limit!(@b, "space", @limit_target)
    intake!(@c, ago(2 * 86_400))
    intake!(@d, ago(5 * 86_400), ["refused", "refused", "refused"])
    :ok
  end

  defp entry!(title, sections) do
    entry = Repo.insert!(%Entry{key: String.downcase(title), title: title, curator_version: "v1"})

    sections
    |> Enum.with_index()
    |> Enum.each(fn {{loc, name, item_id, body}, i} ->
      Repo.insert!(%EntrySection{
        entry_id: entry.id,
        position: i,
        location_install_id: loc,
        location_name: name,
        location_url: "http://#{String.downcase(String.replace(name, " ", "-"))}.test",
        source_item_ids: [item_id],
        sources: [%{"item_id" => item_id, "url" => "http://loc.test/items/#{item_id}"}],
        body: body
      })
    end)

    entry
  end

  defp feed_item!(child, item_id, body, attrs \\ %{}) do
    Repo.insert!(
      struct(
        %FeedItem{
          child_install_id: child,
          item_id: item_id,
          kind: "message",
          body: body,
          url: "http://loc.test/items/#{item_id}",
          updated_at: ~U[2026-12-01 10:00:00.000000Z],
          received_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  describe "role gating" do
    test "a never-linked install and a location get 404 on every /rollup route", %{conn: conn} do
      admin = root_admin!()
      unknown = conn |> conn_for(admin) |> get("/rollup-no-such-route")
      assert unknown.status == 404

      paths = [
        "/rollup",
        "/rollup/entries/x",
        "/rollup/sources/x",
        "/rollup/export/knowledge-base"
      ]

      for path <- paths do
        res = conn |> conn_for(admin) |> get(path)
        assert {res.status, res.resp_body} == {404, unknown.resp_body}, path
      end

      {:ok, _} =
        Link.apply_link(%{
          "rollup" => %{
            "role" => "child",
            "status" => "linked",
            "hq" => %{"feed_url" => "http://hq.test/api/rollup/v1/feed", "token" => nil}
          }
        })

      for path <- paths do
        res = conn |> conn_for(admin) |> get(path)
        assert {res.status, res.resp_body} == {404, unknown.resp_body}, path
      end

      # Control: on headquarters the page answers.
      four_locations!()
      assert conn |> conn_for(admin) |> get("/rollup") |> html_response(200) =~ "Locations"
    end

    test "the on_mount guard raises a 404 when the role changes under a mount" do
      socket = %Phoenix.LiveView.Socket{}

      assert_raise PlatformWeb.Plugs.RollupRoleGate.NotFoundError, fn ->
        PlatformWeb.Plugs.RollupRoleGate.on_mount(:parent, %{}, %{}, socket)
      end

      four_locations!()
      assert {:cont, _} = PlatformWeb.Plugs.RollupRoleGate.on_mount(:parent, %{}, %{}, socket)
    end

    test "the Locations rail item renders only on headquarters", %{conn: conn} do
      admin = root_admin!()
      {:ok, _view, html} = conn |> conn_for(admin) |> live(~p"/tasks")
      refute html =~ ~s(href="/rollup")
      refute html =~ "Locations"

      four_locations!()
      Link.reset_cache()
      {:ok, _view, html} = conn |> conn_for(admin) |> live(~p"/tasks")
      assert html =~ ~s(href="/rollup")
      assert html =~ "Locations"
    end
  end

  describe "Locations" do
    test "every row state, each mark with its words", %{conn: conn} do
      four_locations!()
      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/rollup")
      html = render_async(view)

      assert view |> element(~s([data-role="locations"] h2)) |> render() =~ "Locations"
      assert view |> element(~s([data-role="locations-count"])) |> render() =~ "4 linked"

      a = view |> element(~s([data-role="location-row"][data-state="current"])) |> render()
      assert a =~ "Location A"
      assert a =~ "last update 1 h ago · linked by An Operator on Nov 20, 2026"

      b = view |> element(~s([data-role="location-row"][data-state="limit"])) |> render()
      assert b =~ "Location B"
      assert b =~ "last update 3 min ago ·"
      assert b =~ ~s(data-mark="limit">ⓘ</span> 1 limit)
      assert b =~ "text-info"

      c = view |> element(~s([data-role="location-row"][data-state="late"])) |> render()
      assert c =~ ~s(data-mark="late">▲</span> last update 2 days ago)
      assert c =~ "text-warning"

      d = view |> element(~s([data-role="location-row"][data-state="failing"])) |> render()

      assert d =~
               ~r/data-mark="failing">✕<\/span> updates failing since \w{3} \d+, \d{4} \d\d:\d\d UTC/

      # The glyph alone is in the error token; its words are base-content.
      assert d =~ ~s(class="text-error font-semibold")
      assert d =~ ~s(<span class="text-sm text-base-content" data-role="location-status">)

      e = view |> element(~s([data-role="location-row"][data-state="unlinked"])) |> render()
      assert e =~ "Unlinked by An Operator on Nov 30, 2026"

      # A limited space is never named: the row says "1 limit".
      # The page also carries values made per request (the signed session
      # tokens, the view's random id, the signed-in user's id) and one of them
      # can contain "beef" by chance. Only those are taken out; the limited
      # space's own id is kept.
      clean = fn page ->
        page
        |> Platform.Regression.RenderedPageRedaction.redact()
        |> Platform.UuidFreeText.strip(keep: [@limit_target])
      end

      # control: the same cleaning still lets a real leak through to the check
      assert clean.(html <> @limit_target) =~ "beef"
      html = clean.(html)
      refute html =~ "beef"
      # No colour per location: no inline colour anywhere in the list.
      refute view |> element(~s([data-role="locations"])) |> render() =~ "style="
    end

    test "the coverage line renders Coverage verbatim, with Show which", %{conn: conn} do
      four_locations!()
      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/rollup")
      render_async(view)

      line = view |> element("#coverage-locations") |> render()
      assert line =~ "Location B limits 1 space, so this may leave it out."
      assert line =~ "2 locations haven" or line =~ "Location C hasn"
      assert line =~ ~r/Updates from Location D are failing, so this leaves out anything since/
    end

    test "several of a kind: the counted form and Show which", %{conn: conn} do
      RollupFixtures.parent!(children())
      intake!(@a, ago(60))
      intake!(@b, ago(60))
      intake!(@c, ago(60))
      intake!(@d, ago(60))
      limit!(@a, "messages")
      limit!(@b, "journal")

      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/rollup")
      render_async(view)
      line = view |> element("#coverage-locations") |> render()
      assert line =~ "2 locations have limits."
      assert line =~ "Show which"
      assert line =~ "Location A limits messages, so this may leave it out."
      assert line =~ "Location B limits journal, so this may leave it out."
    end

    test "all current: From all N locations.", %{conn: conn} do
      RollupFixtures.parent!([%{"install_id" => @a, "name" => "Location A"}])
      intake!(@a, ago(60))
      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/rollup")
      render_async(view)
      assert view |> element("#coverage-locations") |> render() =~ "From all 1 locations."
    end

    test "curation paused: the declared paused line", %{conn: conn} do
      four_locations!()

      Repo.insert!(%CurationState{
        name: "curation",
        paused_since: ~U[2026-12-02 08:30:00.000000Z],
        paused_reason: "unreachable",
        failures: 2
      })

      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/rollup")
      html = render_async(view)

      assert html =~
               "Curation paused since Dec 2, 2026 08:30 UTC; new updates will appear when it resumes."
    end

    test "lapsed: the stopped line and the export stay; one primary button", %{conn: conn} do
      four_locations!(status: "lapsed")

      Repo.insert!(%CurationState{
        name: "curation",
        paused_since: ~U[2026-12-02 08:30:00.000000Z],
        paused_reason: "lapsed",
        failures: 1
      })

      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/rollup")
      html = render_async(view)

      lapsed = view |> element(~s([data-role="rollup-lapsed"])) |> render()

      assert lapsed =~
               "Rollup updates stopped on Dec 2, 2026. Everything here stays readable and exportable."

      assert lapsed =~ "Export knowledge base"
      assert lapsed =~ "text-info"
      assert length(Regex.scan(~r/btn-primary/, html)) == 1
    end

    test "Export knowledge base is the single primary action, for admins only", %{conn: conn} do
      four_locations!()
      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/rollup")
      html = render_async(view)

      assert html =~ "Export knowledge base"
      assert html =~ "in the documented burrow-rollup-kb v1 format"
      assert length(Regex.scan(~r/btn-primary/, html)) == 1

      {:ok, view, _} = conn |> conn_for(person!("member")) |> live(~p"/rollup")
      html = render_async(view)
      assert html =~ "Location A"
      refute html =~ "Export knowledge base"
    end
  end

  describe "entries and sources" do
    test "an entry with two sources: underlined links in a list, From <Location>", %{conn: conn} do
      four_locations!()

      entry =
        entry!("Opening checklist", [
          {@a, "Location A", "item-a", "Unlock, lights, till float."},
          {@c, "Location C", "item-c", "Alarm off first."}
        ])

      {:ok, view, html} = conn |> conn_for(root_admin!()) |> live(~p"/rollup/entries/#{entry.id}")

      line = view |> element(~s([data-role="source-line"])) |> render()
      assert line =~ "From"
      assert line =~ ~r/<ul class="inline"/
      assert line =~ ~s(aria-label="From Location A")
      assert line =~ ~s(aria-label="From Location C")
      assert line =~ ~s(class="underline text-base-content")
      assert line =~ ~s(href="/rollup/sources/item-a?from=#{@a}")
      assert line =~ "· as of"
      assert html =~ "Unlock, lights, till float."
      assert has_element?(view, "#coverage-entry")

      # The entries list carries the same source line.
      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/rollup")
      list = render_async(view)
      assert list =~ "Opening checklist"
      assert list =~ ~s(aria-label="From Location C")
      assert has_element?(view, "#coverage-entries")
    end

    test "a source page: the item as received, and Open at <Location>", %{conn: conn} do
      four_locations!()
      feed_item!(@a, "item-a", "canary-floor-ok")

      {:ok, view, html} =
        conn |> conn_for(person!("member")) |> live(~p"/rollup/sources/item-a?from=#{@a}")

      assert html =~ "canary-floor-ok"
      assert view |> element(~s([data-role="source-from"])) |> render() =~ "From Location A"
      assert html =~ "as of Dec 1, 2026"

      assert view |> element(~s([data-role="open-at-location"])) |> render() =~
               "Open at Location A"

      assert html =~ ~s(href="http://loc.test/items/item-a")
    end

    test "a purged source says so and keeps the outbound link", %{conn: conn} do
      four_locations!()
      entry!("Opening checklist", [{@a, "Location A", "gone-1", "x"}])

      {:ok, _view, html} =
        conn |> conn_for(root_admin!()) |> live(~p"/rollup/sources/gone-1?from=#{@a}")

      assert html =~ "Headquarters no longer holds this item from Location A."
      assert html =~ "Raw updates are kept for 90 days"
      assert html =~ ~s(href="http://loc.test/items/gone-1")
      assert html =~ "Open at Location A"
    end

    test "a source nobody knows is still a page, never a 403", %{conn: conn} do
      four_locations!()
      conn = conn |> conn_for(root_admin!()) |> get("/rollup/sources/nope?from=#{@a}")
      html = html_response(conn, 200)
      assert html =~ "Headquarters no longer holds this item"
      assert html =~ "Back to Locations"
    end
  end

  describe "search" do
    test "an answer names its sources and ends with the coverage line", %{conn: conn} do
      four_locations!()
      feed_item!(@a, "m-1", "canary-floor-ok at the till")
      entry!("Opening checklist", [{@c, "Location C", "item-c", "canary-floor-ok here too"}])

      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/rollup")
      render_async(view)

      view |> form(~s([data-role="rollup-search"] form), q: "canary-floor-ok") |> render_submit()
      html = render_async(view)

      answer = view |> element(~s([data-role="search-answer"])) |> render()
      assert answer =~ "Sources:"
      assert answer =~ ~s(aria-label="From Location A")
      assert answer =~ ~s(aria-label="From Location C")
      assert answer =~ "Location B limits 1 space, so this may leave it out."
      assert html =~ "Opening checklist"
    end
  end

  describe "the knowledge-base export" do
    test "an admin gets a burrow-rollup-kb archive that parses", %{conn: conn} do
      four_locations!()
      entry!("Opening checklist", [{@a, "Location A", "item-a", "Unlock."}])

      conn = conn |> conn_for(root_admin!()) |> get("/rollup/export/knowledge-base")
      assert conn.status == 200
      assert get_resp_header(conn, "content-type") |> hd() =~ "application/gzip"

      {:ok, files} = :erl_tar.extract({:binary, conn.resp_body}, [:compressed, :memory])
      names = Enum.map(files, fn {name, _} -> to_string(name) end)
      assert "burrow-rollup-kb/manifest.json" in names
      {_, manifest} = Enum.find(files, fn {n, _} -> to_string(n) =~ "manifest.json" end)
      assert %{"format" => "burrow-rollup-kb"} = Jason.decode!(manifest)
    end

    test "a member is refused", %{conn: conn} do
      four_locations!()
      conn = conn |> conn_for(person!("member")) |> get("/rollup/export/knowledge-base")
      assert conn.status == 403
    end
  end
end
