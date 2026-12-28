defmodule PlatformWeb.Components.MoreSheetTest.IconlessExtension do
  @moduledoc false
  # An extension whose rail item carries no hero_icon (Saru rule 5 fallback).
  # No canvas kinds: the More sheet's Games row asks the kind registry
  # (`Browser.games_enabled?/0`), which reads every extension's kinds.
  def canvas_kinds, do: []

  def rail_items,
    do: [
      %{
        key: :iconless,
        label: "Iconless",
        path: "/m/iconless",
        cluster: :working,
        root_only?: false
      }
    ]
end

defmodule PlatformWeb.Components.MoreSheetTest.GamesExtension.Kinds.GameStream do
  @moduledoc false
  # A test-only `game_stream` kind, so `Platform.Files.Browser.games_enabled?/0`
  # is true while the extension below is registered. Core never names the
  # real Play modules (extension_boundary_test.exs).
  use Platform.Chat.Canvas.Kind

  @impl true
  def describe, do: "Test-only game_stream kind."

  @impl true
  def schema, do: %{"type" => "object", "properties" => %{}}

  attr :node, :map, required: true
  attr :viewer, :any, default: nil

  @impl true
  def render(assigns), do: ~H""
end

defmodule PlatformWeb.Components.MoreSheetTest.GamesExtension do
  @moduledoc false
  @behaviour Platform.Extension

  @impl true
  def canvas_kinds, do: [PlatformWeb.Components.MoreSheetTest.GamesExtension.Kinds.GameStream]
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
  def routes, do: []
  @impl true
  def inbox_kinds, do: []
  @impl true
  def live_pages, do: []
end

defmodule PlatformWeb.Components.MoreSheetTest do
  @moduledoc """
  The More sheet's rows, order, copy and states (task 01a1557a-807f stage 2).

  One ordered list (`IconRail.more_sheet_order/0`) of module rows, extension
  rows right after Voice and Tasks (task 01a18d9f stage 5), no headings, and Settings pinned in the footer. Paint
  is stage 3 and dismissal stage 4; neither is asserted here.

  async: false — flips `:mail_enabled` and `:extensions`.
  """
  use ExUnit.Case, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import PlatformWeb.Components.MoreSheet

  alias PlatformWeb.Components.IconRail

  defp put_env(key, value) do
    previous = Application.fetch_env(:platform, key)
    Application.put_env(:platform, key, value)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:platform, key, v)
        :error -> Application.delete_env(:platform, key)
      end
    end)
  end

  defp render_more_sheet(assigns) do
    assigns =
      Map.merge(
        %{
          open: true,
          root_user: false,
          current_user: nil,
          current_path: nil,
          user: nil
        },
        assigns
      )

    rendered_to_string(~H"""
    <.more_sheet
      open={@open}
      root_user={@root_user}
      current_user={@current_user}
      current_path={@current_path}
      user={@user}
    />
    """)
  end

  defp doc(html), do: LazyHTML.from_fragment(html)

  # Encoded LiveView JS is a JSON list of [kind, args] commands.
  defp encoded_js?(value) do
    case Jason.decode(value || "") do
      {:ok, [_ | _] = cmds} -> Enum.all?(cmds, &match?([kind, %{}] when is_binary(kind), &1))
      _ -> false
    end
  end

  # A person who turned Games on (it is off until they do).
  defp games_on, do: %Platform.Accounts.User{preferences: %{"nav" => %{"shown" => ["games"]}}}

  # The sheet's own rows. The `data-native-fallback` copies of bar items
  # (shown only inside an older iPhone app build) are not counted here;
  # native_tab_bridge_test.exs pins them.
  defp row_keys(html) do
    html
    |> doc()
    |> LazyHTML.query(
      ".more-sheet-list .more-sheet-row[data-destination]:not([data-native-fallback])"
    )
    |> LazyHTML.attribute("data-destination")
  end

  defp current_keys(html) do
    html
    |> doc()
    |> LazyHTML.query(~s([aria-current="page"]))
    |> LazyHTML.attribute("data-destination")
  end

  describe "order" do
    test "root admin, Mail on, fixture extension: the exact row sequence, Settings in the footer" do
      put_env(:mail_enabled, true)
      Platform.FixtureExtension.register()
      html = render_more_sheet(%{root_user: true})

      # Task 01a2522a stage 3: the rest of the default order after its first
      # four (Tasks is a tab now).
      assert row_keys(html) ==
               ~w(voice fixture email files agents skills context changelog)

      footer = html |> doc() |> LazyHTML.query(".sheet-actions [data-destination=settings]")
      assert Enum.count(footer) == 1
      # The Settings row is not in the scrolling list.
      refute html
             |> doc()
             |> LazyHTML.query(".sheet-body [data-destination=settings]")
             |> Enum.any?()
    end

    test "the order list holds Games after Files (a row only with games) and no Canvases" do
      assert IconRail.more_sheet_order() ==
               [
                 :voice,
                 :email,
                 :files,
                 :games,
                 :agents,
                 # Task 01a2522a stage 2: directly after Agents, drawn as its
                 # child; Experiments left for Settings > Admin.
                 :skills,
                 :context,
                 # Task 01a23287 stage 5: a row only on a rollup headquarters.
                 :locations,
                 :changelog
               ]

      keys = row_keys(render_more_sheet(%{root_user: true}))
      # Task 01a2522a stage 1: no Canvases row.
      refute "canvases" in keys
      # Rung 21: no game_stream kind registered, so no Games row and no gap.
      refute "games" in keys
      assert Enum.take(Enum.drop_while(keys, &(&1 != "files")), 2) == ["files", "agents"]
      assert Enum.take(Enum.drop_while(keys, &(&1 != "agents")), 2) == ["agents", "skills"]
    end

    test "with games enabled and turned on, Games sits after Files, linking the browser" do
      Platform.FixtureExtension.register([__MODULE__.GamesExtension])
      assert Platform.Files.Browser.games_enabled?()

      # Task 01a2522a stage 3: Games is off until a person turns it on.
      refute "games" in row_keys(render_more_sheet(%{root_user: false}))

      html = render_more_sheet(%{root_user: false, user: games_on()})
      keys = row_keys(html)
      assert Enum.take(Enum.drop_while(keys, &(&1 != "files")), 3) == ~w(files games agents)

      [row] =
        html
        |> doc()
        |> LazyHTML.query(~s(.more-sheet-list [data-destination="games"]))
        |> Enum.to_list()

      assert LazyHTML.attribute(row, "href") == ["/files?tab=browse&type=game"]
      assert row |> LazyHTML.text() |> String.trim() == "Games"
      assert row |> LazyHTML.query(".hero-puzzle-piece") |> Enum.count() == 1
      refute row |> LazyHTML.attribute("phx-click") |> Enum.any?(& &1)
    end

    test "Games is current on the All-games view, Files on the All-canvases view" do
      Platform.FixtureExtension.register([__MODULE__.GamesExtension])

      html =
        render_more_sheet(%{
          root_user: true,
          current_path: "/files?tab=browse&type=game",
          user: games_on()
        })

      assert current_keys(html) == ["games"]

      current =
        html |> doc() |> LazyHTML.query(~s([data-destination="games"][aria-current="page"]))

      assert current |> LazyHTML.query(".hero-check") |> Enum.count() == 1

      # Positive control: the All-canvases view has no row of its own
      # (task 01a2522a stage 1), so Files is current there.
      html = render_more_sheet(%{root_user: true, current_path: "/files?tab=browse&type=canvas"})
      assert current_keys(html) == ["files"]
    end

    test "Mail off: no Email row and no gap" do
      put_env(:mail_enabled, false)
      keys = row_keys(render_more_sheet(%{root_user: true}))
      refute "email" in keys
      assert Enum.take(keys, 3) == ["voice", "files", "agents"]
    end

    test "no bar tab, no Admin, no Prompts, no Activity row; no headings" do
      html = render_more_sheet(%{root_user: true})
      keys = row_keys(html)

      for key <- ~w(chat calendar meetings inbox admin prompts activity),
          do: refute(key in keys, key)

      refute html =~ "more-sheet-section-label"
      refute html =~ ">Working<"
      refute html =~ ">Admin<"
    end

    test "an extension row without a hero_icon falls back to hero-puzzle-piece" do
      Platform.FixtureExtension.register([PlatformWeb.Components.MoreSheetTest.IconlessExtension])
      html = render_more_sheet(%{root_user: true})
      row = html |> doc() |> LazyHTML.query(~s(.more-sheet-row[data-destination="iconless"]))
      assert Enum.count(row) == 1
      assert row |> LazyHTML.query(".hero-puzzle-piece") |> Enum.count() == 1
    end
  end

  describe "rows" do
    # Every row is a redirect link and carries no phx-click: the navigation
    # remounts the shell with the sheet closed. A JS.push close on these
    # links was measured never to reach the server (0 of 45 taps), so the
    # remount is the close (task 01a1557a-807f deploy).
    test "every row is a redirect link with no phx-click; the remount closes the sheet" do
      rows = render_more_sheet(%{root_user: true}) |> doc() |> LazyHTML.query(".more-sheet-row")
      assert Enum.count(rows) > 0

      assert LazyHTML.attribute(rows, "phx-click") == []
      assert Enum.uniq(LazyHTML.attribute(rows, "data-phx-link")) == ["redirect"]
    end

    # Task 01a1557a-807f stage 5. On a live link LiveView runs the element's
    # phx-click through liveSocket.execJS/3, which needs encoded JS: a bare
    # event name throws `TypeError: this[kind] is not a function` and pushes
    # nothing. Every live link in the sheet, rows and Settings, in a sheet
    # with a current row and an extension row, must carry encoded JS or none.
    test "no live link in the sheet carries a bare-string phx-click" do
      put_env(:mail_enabled, true)
      Platform.FixtureExtension.register()
      html = render_more_sheet(%{root_user: true, current_path: "/files"})

      links = html |> doc() |> LazyHTML.query("[data-phx-link]")
      # Positive control: the query sees every row, the one fallback copy of
      # a bar item (Tasks, task 01a2522a stage 3), the Customize row (stage
      # 4) and the Settings link.
      assert Enum.count(links) == length(row_keys(html)) + 3

      bare =
        for link <- Enum.to_list(links),
            click = link |> LazyHTML.attribute("phx-click") |> List.first(),
            click != nil and not encoded_js?(click),
            do: {LazyHTML.attribute(link, "data-destination"), click}

      assert bare == []
    end

    test "Inbox is a bar tab, so the sheet has no Inbox row and no Inbox badge" do
      html = render_more_sheet(%{root_user: true})
      refute "inbox" in row_keys(html)
      refute html =~ "more-sheet-inbox-badge"
    end

    test "the sheet root carries more-sheet" do
      root = render_more_sheet(%{}) |> doc() |> LazyHTML.query("#more-sheet")

      assert root
             |> LazyHTML.attribute("class")
             |> hd()
             |> String.split()
             |> Enum.member?("more-sheet")
    end

    test "the handle is the sheet's Close button and the sheet opts into swipe" do
      doc = render_more_sheet(%{}) |> doc()
      button = LazyHTML.query(doc, "#more-sheet button.sheet-handle-button")
      assert LazyHTML.attribute(button, "aria-label") == ["Close"]
      assert LazyHTML.attribute(button, "phx-click") == ["close_more_sheet"]

      assert LazyHTML.attribute(LazyHTML.query(doc, "#more-sheet"), "data-swipe-dismiss") == [
               "true"
             ]

      assert doc |> LazyHTML.query("#more-sheet .sheet-close-button") |> Enum.count() == 0
    end

    test "Settings sits in the footer, outside the scrolling body" do
      html = render_more_sheet(%{})

      assert html
             |> doc()
             |> LazyHTML.query(".sheet-body [data-destination=settings]")
             |> Enum.count() == 0

      assert html
             |> doc()
             |> LazyHTML.query("footer.sheet-actions [data-destination=settings]")
             |> Enum.count() == 1
    end
  end

  describe "Settings row" do
    test "links to /settings with the name and the master's subtitle shape in text-subtle" do
      html = render_more_sheet(%{current_user: "Robin"})
      row = html |> doc() |> LazyHTML.query("[data-destination=settings]")

      assert LazyHTML.attribute(row, "href") == ["/settings"]

      assert LazyHTML.attribute(row, "phx-click") == []
      assert LazyHTML.attribute(row, "data-phx-link") == ["redirect"]

      assert row |> LazyHTML.text() =~ "Settings"

      subtitle = row |> LazyHTML.query("[data-role=more-sheet-settings-subtitle]")
      assert subtitle |> LazyHTML.text() |> String.trim() == "Robin · profile, appearance, admin"
      assert subtitle |> LazyHTML.attribute("class") |> hd() =~ "text-subtle"
      assert subtitle |> LazyHTML.attribute("class") |> hd() =~ "truncate"
    end

    test "the sheet carries no sign-out link (it moved to /settings)" do
      html = render_more_sheet(%{current_user: "Robin", root_user: true})
      refute html =~ "/auth/logout"
      refute html =~ "Sign out"
      refute html =~ "more-sheet-profile"
    end
  end

  describe "current row" do
    test "the row whose path wins the rails' longest-prefix match is current" do
      cases = [
        {"/files", "files"},
        {"/files/abc", "files"},
        # Task 01a2522a stage 1: the All-canvases view has no row of its
        # own, so Files is current on it as on every other /files URL.
        {"/files?tab=browse&type=canvas", "files"},
        {"/files?tab=browse", "files"},
        {"/files?tab=browse&type=doc", "files"},
        # Task 01a2522a stage 2: Experiments is a row of Settings > Admin.
        {"/control/experiments", "settings"},
        {"/control/experiments/x", "settings"},
        {"/skills", "skills"},
        {"/control", "agents"},
        {"/control/some-agent", "agents"},
        {"/control/usage", "settings"},
        {"/settings", "settings"},
        {"/admin", "settings"},
        {"/admin/users", "settings"},
        {"/admin/prompts", "settings"},
        {"/changelog", "changelog"},
        # Task 01a18d9f stage 5: Voice is a sheet row. Tasks is a tab with
        # nothing saved (task 01a2522a stage 3), so it is no row here.
        {"/voice", "voice"}
      ]

      for {path, key} <- cases do
        html = render_more_sheet(%{root_user: true, current_path: path})
        assert current_keys(html) == [key], path

        current =
          html |> doc() |> LazyHTML.query(~s([data-destination="#{key}"][aria-current="page"]))

        assert current |> LazyHTML.attribute("class") |> hd() =~ "more-sheet-row--current", path
        assert current |> LazyHTML.query(".hero-check") |> Enum.count() == 1, path
      end
    end

    test "no row is current on a bar page" do
      for path <- ["/chat", "/calendar", "/meetings", "/inbox"] do
        html = render_more_sheet(%{root_user: true, current_path: path})
        assert current_keys(html) == [], path
        refute html =~ "hero-check", path
      end
    end

    # Inside an iPhone app whose bar cannot draw Tasks, the Tasks row here
    # (`data-native-fallback`) is the way to the page, and it was never
    # marked while Voice, Games and Settings were.
    test "a native-fallback row is marked current on its own page, like an ordinary row" do
      fallback = ~s(.more-sheet-list a.more-sheet-row[data-native-fallback])

      page = fn path ->
        assigns = %{path: path}

        rendered_to_string(~H"""
        <.more_entries root_user={true} current_path={@path} />
        """)
      end

      for path <- ["/tasks", "/tasks/pipeline"],
          {where, html} <- [
            {"sheet", render_more_sheet(%{root_user: true, current_path: path})},
            {"page", page.(path)}
          ] do
        at = "#{where} on #{path}"

        # Positive control: nothing saved, so Tasks is a bar item and its
        # only row here is the fallback one.
        assert html |> doc() |> LazyHTML.query(fallback) |> LazyHTML.attribute("data-destination") ==
                 ["tasks"],
               at

        assert row_keys(html) -- ["tasks"] == row_keys(html), at

        # Exactly one mark on the whole sheet, and it is that row.
        assert current_keys(html) == ["tasks"], at
        current = html |> doc() |> LazyHTML.query(fallback <> ~s([aria-current="page"]))
        assert Enum.count(current) == 1, at

        # The ordinary row's mark: the class and the check.
        [class] = LazyHTML.attribute(current, "class")
        assert "more-sheet-row--current" in String.split(class), at
        assert current |> LazyHTML.query(".hero-check.more-sheet-check") |> Enum.count() == 1, at
        assert Enum.count(LazyHTML.query(doc(html), ".more-sheet-row--current")) == 1, at
      end

      # Off its page the fallback row carries no mark, and the ordinary
      # row for the open page is the only one marked.
      html = render_more_sheet(%{root_user: true, current_path: "/voice"})
      assert current_keys(html) == ["voice"]
      [class] = html |> doc() |> LazyHTML.query(fallback) |> LazyHTML.attribute("class")
      assert String.split(class) == ~w(more-sheet-row focus-visible-ring)
      assert html |> doc() |> LazyHTML.query(fallback <> " .hero-check") |> Enum.count() == 0
    end

    # The owner's report: "Skills is adjusted out of line with the rest of
    # the icons". It was drawn as Agents' child when it followed Agents.
    test "Skills directly after Agents is a row like its neighbour, on the sheet and the page" do
      assigns = %{}

      page =
        rendered_to_string(~H"""
        <.more_entries root_user={true} />
        """)

      for {where, html} <- [{"sheet", render_more_sheet(%{root_user: true})}, {"page", page}] do
        keys = row_keys(html)
        assert Enum.take(Enum.drop_while(keys, &(&1 != "agents")), 2) == ~w(agents skills), where

        tokens = fn selector ->
          html
          |> doc()
          |> LazyHTML.query(selector)
          |> LazyHTML.attribute("class")
          |> Enum.map(fn class ->
            class |> String.split() |> Enum.reject(&String.starts_with?(&1, "hero-"))
          end)
        end

        row = fn key -> ~s(.more-sheet-list .more-sheet-row[data-destination="#{key}"]) end

        assert [[_ | _]] = tokens.(row.("agents")), where
        assert tokens.(row.("skills")) == tokens.(row.("agents")), where
        assert [[_ | _]] = tokens.(row.("agents") <> " .more-sheet-icon"), where

        assert tokens.(row.("skills") <> " .more-sheet-icon") ==
                 tokens.(row.("agents") <> " .more-sheet-icon"),
               where

        assert html |> doc() |> LazyHTML.query("[data-nav-child]") |> Enum.count() == 0, where
        assert html |> doc() |> LazyHTML.query(~s([class*="--child"])) |> Enum.count() == 0, where
      end
    end
  end

  # An iPhone's visible sheet (Safari's 390x664 on a 390x844 phone, 375x667
  # on an SE) is 100dvh - 48px - the bar's clearance: 544px. With 52px rows
  # the last two rows sat below it and nothing said the list scrolls. Rows
  # are now exactly the 44px touch-target floor (taller and ten rows no
  # longer fit, shorter and they are not a touch target), and a scroll cue
  # covers shorter screens. Measured in headless Chrome against the built
  # CSS when this landed; these pin the inputs to that measurement.
  describe "fits an iPhone, with a scroll cue when it cannot" do
    @app_css_path Path.expand("../../../assets/css/app.css", __DIR__)

    defp more_rule(selector) do
      rules =
        @app_css_path
        |> File.read!()
        |> Platform.Design.CssRules.rules()
        |> Enum.filter(&(&1.selector == selector and &1.at == []))

      case rules do
        [rule] -> rule.body
        other -> flunk("expected one `#{selector}` rule, found #{length(other)}")
      end
    end

    defp px(body, property) do
      case Regex.run(~r/(?:^|[;{\s])#{property}:\s*(-?\d+)px;/, body) do
        [_, n] -> String.to_integer(n)
        nil -> flunk("no `#{property}: <n>px` in #{inspect(body)}")
      end
    end

    test "rows and the Settings row are a 44px touch target, and no taller" do
      for selector <- [".more-sheet-row", ".more-sheet-settings"] do
        assert px(more_rule(selector), "min-height") == 44, selector
      end

      refute more_rule(".more-sheet-row") =~ ~r/(?:^|[;\s])height:/
    end

    # The body scrolls, so it clips whatever paints outside it. The rows'
    # `.focus-visible-ring` is a 4px box-shadow (2px spacer + 2px band) outside
    # the row; with no top padding the first row's ring lost its top edge
    # under the handle. The body pads at least the ring's extent on both ends
    # and pulls itself up by its top padding, so the first row stays put and
    # the fit above (handle + ten rows + footer) is unchanged.
    test "the body leaves the first and last rows' focus ring room to paint" do
      [_, spacer, band] =
        Regex.run(
          ~r/\.focus-visible-ring:focus-visible\s*\{[^}]*box-shadow:\s*0 0 0 (\d+)px [^,]+,\s*0 0 0 (\d+)px/,
          File.read!(@app_css_path)
        )

      ring = max(String.to_integer(spacer), String.to_integer(band))
      assert ring == 4

      body = more_rule(".more-sheet .sheet-body")

      [_, top, x, bottom] =
        Regex.run(~r/(?:^|[;\s])padding:\s*(\d+)px (\S+) (\d+)px;/, body)

      assert String.to_integer(top) >= ring
      assert String.to_integer(bottom) >= ring
      assert x == "1.5rem"
      assert px(body, "margin-top") == -String.to_integer(top)
    end

    test "the cue renders once, hidden from AT, just before the last row" do
      put_env(:mail_enabled, true)
      html = render_more_sheet(%{root_user: true})

      cue = html |> doc() |> LazyHTML.query(~s(.more-sheet-list [data-role="more-sheet-cue"]))
      assert Enum.count(cue) == 1
      assert LazyHTML.attribute(cue, "aria-hidden") == ["true"]

      # Its next sibling is the last row, the one that covers it at the end:
      # "Customize" since task 01a2522a stage 4, directly after Changelog.
      last =
        html
        |> doc()
        |> LazyHTML.query(
          ~s(.more-sheet-list > [data-role="more-sheet-cue"] + .more-sheet-row:last-child)
        )

      assert LazyHTML.attribute(last, "data-role") == ["more-customize"]
      assert LazyHTML.attribute(last, "href") == ["/settings?sheet=navigation"]

      assert html
             |> doc()
             |> LazyHTML.query(
               ~s(.more-sheet-list > .more-sheet-row[data-destination="changelog"] + [data-role="more-sheet-cue"])
             )
             |> Enum.count() == 1

      # The game dock's list has no Customize row: its cue stays before its
      # last destination.
      gaming = render_component(&more_sheet/1, %{open: true, root_user: true, gaming: true})

      assert gaming
             |> doc()
             |> LazyHTML.query(
               ~s(.more-sheet-list > [data-role="more-sheet-cue"] + .more-sheet-row:last-child)
             )
             |> LazyHTML.attribute("data-destination") == ["changelog"]

      assert gaming |> doc() |> LazyHTML.query(~s([data-role="more-customize"])) |> Enum.count() ==
               0

      # It is not a row: the row list is unchanged by it.
      refute "more-sheet-cue" in row_keys(html)
    end

    test "the cue sticks to the list's bottom, takes no space, and the last row covers it" do
      cue = more_rule(".more-sheet-cue")
      assert cue =~ ~r/position:\s*sticky;/
      assert cue =~ ~r/(?:^|[;\s])bottom:\s*0;/
      assert px(cue, "margin-bottom") == -px(cue, "height")
      assert cue =~ ~r/pointer-events:\s*none;/
      # Shorter than a row, so the last row hides all of it.
      assert px(cue, "height") < px(more_rule(".more-sheet-row"), "min-height")

      assert more_rule(".more-sheet-row:last-child") =~
               ~r/background-color:\s*var\(--color-base-100\);/
    end
  end
end

defmodule PlatformWeb.Components.MoreSheetScopeTest do
  @moduledoc """
  The More sheet through real Scopes (task 01a1557a-807f stage 2): members,
  guests, and the Changelog row against `activity.read`.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import Platform.TenancyFixtures

  alias Platform.Access.{Grants, Scope}
  alias Platform.Accounts.User
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.Components.MoreSheet
  alias PlatformWeb.ModuleGate

  defp user!(role, org_id, external? \\ false) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "more-sheet-#{n}@example.com",
        name: "More Sheet #{n}",
        oidc_sub: "more-sheet-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: org_id,
      role: role,
      external: external?
    })
    |> Repo.insert!()

    user
  end

  defp scope(user), do: Scope.for_user(Platform.Accounts.get_user(user.id))

  defp keys(scope) do
    assigns = %{scope: scope}

    rendered_to_string(~H"""
    <MoreSheet.more_sheet open={true} access_scope={@scope} current_user="X" />
    """)
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(".more-sheet-list .more-sheet-row[data-destination]")
    |> LazyHTML.attribute("data-destination")
  end

  test "a member has no Prompts or Admin row; a root admin has neither either (both on /settings)" do
    for user <- [user!("member", acme_org_id()), user!("admin", acme_org_id())] do
      ks = keys(scope(user))
      assert "files" in ks
      refute "admin" in ks
      refute "prompts" in ks
    end
  end

  test "a guest Scope gets only what Scope admits: no module row" do
    guest = user!("member", tenant_org_id("more-sheet-guest"), true)
    s = scope(guest)
    assert Scope.guest?(s)
    assert keys(s) == []
  end

  test "Changelog is present exactly when /changelog would mount" do
    member = user!("member", acme_org_id())
    with_read = scope(member)

    assert ModuleGate.mounts?(with_read, PlatformWeb.ChangelogLive)
    assert "changelog" in keys(with_read)

    {:ok, _} =
      Grants.deny(%{
        principal: {:user, member.id},
        permission: "activity",
        resource: {:module, acme_org_id()}
      })

    without = scope(member)
    refute ModuleGate.mounts?(without, PlatformWeb.ChangelogLive)
    refute "changelog" in keys(without)
    # Positive control: the lock removed Changelog and nothing else it should not.
    assert "files" in keys(without)
  end
end

defmodule PlatformWeb.Components.MoreSheetTest.Legacy do
  @moduledoc false
  # A VERBATIM copy of `MoreSheet.more_sheet/1` as it stood before task
  # 01a1fc7f stage 2 moved its body into `more_entries/1`. The equality tests
  # below render both for the same assigns: the refactor must not change one
  # byte of the sheet.
  use Phoenix.Component
  use PlatformWeb, :verified_routes

  import PlatformWeb.Components.Sheet
  import PlatformWeb.CoreComponents, only: [icon: 1]
  import PlatformWeb.AvatarComponents, only: [human_avatar: 1]

  alias PlatformWeb.Components.IconRail

  attr(:gaming, :boolean, default: false)
  attr(:open, :boolean, default: false)
  attr(:root_user, :boolean, default: false)
  attr(:access_scope, :any, default: nil)
  attr(:current_path, :string, default: nil)
  attr(:current_user, :any, default: nil)
  attr(:user, :any, default: nil)

  def more_sheet(assigns) do
    rows =
      if assigns[:gaming],
        do:
          IconRail.gaming_more_sheet_rows(
            assigns[:access_scope],
            Map.get(assigns, :root_user, false)
          ),
        else:
          IconRail.more_sheet_rows(assigns[:access_scope], Map.get(assigns, :root_user, false))

    # Task 01a2522a stage 3, pinned here by hand: every bar tab outside Chat,
    # Calendar and Inbox is rendered once more, first, as a
    # `data-native-fallback` row (not for the game dock).
    fallback_rows =
      if assigns[:gaming],
        do: [],
        else:
          Enum.reject(
            IconRail.tab_destinations(assigns[:access_scope]),
            &(&1.key in [:chat, :calendar, :inbox])
          )

    # Pinned by hand: the current row is looked up over the fallback rows
    # too, so a bar item listed here is marked on its own page.
    assigns =
      assigns
      |> assign(:fallback_rows, fallback_rows)
      |> assign(:rows, rows)
      |> assign(:last_index, length(rows) - 1)
      |> assign(
        :current_key,
        IconRail.more_sheet_current_key(
          fallback_rows ++ rows,
          IconRail.nav_path(assigns[:current_path])
        )
      )
      |> assign(:name, display_name(assigns[:current_user], assigns[:user]))
      |> assign(:avatar_url, Map.get(assigns[:user] || %{}, :avatar_url))
      |> assign(:avatar_seed, Map.get(assigns[:user] || %{}, :id))

    ~H"""
    <.sheet
      id="more-sheet"
      open={@open}
      placement={:bottom}
      on_close="close_more_sheet"
      class="more-sheet lg:hidden"
      handle_close
      swipe_dismiss
    >
      <:title>More</:title>

      <nav class="more-sheet-list" aria-label="More destinations">
        <.link
          :for={dest <- @fallback_rows}
          navigate={dest.path}
          class={[
            "more-sheet-row focus-visible-ring",
            dest.key == @current_key && "more-sheet-row--current"
          ]}
          data-native-fallback
          data-destination={dest.key}
          data-nav-label={dest.label}
          aria-current={if dest.key == @current_key, do: "page"}
          aria-label={dest.label}
        >
          <.icon
            name={Map.get(dest, :hero_icon) || "hero-puzzle-piece"}
            class="more-sheet-icon size-5"
          />
          <span class="min-w-0 truncate">{dest.label}</span>
          <.icon
            :if={dest.key == @current_key}
            name="hero-check"
            class="more-sheet-check ml-auto size-5 shrink-0"
          />
        </.link>
        <%= for {dest, index} <- Enum.with_index(@rows) do %>
          <%!-- The scroll cue sits just before the last row, which covers it
               once it is in view (app.css `.more-sheet-cue`). --%>
          <div
            :if={@gaming and index == @last_index}
            class="more-sheet-cue flex items-end justify-center bg-gradient-to-t from-base-100 pb-1 text-subtle"
            data-role="more-sheet-cue"
            aria-hidden="true"
          >
            <.icon name="hero-chevron-down" class="size-4" />
          </div>
          <.link
            navigate={dest.path}
            class={[
              "more-sheet-row focus-visible-ring",
              dest.key == @current_key && "more-sheet-row--current"
            ]}
            data-destination={dest.key}
            data-nav-label={dest.label}
            aria-current={if dest.key == @current_key, do: "page"}
            aria-label={dest.label}
          >
            <%!-- Task 01a2522a stage 3, pinned by hand: an Inbox row's icon
                 sits in the badge anchor (the game dock lists Inbox). --%>
            <span :if={dest.key == :inbox} class="icon-badge-anchor">
              <.icon name={dest.hero_icon} class="more-sheet-icon size-5" />
            </span>
            <.icon
              :if={dest.key != :inbox}
              name={Map.get(dest, :hero_icon) || "hero-puzzle-piece"}
              class="more-sheet-icon size-5"
            />
            <span class="min-w-0 truncate">{dest.label}</span>
            <.icon
              :if={dest.key == @current_key}
              name="hero-check"
              class="more-sheet-check ml-auto size-5 shrink-0"
            />
          </.link>
        <% end %>
        <%!-- Task 01a2522a stage 4, pinned by hand: outside the game dock
             the list ends with the Customize row, and the cue sits before
             it. --%>
        <div
          :if={!@gaming}
          class="more-sheet-cue flex items-end justify-center bg-gradient-to-t from-base-100 pb-1 text-subtle"
          data-role="more-sheet-cue"
          aria-hidden="true"
        >
          <.icon name="hero-chevron-down" class="size-4" />
        </div>
        <.link
          :if={!@gaming}
          navigate="/settings?sheet=navigation"
          class="more-sheet-row focus-visible-ring text-subtle"
          data-role="more-customize"
          data-nav-label="Customize"
        >
          <.icon name="hero-adjustments-horizontal" class="more-sheet-icon size-5" />
          <span class="min-w-0 truncate">Customize</span>
        </.link>
      </nav>

      <:actions>
        <%!-- The divider is the footer's own top border (`.sheet-actions`). --%>
        <.link
          navigate={~p"/settings"}
          class={[
            "more-sheet-settings focus-visible-ring w-full",
            @current_key == :settings && "more-sheet-row--current"
          ]}
          data-destination="settings"
          data-nav-label="Settings"
          aria-current={if @current_key == :settings, do: "page"}
        >
          <.human_avatar name={@name} avatar_url={@avatar_url} seed={@avatar_seed} size="sm" />
          <span class="min-w-0 flex-1">
            <span class="block truncate text-[15px]">Settings</span>
            <span class="block truncate text-xs text-subtle" data-role="more-sheet-settings-subtitle">
              {@name} · profile, appearance, admin
            </span>
          </span>
          <.icon
            :if={@current_key == :settings}
            name="hero-check"
            class="more-sheet-check size-5 shrink-0"
          />
          <.icon
            :if={@current_key != :settings}
            name="hero-chevron-right"
            class="size-4 shrink-0 text-subtle"
          />
        </.link>
      </:actions>
    </.sheet>
    """
  end

  defp display_name(name, _user) when is_binary(name) and name != "", do: name
  defp display_name(%{name: name}, _user) when is_binary(name) and name != "", do: name
  defp display_name(_, %{name: name}) when is_binary(name) and name != "", do: name
  defp display_name(_, _), do: "Account"
end

defmodule PlatformWeb.Components.MoreSheetEqualityTest do
  @moduledoc """
  The More sheet renders what it did before its body became
  `more_entries/1` (task 01a1fc7f stage 2), for a spread of assigns: closed
  and open, root and member, Mail on and off, an extension row, a current
  row, Settings current, a viewer record and the gaming rows.

  Equal after one normalisation only: whitespace BETWEEN tags is dropped
  and runs of whitespace become one space. The rows moved one component
  down, so HEEx's source indentation, which it keeps as whitespace text
  between the row tags, is two spaces shallower. Every tag, attribute,
  value and text is compared as is.

  async: false — flips `:mail_enabled` and `:extensions`.
  """
  use ExUnit.Case, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias PlatformWeb.Components.MoreSheet
  alias PlatformWeb.Components.MoreSheetTest.Legacy

  defp put_env(key, value) do
    previous = Application.fetch_env(:platform, key)
    Application.put_env(:platform, key, value)

    on_exit(fn ->
      case previous do
        {:ok, v} -> Application.put_env(:platform, key, v)
        :error -> Application.delete_env(:platform, key)
      end
    end)
  end

  defp both(attrs) do
    {normalise(render_component(&MoreSheet.more_sheet/1, attrs)),
     normalise(render_component(&Legacy.more_sheet/1, attrs))}
  end

  defp normalise(html) do
    html
    |> String.replace(~r/>\s+</, "><")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  @user %{id: "0190a0b0-0000-7000-8000-000000000001", name: "Pat Example", avatar_url: nil}

  @cases [
    %{open: false},
    %{open: true},
    %{open: true, root_user: true, current_user: "Pat Example"},
    %{open: true, root_user: true, current_path: "/files", user: @user},
    %{open: true, root_user: false, current_path: "/settings", current_user: "Pat Example"},
    %{open: true, root_user: true, current_path: "/admin/prompts", user: @user},
    %{open: true, root_user: true, current_path: "/changelog"},
    # A bar item's own page: its fallback row is the current one.
    %{open: true, root_user: true, current_path: "/tasks"},
    %{open: true, gaming: true, root_user: true, current_path: "/files"}
  ]

  test "Mail on, fixture extension: every case renders the legacy sheet exactly" do
    put_env(:mail_enabled, true)
    Platform.FixtureExtension.register()

    for attrs <- @cases do
      {now, before} = both(attrs)
      assert now == before, "sheet HTML changed for #{inspect(attrs)}"
    end
  end

  test "Mail off: every case renders the legacy sheet exactly" do
    put_env(:mail_enabled, false)

    for attrs <- @cases do
      {now, before} = both(attrs)
      assert now == before, "sheet HTML changed for #{inspect(attrs)}"
    end
  end

  test "positive control: the comparison sees a one-row difference" do
    {now, _} = both(%{open: true, root_user: true})
    {other, _} = both(%{open: true, root_user: true, current_path: "/files"})
    refute now == other
  end

  test "the sheet still carries its chrome and the page variant does not" do
    sheet = render_component(&MoreSheet.more_sheet/1, %{open: true, root_user: true})
    assert sheet =~ ~s(data-role="more-sheet-cue")

    assigns = %{}

    page =
      rendered_to_string(~H"""
      <MoreSheet.more_entries root_user={true} />
      """)

    refute page =~ "more-sheet-cue"
    refute page =~ ~s(id="more-sheet")
    assert page =~ ~s(data-role="more-page-settings")
    assert page =~ "line-clamp-2"
    refute page =~ "min-w-0 truncate"
  end
end
