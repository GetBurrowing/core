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
  # a row of Settings > Admin), and Skills is drawn under Agents.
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

  test "Skills is drawn under Agents" do
    for role <- ["admin", "member"] do
      {:ok, view, _html} = live(authed(user!(role)), "/more")
      html = render(view)

      for {name, root} <- @nav_lists do
        rows = query(html, root <> " [data-destination]")
        keys = LazyHTML.attribute(rows, "data-destination")
        where = "#{role}, #{name}"

        # Skills is its own row, directly after Agents.
        assert Enum.take(Enum.drop_while(keys, &(&1 != "agents")), 2) == ["agents", "skills"],
               "#{where}: #{inspect(keys)}"

        # It is the only row marked as a child, and it carries the child class.
        children = query(html, root <> ~s( [data-destination][data-nav-child="true"]))
        assert LazyHTML.attribute(children, "data-destination") == ["skills"], where
        [class] = LazyHTML.attribute(children, "class")

        child_class =
          if root == "#sidebar", do: "sidebar-row--child", else: "more-sheet-row--child"

        assert child_class in String.split(class), where
        # Still a whole row with the focus ring, opening its own page.
        assert "focus-visible-ring" in String.split(class), where
        assert LazyHTML.attribute(children, "href") == ["/skills"], where

        # Its icon is smaller than its parent's on the sidebar.
        if root == "#sidebar" do
          icon = fn key ->
            html
            |> query(~s(#sidebar [data-destination="#{key}"] .icon-badge-anchor > span))
            |> LazyHTML.attribute("class")
            |> hd()
            |> String.split()
          end

          assert "size-[14px]" in icon.("skills")
          assert "size-[18px]" in icon.("agents")
        end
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

    # The child row takes the row's own current paint on the sidebar.
    {:ok, view, _html} = live(authed(user!("member")), "/skills")

    [class] =
      view
      |> render()
      |> query(~s(#sidebar [data-destination="skills"]))
      |> LazyHTML.attribute("class")

    for token <- ~w(sidebar-row--child sidebar-row--current bg-base-300 text-base-content),
        do: assert(token in String.split(class), token)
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
