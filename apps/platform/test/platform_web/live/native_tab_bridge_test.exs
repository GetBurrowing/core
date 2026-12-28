defmodule PlatformWeb.NativeTabBridgeTest do
  @moduledoc """
  The `#native-tab-bridge` span inside `bottom_rail/1` (task 01a1557b stage 3):
  the NativeTabBar hook reads it to drive the iOS app's native tab bar. These
  check that the shell renders it with the attributes the bar itself shows.
  """
  use PlatformWeb.ConnCase, async: false
  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Inbox
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.Components.IconRail

  @bridge "#bottom-nav #native-tab-bridge[phx-hook='NativeTabBar'][hidden]"
  @more ~s([data-bottom-rail] button[data-destination="more"])

  defp authenticated_conn(conn) do
    user =
      Repo.insert!(%User{
        email: "native_tab_#{System.unique_integer([:positive])}@example.com",
        name: "Native Tab Test User",
        oidc_sub: "oidc-native-tab-#{System.unique_integer([:positive])}",
        preferences: %{"first_run_goal" => "existing"}
      })

    acme = Tenancy.get_org_by_slug!("acme")
    Repo.insert!(%OrgMembership{user_id: user.id, org_id: acme.id, role: "admin"})
    init_test_session(conn, current_user_id: user.id)
  end

  defp items_attr(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#native-tab-bridge")
    |> LazyHTML.attribute("data-items")
  end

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

  test "data-items is mobile_tab_keys/0 then more, in order" do
    assigns = %{}

    html =
      rendered_to_string(~H"""
      <IconRail.bottom_rail current_path="/chat" />
      """)

    expected = Enum.map_join(IconRail.mobile_tab_keys(), ",", &to_string/1) <> ",more"
    assert items_attr(html) == [expected]
    assert expected == "chat,calendar,inbox,tasks,more"
  end

  test "/chat selects chat, More closed, no unread", %{conn: conn} do
    {:ok, view, _html} = live(authenticated_conn(conn), ~p"/chat")

    assert has_element?(view, @bridge)

    assert has_element?(
             view,
             "#native-tab-bridge[data-items='chat,calendar,inbox,tasks,more']"
           )

    assert has_element?(view, "#native-tab-bridge[data-active-key='chat']")
    assert has_element?(view, "#native-tab-bridge[data-more-open='false']")
    assert has_element?(view, "#native-tab-bridge[data-inbox-unread='false']")
    refute has_element?(view, "#native-tab-bridge[data-inbox-badge]")
  end

  # Task 01a1b673 stage 3: the native bar shows the web badge's label, so the
  # bridge carries badge_text/1 of the count, and nothing at 0.
  test "data-inbox-badge is the web badge's label, absent at 0" do
    for {count, label} <- [{1, "1"}, {7, "7"}, {9, "9"}, {10, "9+"}, {12, "9+"}] do
      assigns = %{count: count}

      html =
        rendered_to_string(~H"""
        <IconRail.bottom_rail current_path="/chat" inbox_unread_count={@count} />
        """)

      doc = LazyHTML.from_fragment(html)

      assert doc |> LazyHTML.query("#native-tab-bridge") |> LazyHTML.attribute("data-inbox-badge") ==
               [label]

      assert doc
             |> LazyHTML.query("#native-tab-bridge")
             |> LazyHTML.attribute("data-inbox-unread") ==
               ["true"]

      assert doc
             |> LazyHTML.query("#bottom-nav [data-role='inbox-badge']")
             |> LazyHTML.text()
             |> String.trim() == label
    end

    for count <- [0, -1, nil] do
      assigns = %{count: count}

      html =
        rendered_to_string(~H"""
        <IconRail.bottom_rail current_path="/chat" inbox_unread_count={@count} />
        """)

      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query("#native-tab-bridge[data-inbox-badge]") |> Enum.count() == 0

      assert doc
             |> LazyHTML.query("#native-tab-bridge")
             |> LazyHTML.attribute("data-inbox-unread") ==
               ["false"]
    end
  end

  # Task 01a174e8 stage 1: the hook reads the bar's inks off these two probes.
  # They are not tabs: nothing that matches .bottom-nav-tab may see them.
  test "the bridge carries the two ink probes, which are not bar tabs", %{conn: conn} do
    {:ok, view, html} = live(authenticated_conn(conn), ~p"/chat")

    assert has_element?(view, "#bottom-nav #native-tab-bridge > span[data-native-ink='selected']")

    assert has_element?(
             view,
             "#bottom-nav #native-tab-bridge > span[data-native-ink='unselected']"
           )

    refute has_element?(view, "[data-native-ink].bottom-nav-tab")
    refute has_element?(view, ".bottom-nav-tab [data-native-ink]")

    probes =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#native-tab-bridge [data-native-ink]")
      |> LazyHTML.attribute("data-native-ink")

    assert probes == ["selected", "unselected"]
  end

  # Task 01a2522a stage 3: Tasks is one of the default four, but an app build
  # with the first catalog cannot draw or select it and reaches it through
  # More, so the bridge still tells it More; the real key rides
  # data-active-key-any for a build that can draw any item. The web bar
  # itself lights Tasks.
  test "/tasks selects more for the first native catalog, and says tasks beside it", %{conn: conn} do
    {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks")
    assert has_element?(view, "#native-tab-bridge[data-active-key='more']")
    assert has_element?(view, "#native-tab-bridge[data-active-key-any='tasks']")
    assert has_element?(view, "#bottom-nav a.bottom-nav-tab--active[data-destination='tasks']")
  end

  test "/inbox selects inbox", %{conn: conn} do
    {:ok, view, _html} = live(authenticated_conn(conn), ~p"/inbox")
    assert has_element?(view, "#native-tab-bridge[data-active-key='inbox']")
  end

  test "More open selects more and sets data-more-open, and closing restores", %{conn: conn} do
    {:ok, view, _html} = live(authenticated_conn(conn), ~p"/chat")

    view |> element(@more) |> render_click()
    assert has_element?(view, "#native-tab-bridge[data-active-key='more'][data-more-open='true']")

    view |> element(@more) |> render_click()

    assert has_element?(
             view,
             "#native-tab-bridge[data-active-key='chat'][data-more-open='false']"
           )
  end

  test "inbox unread above 0 sets data-inbox-unread true and data-inbox-badge to the count",
       %{conn: conn} do
    conn = authenticated_conn(conn)
    user_id = conn.private.plug_session["current_user_id"]
    {:ok, _} = Inbox.emit(inbox_attrs(user_id))

    {:ok, view, _html} = live(conn, ~p"/tasks")
    assert has_element?(view, "#native-tab-bridge[data-inbox-unread='true']")
    refute has_element?(view, "#native-tab-bridge[data-inbox-unread='false']")
    assert has_element?(view, "#native-tab-bridge[data-inbox-badge='1']")

    {:ok, _} = Inbox.emit(inbox_attrs(user_id))
    assert render(view) =~ ~s(data-inbox-badge="2")
    assert has_element?(view, "#native-tab-bridge[data-inbox-badge='2']")

    assert has_element?(
             view,
             "#bottom-nav a[data-destination='inbox'] [data-role='inbox-badge']"
           )
  end

  # ── Task 01a2522a stage 3: the person's own four ─────────────────────────

  defp saved(nav), do: %User{preferences: %{"nav" => nav}}

  defp sheet_doc(assigns) do
    assigns = Map.merge(%{user: nil}, assigns)

    rendered_to_string(~H"""
    <PlatformWeb.Components.MoreSheet.more_sheet open={true} user={@user} />
    """)
    |> LazyHTML.from_fragment()
  end

  test "the bridge sends the person's four" do
    assigns = %{user: saved(%{"order" => ["files", "tasks", "chat", "inbox"]})}

    html =
      rendered_to_string(~H"""
      <IconRail.bottom_rail current_path="/files" user={@user} />
      """)

    assert items_attr(html) == ["files,tasks,chat,inbox,more"]

    # What the bridge sends is what the web bar draws, in the same order.
    bar =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-bottom-rail] .bottom-nav-tab")
      |> LazyHTML.attribute("data-destination")

    assert Enum.join(bar, ",") == "files,tasks,chat,inbox,more"

    # Files is selected on the web bar. An app with the first catalog cannot
    # select it, so it is told More; the real key rides beside it.
    bridge = html |> LazyHTML.from_fragment() |> LazyHTML.query("#native-tab-bridge")
    assert LazyHTML.attribute(bridge, "data-active-key") == ["more"]
    assert LazyHTML.attribute(bridge, "data-active-key-any") == ["files"]

    # A key the first catalog can draw is sent as itself.
    assigns = %{user: assigns.user}

    html =
      rendered_to_string(~H"""
      <IconRail.bottom_rail current_path="/inbox" user={@user} />
      """)

    bridge = html |> LazyHTML.from_fragment() |> LazyHTML.query("#native-tab-bridge")
    assert LazyHTML.attribute(bridge, "data-active-key") == ["inbox"]
    assert LazyHTML.attribute(bridge, "data-active-key-any") == ["inbox"]

    # Hidden items and a fifth item are not sent.
    assigns = %{user: saved(%{"order" => ["files", "tasks"], "hidden" => ["chat", "tasks"]})}

    html =
      rendered_to_string(~H"""
      <IconRail.bottom_rail current_path="/files" user={@user} />
      """)

    assert items_attr(html) == ["files,calendar,inbox,voice,more"]
  end

  test "a bar item the app cannot draw stays reachable in More inside the app" do
    fallback = ".more-sheet-list a.more-sheet-row[data-native-fallback]"

    # Nothing saved: Tasks is in the four and outside the first native
    # catalog (Chat, Calendar, Inbox), so More lists it for such an app.
    doc = sheet_doc(%{})
    assert doc |> LazyHTML.query(fallback) |> LazyHTML.attribute("data-destination") == ["tasks"]
    assert doc |> LazyHTML.query(fallback) |> LazyHTML.attribute("href") == ["/tasks"]
    assert IconRail.native_catalog_keys() == [:chat, :calendar, :inbox]

    # A person's own four, with an extension's item among them: every one
    # the app cannot draw is listed, in bar order, and none it can.
    Platform.FixtureExtension.register()
    doc = sheet_doc(%{user: saved(%{"order" => ["fixture", "chat", "files", "inbox"]})})

    assert doc |> LazyHTML.query(fallback) |> LazyHTML.attribute("data-destination") ==
             ["fixture", "files"]

    # The four are only fallback rows there, never ordinary More rows.
    ordinary =
      doc
      |> LazyHTML.query(".more-sheet-list .more-sheet-row:not([data-native-fallback])")
      |> LazyHTML.attribute("data-destination")

    assert ordinary -- ["fixture", "chat", "files", "inbox"] == ordinary

    # A bar of only Chat, Calendar and Inbox: nothing to fall back to.
    others =
      for dest <- IconRail.navigable(nil),
          dest.key not in IconRail.native_catalog_keys(),
          do: to_string(dest.key)

    only_three = saved(%{"hidden" => others})

    assert Enum.map(IconRail.tab_destinations(nil, only_three), & &1.key) ==
             [:chat, :calendar, :inbox]

    assert sheet_doc(%{user: only_three}) |> LazyHTML.query(fallback) |> Enum.count() == 0

    # The `/more` page renders the same fallback rows.
    assigns = %{}

    page =
      rendered_to_string(~H"""
      <PlatformWeb.Components.MoreSheet.more_entries />
      """)

    assert page
           |> LazyHTML.from_fragment()
           |> LazyHTML.query("a.more-sheet-row[data-native-fallback]")
           |> LazyHTML.attribute("data-destination") == ["tasks"]

    # app.css: hidden everywhere, shown only inside an app with the native
    # bar that has not announced the wider catalog.
    css = File.read!("assets/css/app.css")

    assert css =~ ~r/\n\[data-native-fallback\] \{\s*display: none !important;\s*\}/

    assert css =~
             ~r/html\[data-native-tab-bar\]:not\(\[data-native-tab-catalog~="2"\]\) \[data-native-fallback\] \{\s*display: flex !important;\s*\}/

    # Positive control for the two patterns: no other rule un-hides the rows.
    assert css |> String.split("[data-native-fallback]") |> length() == 3
  end
end
