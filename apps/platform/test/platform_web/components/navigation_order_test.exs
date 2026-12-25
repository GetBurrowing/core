defmodule PlatformWeb.Components.NavigationOrderTest do
  @moduledoc """
  A person's own navigation order, as the surfaces draw it (task 01a2522a
  stage 3): the phone bar, the More sheet and the desktop sidebar all read
  `IconRail.navigation/2`, which puts what the person may see through
  `Platform.Navigation.resolve/2` with what they saved. The rule itself is
  pinned in `test/platform/navigation_test.exs`; these pin the drawing.

  There is no screen for changing the order yet, so each test hands the
  surfaces a `%User{}` whose `preferences["nav"]` is already set.

  `async: false`: the extension cases swap `:platform, :extensions`.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias Platform.Access.Scope
  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Inbox
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.CommandPalette.Sources
  alias PlatformWeb.Components.{IconRail, MoreSheet, Sidebar}

  # ── helpers ──────────────────────────────────────────────────────────────

  defp saved(nav), do: %User{preferences: %{"nav" => nav}}

  defp bar(assigns) do
    assigns = Map.merge(%{user: nil, access_scope: nil, inbox_unread_count: 0}, assigns)

    rendered_to_string(~H"""
    <IconRail.bottom_rail
      current_path="/chat"
      user={@user}
      access_scope={@access_scope}
      inbox_unread_count={@inbox_unread_count}
    />
    """)
    |> LazyHTML.from_fragment()
  end

  defp sheet(assigns) do
    assigns = Map.merge(%{user: nil, access_scope: nil, inbox_unread_count: 0}, assigns)

    rendered_to_string(~H"""
    <MoreSheet.more_sheet
      open={true}
      user={@user}
      access_scope={@access_scope}
      inbox_unread_count={@inbox_unread_count}
    />
    """)
    |> LazyHTML.from_fragment()
  end

  defp sidebar(assigns) do
    assigns = Map.merge(%{user: nil, access_scope: nil, inbox_unread_count: 0}, assigns)

    rendered_to_string(~H"""
    <Sidebar.sidebar
      current_path="/chat"
      user={@user}
      access_scope={@access_scope}
      inbox_unread_count={@inbox_unread_count}
      brand_name="Acme Ops"
      current_user="Pat Example"
    />
    """)
    |> LazyHTML.from_fragment()
  end

  defp q(doc, selector), do: LazyHTML.query(doc, selector)
  defp count(doc, selector), do: doc |> q(selector) |> Enum.count()
  defp dest_keys(doc, selector), do: doc |> q(selector) |> LazyHTML.attribute("data-destination")
  defp text(doc, selector), do: doc |> q(selector) |> LazyHTML.text() |> String.trim()

  @bar_tabs "[data-bottom-rail] a.bottom-nav-tab"
  @sheet_rows ".more-sheet-list .more-sheet-row:not([data-native-fallback])"
  @sidebar_rows "#sidebar-nav .sidebar-row"

  defp member!(prefs) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "nav_order_#{n}@example.com",
        name: "Nav Order #{n}",
        oidc_sub: "oidc-nav-order-#{n}",
        preferences: Map.merge(%{"first_run_goal" => "existing"}, prefs)
      })

    acme = Tenancy.get_org_by_slug!("acme")
    Repo.insert!(%OrgMembership{user_id: user.id, org_id: acme.id, role: "admin"})
    user
  end

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  defp inbox_attrs(user_id) do
    %{
      user_id: user_id,
      kind: "chat_mention",
      source_type: "chat_message",
      source_id: Ecto.UUID.generate(),
      title: "You were mentioned",
      body: "…",
      url: "/chat/x"
    }
  end

  # ── the first four are the bar, on every surface ─────────────────────────

  test "the first four are the bar: phone tabs, sidebar top group, and one order for the rest" do
    user = saved(%{"order" => ["files", "tasks", "chat", "agents", "inbox"]})

    assert dest_keys(bar(%{user: user}), @bar_tabs) == ~w(files tasks chat agents)

    side = sidebar(%{user: user})

    assert dest_keys(side, ~s(#sidebar-nav [data-role="sidebar-four"] .sidebar-row)) ==
             ~w(files tasks chat agents)

    # The rest is the same list, in the same order, on phone and desktop.
    rest = dest_keys(sheet(%{user: user}), @sheet_rows)
    assert hd(rest) == "inbox"
    assert Enum.drop(dest_keys(side, @sidebar_rows), 4) == rest

    # Nothing saved: the default four on both.
    assert dest_keys(bar(%{}), @bar_tabs) == ~w(chat calendar inbox tasks)
    assert Enum.take(dest_keys(sidebar(%{}), @sidebar_rows), 4) == ~w(chat calendar inbox tasks)
  end

  test "fewer than four visible items: fewer tabs, no gap, no empty More group" do
    scope = %Scope{actor: :someone, permissions: %{"chat.read" => :all}}
    %{four: four, rest: rest} = IconRail.navigation(scope, nil)

    # This Scope admits fewer than four destinations (Chat among them).
    assert :chat in Enum.map(four, & &1.key)
    assert length(four) < 4
    assert rest == []

    doc = bar(%{access_scope: scope})
    assert dest_keys(doc, @bar_tabs) == Enum.map(four, &to_string(&1.key))
    # Only the tabs and More: no placeholder cell.
    assert count(doc, "[data-bottom-rail] .bottom-nav-tab") == length(four) + 1
    assert count(sidebar(%{access_scope: scope}), ~s([data-role="sidebar-more-label"])) == 0
  end

  # ── tab_icon never raises ────────────────────────────────────────────────

  test "an extension item in the bar draws its own icon" do
    Platform.FixtureExtension.register()
    user = saved(%{"order" => ["fixture", "files", "chat"]})

    doc = bar(%{user: user})
    assert Enum.take(dest_keys(doc, @bar_tabs), 3) == ~w(fixture files chat)

    # The extension's own icon, in the bar's icon box.
    assert count(
             doc,
             ~s(#{@bar_tabs}[data-destination="fixture"] .bottom-nav-icon.hero-puzzle-piece)
           ) ==
             1

    # A core item outside the bar's own glyph set does the same.
    assert count(
             doc,
             ~s(#{@bar_tabs}[data-destination="files"] .bottom-nav-icon.hero-document-text)
           ) ==
             1

    # The bar's own glyph where it has one.
    assert count(
             doc,
             ~s(#{@bar_tabs}[data-destination="chat"] .hero-chat-bubble-oval-left-ellipsis-solid)
           ) == 1

    # No key raises, a map or a bare key, known or not.
    assert IconRail.tab_icon(:fixture, false) == "hero-puzzle-piece"
    assert IconRail.tab_icon(:never_registered, true) == "hero-puzzle-piece"

    assert IconRail.tab_icon(%{key: :files, hero_icon: "hero-document-text"}, true) ==
             "hero-document-text"

    # A plugin's own SVG is painted through dest_icon/1.
    assigns = %{dest: %{key: :plug, label: "Plug", icon_url: "/plugins/x/icon.svg", plugin: "x"}}

    glyph =
      rendered_to_string(~H"""
      <IconRail.tab_glyph dest={@dest} />
      """)

    assert glyph =~ ~s(data-role="plugin-icon")
    assert glyph =~ "bottom-nav-icon"

    # The sidebar's top group draws it too.
    assert count(
             sidebar(%{user: user}),
             ~s([data-role="sidebar-four"] .sidebar-row[data-destination="fixture"] .hero-puzzle-piece)
           ) == 1
  end

  # ── badges follow the item ───────────────────────────────────────────────

  test "Inbox outside the bar puts its count on More" do
    user = saved(%{"order" => ["chat", "calendar", "tasks", "voice", "inbox"]})

    doc = bar(%{user: user, inbox_unread_count: 3})
    refute "inbox" in dest_keys(doc, @bar_tabs)

    more = ~s([data-bottom-rail] [data-destination="more"])
    assert text(doc, ~s(#{more} [data-role="inbox-badge"])) == "3"
    assert doc |> q(more) |> LazyHTML.attribute("aria-label") == ["More, 3 need you in Inbox"]
    assert doc |> q("#native-tab-bridge") |> LazyHTML.attribute("data-inbox-badge") == ["3"]

    # The count also sits on the Inbox row itself, in More and in the sidebar.
    rows = sheet(%{user: user, inbox_unread_count: 3})

    assert text(rows, ~s(#{@sheet_rows}[data-destination="inbox"] [data-role="inbox-badge"])) ==
             "3"

    assert rows
           |> q(~s(#{@sheet_rows}[data-destination="inbox"]))
           |> LazyHTML.attribute("aria-label") ==
             ["Inbox, 3 need you"]

    side = sidebar(%{user: user, inbox_unread_count: 3})

    assert text(side, ~s(#{@sidebar_rows}[data-destination="inbox"] [data-role="inbox-badge"])) ==
             "3"

    # At 0 there is no badge and the plain name.
    quiet = bar(%{user: user, inbox_unread_count: 0})
    assert count(quiet, ~s([data-role="inbox-badge"])) == 0
    assert quiet |> q(more) |> LazyHTML.attribute("aria-label") == ["More"]

    # Control: with Inbox in the bar the badge is on Inbox, and More has none.
    default = bar(%{inbox_unread_count: 3})

    assert text(default, ~s(#{@bar_tabs}[data-destination="inbox"] [data-role="inbox-badge"])) ==
             "3"

    assert count(default, ~s(#{more} [data-role="inbox-badge"])) == 0
    assert default |> q(more) |> LazyHTML.attribute("aria-label") == ["More"]
  end

  test "a hidden Inbox shows no badge and still counts in the title", %{conn: conn} do
    hidden = saved(%{"hidden" => ["inbox"]})

    for doc <- [
          bar(%{user: hidden, inbox_unread_count: 5}),
          sheet(%{user: hidden, inbox_unread_count: 5}),
          sidebar(%{user: hidden, inbox_unread_count: 5})
        ] do
      assert count(doc, ~s([data-destination="inbox"])) == 0
      assert count(doc, ~s([data-role="inbox-badge"])) == 0
    end

    bridge = bar(%{user: hidden, inbox_unread_count: 5}) |> q("#native-tab-bridge")
    assert LazyHTML.attribute(bridge, "data-inbox-badge") == []
    assert LazyHTML.attribute(bridge, "data-inbox-unread") == ["false"]

    # In the running shell: the page title's count is untouched.
    user = member!(%{"nav" => %{"hidden" => ["inbox"]}})
    {:ok, view, _html} = live(login(conn, user), ~p"/chat")
    {:ok, _} = Inbox.emit(inbox_attrs(user.id))

    assert_push_event(view, "app_badge", %{count: 1, label: "1"})
    refute has_element?(view, ~s([data-role="inbox-badge"]))
    refute has_element?(view, ~s(#sidebar-nav [data-destination="inbox"]))

    # Control: the same event for a person who did not hide it draws the badge.
    other = member!(%{})
    {:ok, other_view, _html} = live(login(build_conn(), other), ~p"/chat")
    {:ok, _} = Inbox.emit(inbox_attrs(other.id))
    assert_push_event(other_view, "app_badge", %{count: 1})

    assert has_element?(
             other_view,
             ~s(#sidebar-nav [data-destination="inbox"] [data-role="inbox-badge"])
           )
  end

  # ── a saved order is not a permission, either way ────────────────────────

  test "who may see an item is decided as today" do
    # Everything a person could have saved while they could see it all.
    everything = Enum.map(IconRail.navigable(nil), &to_string(&1.key))
    assert "tasks" in everything and "files" in everything

    user =
      saved(%{
        "order" => ["tasks", "files", "agents"] ++ everything,
        "shown" => everything ++ ["games"]
      })

    # Control: unrestricted, the saved order leads with those three.
    assert dest_keys(bar(%{user: user}), @bar_tabs) |> Enum.take(3) == ~w(tasks files agents)

    # A Scope that admits Chat only.
    scope = %Scope{actor: :someone, permissions: %{"chat.read" => :all}}
    allowed = [scope: scope] |> IconRail.destinations() |> Enum.map(&to_string(&1.key))
    refute "tasks" in allowed
    refute "files" in allowed

    drawn =
      dest_keys(bar(%{user: user, access_scope: scope}), @bar_tabs) ++
        dest_keys(sheet(%{user: user, access_scope: scope}), ".more-sheet-list .more-sheet-row")

    assert "chat" in drawn
    assert drawn -- allowed == []
    assert dest_keys(sidebar(%{user: user, access_scope: scope}), @sidebar_rows) -- allowed == []

    # With and without the saved order, the same set.
    nothing_saved = IconRail.navigation(scope, nil)
    with_saved = IconRail.navigation(scope, user)

    assert Enum.sort(Enum.map(with_saved.available, & &1.key)) ==
             Enum.sort(Enum.map(nothing_saved.available, & &1.key))
  end

  test "hiding is not a permission", %{conn: conn} do
    user = member!(%{"nav" => %{"hidden" => ["tasks"]}})
    conn = login(conn, user)

    # Its list half, in the running shell: no Tasks row anywhere.
    {:ok, view, _html} = live(conn, ~p"/chat")
    refute has_element?(view, ~s(#sidebar-nav [data-destination="tasks"]))
    refute has_element?(view, ~s(#bottom-nav [data-destination="tasks"]))
    refute has_element?(view, ~s(.more-sheet-list [data-destination="tasks"]))
    # Control: a row that is not hidden is there.
    assert has_element?(view, ~s(#sidebar-nav [data-destination="files"]))

    # Its address still opens.
    {:ok, tasks, _html} = live(conn, ~p"/tasks")
    assert tasks.module == PlatformWeb.TasksLive

    # And the command palette still lists it.
    scope = user.id |> Accounts.get_user() |> Scope.for_user()
    items = Sources.load(%{access_scope: scope, user_id: user.id, root_user: false})
    assert Enum.any?(items, &(&1.id == "module:tasks" and &1.path == "/tasks"))
  end

  test "another person's order is unaffected", %{conn: conn} do
    one = member!(%{"nav" => %{"order" => ["files", "voice"], "hidden" => ["calendar"]}})
    other = member!(%{})

    {:ok, _view, html} = live(login(conn, one), ~p"/chat")
    mine = html |> LazyHTML.from_document() |> dest_keys(@sidebar_rows)
    assert Enum.take(mine, 2) == ~w(files voice)
    refute "calendar" in mine

    {:ok, _view, html} = live(login(build_conn(), other), ~p"/chat")
    theirs = html |> LazyHTML.from_document() |> dest_keys(@sidebar_rows)
    assert Enum.take(theirs, 4) == ~w(chat calendar inbox tasks)
  end

  # ── Skills under Agents reads the order as drawn ─────────────────────────

  test "Skills moved away from Agents is an ordinary row; directly after Agents it is its child" do
    child = ~s([data-destination="skills"][data-nav-child="true"])
    lead = ~w(chat calendar inbox tasks)

    # Nothing saved: Skills comes directly after Agents and is drawn under it.
    assert count(sidebar(%{}), "#{@sidebar_rows}#{child}") == 1
    assert count(sheet(%{}), "#{@sheet_rows}#{child}") == 1

    # Moved away: an ordinary row by itself, on both surfaces.
    away = saved(%{"order" => lead ++ ~w(skills voice agents)})
    assert count(sidebar(%{user: away}), ~s(#{@sidebar_rows}[data-destination="skills"])) == 1
    assert count(sidebar(%{user: away}), "#{@sidebar_rows}#{child}") == 0
    assert count(sidebar(%{user: away}), ".sidebar-row--child") == 0
    assert count(sheet(%{user: away}), ~s(#{@sheet_rows}[data-destination="skills"])) == 1
    assert count(sheet(%{user: away}), "#{@sheet_rows}#{child}") == 0

    # Moved back directly after Agents, somewhere else in the list: a child again.
    back = saved(%{"order" => lead ++ ~w(files agents skills voice)})
    assert count(sidebar(%{user: back}), "#{@sidebar_rows}#{child}") == 1
    assert count(sheet(%{user: back}), "#{@sheet_rows}#{child}") == 1

    # Both inside the four: still drawn under Agents in the sidebar's group.
    top = saved(%{"order" => ~w(chat agents skills tasks)})
    assert count(sidebar(%{user: top}), ~s([data-role="sidebar-four"] .sidebar-row#{child})) == 1

    # Agents the last of the four and Skills the first of the rest: they are
    # in different groups, so Skills is not drawn under it.
    split = saved(%{"order" => ~w(chat calendar inbox agents skills)})
    assert count(sidebar(%{user: split}), "#{@sidebar_rows}#{child}") == 0
    assert count(sheet(%{user: split}), "#{@sheet_rows}#{child}") == 0

    # Agents hidden: Skills stays, as an ordinary row.
    alone = saved(%{"hidden" => ["agents"]})
    assert count(sidebar(%{user: alone}), ~s(#{@sidebar_rows}[data-destination="skills"])) == 1
    assert count(sidebar(%{user: alone}), "#{@sidebar_rows}#{child}") == 0

    # Nothing about the relation is stored: the saved value holds three lists.
    assert Map.keys(Platform.Navigation.get(back)) == ~w(hidden order shown)
  end
end
