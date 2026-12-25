defmodule PlatformWeb.MoreLiveTest do
  @moduledoc """
  `/more` (task 01a1fc7f stage 2): the More sheet's rows as a page in the
  content area, the open iPhone Duo's More tab.

  The page must show exactly the sheet's destinations for the same actor, so
  each case compares the rows inside `#more-page` with the rows of the
  (closed) shell sheet rendered on the same response, for a root admin and a
  plain member.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.TenancyFixtures

  alias Platform.Accounts.User
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.{ModuleGate, MoreLive}

  defp user!(role) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "more-#{n}@example.com",
        name: "More User #{n}",
        oidc_sub: "more-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: acme_org_id(), role: role})
    |> Repo.insert!()

    user
  end

  defp authed(user), do: build_conn() |> init_test_session(current_user_id: user.id)

  defp query(html, selector), do: html |> LazyHTML.from_document() |> LazyHTML.query(selector)

  defp keys(html, selector), do: html |> query(selector) |> LazyHTML.attribute("data-destination")

  defp page_keys(html), do: keys(html, "#more-page [data-destination]")
  defp sheet_keys(html), do: keys(html, "#more-sheet [data-destination]")

  for role <- ["admin", "member"] do
    test "#{role}: the page shows exactly the sheet's destinations, Settings last" do
      {:ok, view, _html} = live(authed(user!(unquote(role))), "/more")
      html = render(view)

      page = page_keys(html)
      assert page != []
      assert page == sheet_keys(html)
      assert List.last(page) == "settings"
      assert "files" in page
    end
  end

  # Task 01a2522a stage 1: the Canvases entry is gone from every navigation
  # list. The canvases themselves stay reachable through the Files browser's
  # Canvases filter (files_browser_test.exs).
  test "no navigation list has a Canvases row" do
    # The source of the lists: the order every list is built from, and the
    # destinations it draws on.
    refute :canvases in PlatformWeb.Components.IconRail.more_sheet_order()

    for role <- ["admin", "member"] do
      {:ok, view, _html} = live(authed(user!(role)), "/more")
      html = render(view)

      lists = [
        {"desktop sidebar", "#sidebar"},
        {"phone More sheet", "#more-sheet"},
        {"/more page", "#more-page"}
      ]

      for {name, root} <- lists do
        rows = query(html, root <> " [data-destination]")
        row_keys = LazyHTML.attribute(rows, "data-destination")

        # Positive control: the list rendered, and Files is one of its rows.
        assert "files" in row_keys, "#{role}: the #{name} rendered no Files row"

        refute "canvases" in row_keys, "#{role}: the #{name} has a Canvases row"

        labels = Enum.map(rows, &(&1 |> LazyHTML.text() |> String.trim()))
        refute "Canvases" in labels, "#{role}: the #{name} has a row labelled Canvases"

        hrefs = LazyHTML.attribute(rows, "href")

        refute Enum.any?(hrefs, &(&1 =~ "type=canvas")),
               "#{role}: a row of the #{name} opens the canvases filter"
      end
    end
  end

  # Task 01a2522a stage 2: Experiments is no navigation row any more (it is
  # a row of Settings > Admin). Skills comes directly after Agents and is a
  # row like every other.
  @nav_lists [
    {"desktop sidebar", "#sidebar"},
    {"phone More sheet", "#more-sheet"},
    {"/more page", "#more-page"}
  ]

  test "no Experiments row in the lists" do
    for role <- ["admin", "member"] do
      {:ok, view, _html} = live(authed(user!(role)), "/more")
      html = render(view)

      for {name, root} <- @nav_lists do
        rows = query(html, root <> " [data-destination]")
        row_keys = LazyHTML.attribute(rows, "data-destination")

        # Positive control: the list rendered, and Changelog is one of its rows.
        assert "changelog" in row_keys, "#{role}: the #{name} rendered no Changelog row"

        refute "experiments" in row_keys, "#{role}: the #{name} has an Experiments row"

        labels = Enum.map(rows, &(&1 |> LazyHTML.text() |> String.trim()))
        refute "Experiments" in labels, "#{role}: the #{name} has a row labelled Experiments"

        refute Enum.any?(LazyHTML.attribute(rows, "href"), &(&1 =~ "/control/experiments")),
               "#{role}: a row of the #{name} opens the experiments page"
      end
    end

    # The source of the lists, last, so a row that is drawn fails above first.
    refute :experiments in PlatformWeb.Components.IconRail.more_sheet_order()
  end

  test "Settings is current on the experiments page, Agents is not" do
    for path <- ["/control/experiments", "/control"] do
      {:ok, view, _html} = live(authed(user!("member")), path)
      html = render(view)

      expected = if path == "/control", do: ["agents"], else: ["settings"]

      for root <- ["#sidebar", "#more-sheet"] do
        current =
          html
          |> query(root <> ~s( [data-destination][aria-current="page"]))
          |> LazyHTML.attribute("data-destination")

        assert current == expected, "#{root} on #{path}: #{inspect(current)}"
      end
    end
  end

  # The owner's report: "Skills is adjusted out of line with the rest of the
  # icons". It was indented with a smaller icon when it followed Agents.
  test "Skills is an ordinary row directly after Agents" do
    for role <- ["admin", "member"] do
      {:ok, view, _html} = live(authed(user!(role)), "/more")
      html = render(view)

      for {name, root} <- @nav_lists do
        rows = query(html, root <> " [data-destination]")
        keys = LazyHTML.attribute(rows, "data-destination")
        where = "#{role}, #{name}"

        # The order is kept: Skills is its own row, directly after Agents.
        assert Enum.take(Enum.drop_while(keys, &(&1 != "agents")), 2) == ["agents", "skills"],
               "#{where}: #{inspect(keys)}"

        # No row is marked or classed as a child.
        assert Enum.count(query(html, root <> " [data-nav-child]")) == 0, where
        assert Enum.count(query(html, root <> ~s( [class*="--child"]))) == 0, where

        # Skills carries exactly its neighbour's classes, row and icon box.
        row_class = fn key ->
          html
          |> query(~s(#{root} [data-destination="#{key}"]))
          |> LazyHTML.attribute("class")
          |> Enum.map(&String.split/1)
        end

        icon_box = fn key ->
          html
          |> query(~s(#{root} [data-destination="#{key}"] span[class*="size-"]))
          |> LazyHTML.attribute("class")
          |> Enum.map(fn class ->
            class |> String.split() |> Enum.reject(&String.starts_with?(&1, "hero-"))
          end)
        end

        assert [[_ | _]] = row_class.("agents"), where
        assert row_class.("skills") == row_class.("agents"), where
        assert [[_ | _]] = icon_box.("agents"), where
        assert icon_box.("skills") == icon_box.("agents"), where

        assert LazyHTML.attribute(query(html, ~s(#{root} [data-destination="skills"])), "href") ==
                 ["/skills"],
               where
      end
    end
  end

  test "Skills is current on /skills, Agents on /control" do
    for {path, expected} <- [{"/skills", "skills"}, {"/control", "agents"}] do
      {:ok, view, _html} = live(authed(user!("member")), path)
      html = render(view)

      for root <- ["#sidebar", "#more-sheet"] do
        current =
          html
          |> query(root <> ~s( [data-destination][aria-current="page"]))
          |> LazyHTML.attribute("data-destination")

        assert current == [expected], "#{root} on #{path}: #{inspect(current)}"
      end
    end

    # The Skills row takes the row's own current paint on the sidebar.
    {:ok, view, _html} = live(authed(user!("member")), "/skills")

    [class] =
      view
      |> render()
      |> query(~s(#sidebar [data-destination="skills"]))
      |> LazyHTML.attribute("class")

    for token <- ~w(sidebar-row--current bg-base-300 text-base-content),
        do: assert(token in String.split(class), token)

    refute "sidebar-row--child" in String.split(class)
  end

  test "the admin sees more rows than the member, and the page follows the scope" do
    {:ok, admin_view, _} = live(authed(user!("admin")), "/more")
    {:ok, member_view, _} = live(authed(user!("member")), "/more")

    admin = page_keys(render(admin_view))
    member = page_keys(render(member_view))

    # The member's rows are a subset of the admin's.
    assert member -- admin == []
    assert length(admin) >= length(member)
  end

  test "a tab root: one h1 More, no back control, rows are links" do
    {:ok, view, _} = live(authed(user!("member")), "/more")
    html = render(view)

    assert html |> query("#more-page h1") |> Enum.map(&String.trim(LazyHTML.text(&1))) == ["More"]
    assert html |> query("#more-page [data-native-back]") |> Enum.count() == 0
    assert html |> query(~s(#more-page [phx-click="open_more_sheet"])) |> Enum.count() == 0

    rows = query(html, "#more-page [data-destination]")
    assert Enum.all?(rows, &(LazyHTML.tag(&1) == ["a"]))

    assert html |> query("#more-page a[data-destination=settings]") |> LazyHTML.attribute("href") ==
             ["/settings"]
  end

  test "no sheet chrome inside main: no #more-sheet, handle, scrim, close or scroll cue" do
    {:ok, view, _} = live(authed(user!("member")), "/more")
    html = render(view)

    for selector <- [
          "#more-sheet",
          ".sheet-handle",
          ".sheet-handle-button",
          ".sheet-backdrop",
          "[data-swipe-dismiss]",
          "[data-role=more-sheet-cue]"
        ] do
      assert html |> query("main[data-scroll-container] #{selector}") |> Enum.count() == 0,
             selector
    end

    # Positive control: the shell's closed sheet is still on the page, outside main.
    assert html |> query("#more-sheet") |> Enum.count() == 1
    assert html |> query("main[data-scroll-container] #more-page") |> Enum.count() == 1
  end

  test "More is the selected tab, here and on the native bridge" do
    {:ok, view, _} = live(authed(user!("member")), "/more")
    html = render(view)

    assert html
           |> query(~s(#bottom-nav [data-destination="more"].bottom-nav-tab--active))
           |> Enum.count() == 1

    assert html |> query("#native-tab-bridge") |> LazyHTML.attribute("data-active-key") == [
             "more"
           ]

    assert html |> query("#tab-switch-cache") |> LazyHTML.attribute("data-current") == ["more"]
  end

  test "labels may wrap: the page's labels clamp to two lines, never truncate" do
    {:ok, view, _} = live(authed(user!("member")), "/more")
    html = render(view)

    classes =
      html |> query("#more-page .more-sheet-row span.min-w-0") |> LazyHTML.attribute("class")

    assert classes != []
    assert Enum.all?(classes, &(&1 =~ "line-clamp-2"))
    refute Enum.any?(classes, &(&1 =~ "truncate"))
  end

  test "ungated, like Settings" do
    assert MoreLive in ModuleGate.ungated_views()
  end
end
