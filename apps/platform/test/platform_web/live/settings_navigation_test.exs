defmodule PlatformWeb.SettingsNavigationTest.GamesExtension.Kinds.GameStream do
  @moduledoc false
  # A test-only `game_stream` kind, so `Platform.Files.Browser.games_enabled?/0`
  # holds while the extension below is registered. Core names no extension.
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

defmodule PlatformWeb.SettingsNavigationTest.GamesExtension do
  @moduledoc false
  @behaviour Platform.Extension

  @impl true
  def canvas_kinds, do: [PlatformWeb.SettingsNavigationTest.GamesExtension.Kinds.GameStream]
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

defmodule PlatformWeb.SettingsNavigationTest do
  @moduledoc """
  The screen where a person arranges their own navigation (task 01a2522a
  stage 4): Settings → Navigation, the "Customize navigation" sheet
  (`PlatformWeb.SettingsLive.Navigation`), its entry points, and the redraw
  of the person's other open pages.

  Every test drives the real `/settings` LiveView, whose layout carries the
  sidebar, the phone bar and the More sheet, so "the row left the lists" is
  read from the same page the click happened on, and from a second mounted
  page for the other-session cases.

  `async: false`: the extension cases swap `:platform, :extensions`.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Access.Scope
  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Navigation
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.CommandPalette.Sources
  alias PlatformWeb.Components.IconRail

  @sheet_path "/settings?sheet=navigation"
  @bar_tabs "[data-bottom-rail] a.bottom-nav-tab"
  @sheet_rows "#more-sheet .more-sheet-list .more-sheet-row[data-destination]:not([data-native-fallback])"
  @sidebar_rows "#sidebar-nav .sidebar-row"
  @sidebar_four ~s(#sidebar-nav [data-role="sidebar-four"] .sidebar-row)

  # ── helpers ──────────────────────────────────────────────────────────────

  defp person!(prefs \\ %{}) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "nav_screen_#{n}@example.com",
        name: "Nav Screen #{n}",
        oidc_sub: "oidc-nav-screen-#{n}",
        preferences: Map.merge(%{"first_run_goal" => "existing"}, prefs)
      })

    acme = Tenancy.get_org_by_slug!("acme")
    Repo.insert!(%OrgMembership{user_id: user.id, org_id: acme.id, role: "admin"})
    user
  end

  defp login(user), do: init_test_session(build_conn(), current_user_id: user.id)

  defp open!(user) do
    {:ok, view, _html} = live(login(user), @sheet_path)
    view
  end

  defp doc(view), do: view |> render() |> LazyHTML.from_document()
  defp q(doc, selector), do: LazyHTML.query(doc, selector)
  defp dest_keys(doc, selector), do: doc |> q(selector) |> LazyHTML.attribute("data-destination")

  # The keys the screen lists in one of its three groups.
  defp listed(view, group) do
    view
    |> doc()
    |> q(~s([data-role="nav-#{group}"] [data-role="nav-item"]))
    |> LazyHTML.attribute("data-key")
  end

  defp bar(view), do: view |> doc() |> dest_keys(@bar_tabs)
  defp sidebar(view), do: view |> doc() |> dest_keys(@sidebar_rows)
  defp sidebar_four(view), do: view |> doc() |> dest_keys(@sidebar_four)
  defp more(view), do: view |> doc() |> dest_keys(@sheet_rows)

  defp stored(user), do: user.id |> Accounts.get_user() |> Navigation.get()
  defp raw_nav(user), do: Accounts.get_user(user.id).preferences["nav"]

  defp press(view, action, key), do: view |> element("#nav-#{action}-#{key}") |> render_click()

  defp palette(user) do
    scope = user.id |> Accounts.get_user() |> Scope.for_user()
    Sources.load(%{access_scope: scope, user_id: user.id, root_user: false})
  end

  # ── the screen and its entry points ──────────────────────────────────────

  test "the sheet opens from /settings?sheet=navigation" do
    user = person!()

    # Plain /settings: the row is there, the sheet is shut and lists nothing.
    {:ok, view, _html} = live(login(user), "/settings")
    assert has_element?(view, ~s([data-role="settings-navigation"]), "Navigation")
    refute has_element?(view, ~s([data-role="nav-customize"]))

    # The row's value is the labels of the person's four.
    assert view |> element(~s([data-role="settings-navigation-value"])) |> render() =~
             "Chat, Calendar, Inbox, Tasks"

    # The address opens it.
    view = open!(user)
    assert has_element?(view, ~s(#settings-navigation-sheet [data-role="nav-customize"]))
    assert has_element?(view, ~s([data-role="nav-customize-title"]), "Customize navigation")
    assert listed(view, "four") == ~w(chat calendar inbox tasks)

    # And so does the row, without the address.
    {:ok, view, _html} = live(login(user), "/settings")
    view |> element(~s([data-role="settings-navigation"])) |> render_click()
    assert listed(view, "four") == ~w(chat calendar inbox tasks)
  end

  test "every entry point leads to the screen's address" do
    user = person!()
    {:ok, view, _html} = live(login(user), "/chat")

    for selector <- [
          ~s(#sidebar [data-role="sidebar-customize"]),
          ~s(#more-sheet .more-sheet-list [data-role="more-customize"])
        ] do
      assert view |> element(selector) |> render() =~ "Customize"
      assert view |> doc() |> q(selector) |> LazyHTML.attribute("href") == [@sheet_path]
    end

    # "Customize" is the LAST row of the More list, after every destination,
    # and it is not a destination.
    last = view |> doc() |> q("#more-sheet .more-sheet-list > a:last-child")
    assert LazyHTML.attribute(last, "data-role") == ["more-customize"]
    assert LazyHTML.attribute(last, "data-destination") == []

    # The /more page ends with it too.
    {:ok, page, _html} = live(login(user), "/more")

    assert page
           |> doc()
           |> q(~s(#more-page .more-sheet-list > a:last-child))
           |> LazyHTML.attribute("href") == [@sheet_path]

    # Following the sidebar's control mounts Settings with the sheet open.
    {:ok, settings, _html} =
      view
      |> element(~s(#sidebar [data-role="sidebar-customize"]))
      |> render_click()
      |> follow_redirect(login(user), @sheet_path)

    assert has_element?(settings, ~s([data-role="nav-customize"]))
  end

  test "the copy: headings, numbers, helper, the empty Hidden line and accessible names" do
    view = open!(person!())
    html = render(view)

    for words <- [
          "Customize navigation",
          "Your phone&#39;s four",
          "These four are the bar at the bottom of your phone and the top of your sidebar.",
          "More destinations",
          "Hidden",
          "Nothing is hidden.",
          "Reset to default"
        ] do
      assert html =~ words, words
    end

    # The four are numbered 1 to 4; the rest carry no number.
    numbers =
      view
      |> doc()
      |> q(~s([data-role="nav-four"] [data-role="nav-number"]))
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert numbers == ~w(1 2 3 4)

    assert view |> doc() |> q(~s([data-role="nav-rest"] [data-role="nav-number"])) |> Enum.count() ==
             0

    # Every control is a button with a name a screen reader can say.
    for name <- ["Move Calendar up", "Move Calendar down", "Hide Calendar"] do
      assert has_element?(view, ~s(#settings-navigation-sheet button[aria-label="#{name}"])), name
    end

    assert has_element?(view, "button#nav-hide-calendar", "Hide")
  end

  test "the iPhone-app line is in the screen, shown only inside the app" do
    view = open!(person!())

    # One line, under the first heading, with the stage 3 attribute app.css
    # hides everywhere except inside an app whose own bar cannot draw every
    # item.
    note = view |> doc() |> q(~s([data-role="nav-app-note"][data-native-fallback]))
    assert Enum.count(note) == 1

    assert note |> LazyHTML.text() |> String.trim() ==
             "In the iPhone app, the bar shows only Chat, Calendar and Inbox for now. The others are under More."

    css = File.read!(Path.expand("../../../assets/css/app.css", __DIR__))
    assert css =~ ~r/\[data-native-fallback\]\s*\{\s*display:\s*none\s*!important/

    assert css =~
             ~s|html[data-native-tab-bar]:not([data-native-tab-catalog~="2"]) [data-native-fallback]|
  end

  # ── moving ───────────────────────────────────────────────────────────────

  test "moving the fifth item up puts it in the bar" do
    user = person!()
    view = open!(user)

    [fifth | _] = listed(view, "rest")
    assert listed(view, "four") == ~w(chat calendar inbox tasks)
    refute fifth in bar(view)

    press(view, "up", fifth)

    # It is the fourth of the four, and the old fourth is the first of the
    # rest: on the screen, in the phone bar and in the sidebar's top group,
    # all on this page without a reload.
    assert listed(view, "four") == ["chat", "calendar", "inbox", fifth]
    assert hd(listed(view, "rest")) == "tasks"
    assert bar(view) == ["chat", "calendar", "inbox", fifth]
    assert sidebar_four(view) == ["chat", "calendar", "inbox", fifth]
    assert hd(more(view)) == "tasks"

    # Stored on the server, and the Settings row's value follows.
    assert Enum.take(stored(user)["order"], 4) == ["chat", "calendar", "inbox", fifth]

    # Keyboard focus is sent back to the button that was pressed: the patch
    # moved it in the page, and a moved button loses focus.
    assert view |> doc() |> q(~s([data-role="nav-focus"])) |> LazyHTML.attribute("data-target") ==
             ["nav-up-#{fifth}"]

    [marker] = view |> doc() |> q(~s([data-role="nav-focus"])) |> LazyHTML.attribute("id")

    # Moving down is the opposite step, and it sends focus again (a fresh
    # marker, so the page runs it again).
    press(view, "down", fifth)

    assert view |> doc() |> q(~s([data-role="nav-focus"])) |> LazyHTML.attribute("data-target") ==
             ["nav-down-#{fifth}"]

    assert [again] = view |> doc() |> q(~s([data-role="nav-focus"])) |> LazyHTML.attribute("id")
    assert again != marker
    assert render(view) =~ "phx-mounted"

    # Closing the sheet forgets it: opening it again does not pull focus.
    render_hook(view, "close_settings_sheet", %{})
    view |> element(~s([data-role="settings-navigation"])) |> render_click()
    assert has_element?(view, ~s([data-role="nav-customize"]))
    assert view |> doc() |> q(~s([data-role="nav-focus"])) |> Enum.count() == 0
    assert listed(view, "four") == ~w(chat calendar inbox tasks)
    assert hd(listed(view, "rest")) == fifth
  end

  test "an extension's item can be moved into the four" do
    Platform.FixtureExtension.register()
    user = person!()
    # The extension's own permission, held somewhere: what lights its item.
    acme = Tenancy.get_org_by_slug!("acme")
    {:ok, project} = Platform.Tasks.create_project(%{name: "Nav fixture", org_id: acme.id})

    {:ok, _} =
      Platform.Access.Grants.grant(%{
        principal: user,
        permission: "fixture.use",
        resource: project
      })

    view = open!(user)

    assert "fixture" in listed(view, "rest")
    refute "fixture" in bar(view)

    # Up, one step at a time, until it is one of the four.
    Enum.reduce_while(1..20, nil, fn _, _ ->
      if "fixture" in listed(view, "four") do
        {:halt, nil}
      else
        press(view, "up", "fixture")
        {:cont, nil}
      end
    end)

    assert "fixture" in listed(view, "four")
    assert "fixture" in bar(view)
    assert "fixture" in sidebar_four(view)
    # Only the item's key is stored.
    assert "fixture" in Enum.take(stored(user)["order"], 4)
    assert has_element?(view, ~s(button[aria-label="Move Fixture up"]))
  end

  test "first row cannot move up, last cannot move down" do
    user = person!()
    view = open!(user)
    all = listed(view, "four") ++ listed(view, "rest")
    first = hd(all)
    last = List.last(all)

    # The ends say so, and only the ends.
    assert has_element?(view, ~s(#nav-up-#{first}[aria-disabled="true"]))
    assert has_element?(view, ~s(#nav-down-#{last}[aria-disabled="true"]))

    assert view
           |> doc()
           |> q(~s([data-role="nav-item"] button[aria-disabled="true"]))
           |> Enum.count() ==
             2

    # Pressing them anyway changes nothing, on the screen or in the store.
    press(view, "up", first)
    press(view, "down", last)
    assert listed(view, "four") ++ listed(view, "rest") == all
    assert raw_nav(user) == nil

    # Control: the same buttons one row in do move.
    press(view, "down", first)
    assert hd(listed(view, "four")) == Enum.at(all, 1)
    assert has_element?(view, ~s(#nav-up-#{Enum.at(all, 1)}[aria-disabled="true"]))
    refute has_element?(view, ~s(#nav-up-#{first}[aria-disabled="true"]))
  end

  test "at the ends only the arrow is dimmed, never the button (its focus ring stays at full strength)" do
    user = person!()
    view = open!(user)
    all = listed(view, "four") ++ listed(view, "rest")
    first = hd(all)
    last = List.last(all)
    second = Enum.at(all, 1)

    classes = fn selector ->
      view
      |> doc()
      |> q(selector)
      |> LazyHTML.attribute("class")
      |> Enum.flat_map(&String.split/1)
    end

    dimmed? = fn selector -> Enum.any?(classes.(selector), &(&1 =~ "opacity")) end

    for id <- ["nav-up-#{first}", "nav-down-#{last}"] do
      # Still announced as unavailable, exactly as before.
      assert has_element?(view, ~s(##{id}[aria-disabled="true"]))
      # The arrow inside carries the dimming.
      assert "opacity-40" in classes.(~s(##{id} > span[aria-hidden="true"]))
      # The button itself carries no opacity class of any kind (an
      # `aria-disabled:opacity-*` on it would fade the focus ring with it).
      assert classes.("##{id}") != []
      refute dimmed?.("##{id}")
    end

    # Control: a button that can move has a full-strength arrow.
    for id <- ["nav-down-#{first}", "nav-up-#{second}", "nav-up-#{last}"] do
      refute has_element?(view, ~s(##{id}[aria-disabled]))

      assert classes.(~s(##{id} > span[aria-hidden="true"])) == [] or
               not dimmed?.(~s(##{id} > span[aria-hidden="true"]))

      refute dimmed?.("##{id}")
    end

    # The same two, and only they, across the whole list.
    assert view
           |> doc()
           |> q(~s([data-role="nav-item"] span.opacity-40))
           |> Enum.count() == 2
  end

  # ── hiding and restoring ─────────────────────────────────────────────────

  test "hide removes the row from sidebar, bar and More, and the address still opens" do
    user = person!()
    view = open!(user)

    # Tasks is in the bar and the sidebar's four; Files is a More row.
    assert "tasks" in bar(view) and "tasks" in sidebar(view)
    assert "files" in more(view) and "files" in sidebar(view)

    press(view, "hide", "tasks")
    press(view, "hide", "files")

    for key <- ~w(tasks files) do
      refute key in bar(view), key
      refute key in sidebar(view), key
      refute key in more(view), key
      assert key in listed(view, "hidden"), key
      assert has_element?(view, "button#nav-restore-#{key}", "Restore")
    end

    # The bar is filled from the rest: no gap.
    assert length(bar(view)) == 4
    assert stored(user)["hidden"] == ~w(tasks files)
    refute render(view) =~ "Nothing is hidden."

    # Hiding is not a permission: both addresses still open.
    {:ok, tasks, _html} = live(login(user), ~p"/tasks")
    assert tasks.module == PlatformWeb.TasksLive
    refute has_element?(tasks, ~s(#sidebar-nav [data-destination="tasks"]))
    {:ok, files, _html} = live(login(user), ~p"/files")
    assert files.module == PlatformWeb.FilesLive
  end

  test "hiding the page a person is on does not move them" do
    # The screen lives on Settings, which is not an item; Chat can be hidden
    # like any other and the person stays where they are.
    user = person!()
    view = open!(user)
    press(view, "hide", "chat")

    refute "chat" in bar(view)
    # Still the same page, with the screen open and Chat offered for restore.
    assert has_element?(view, ~s([data-role="nav-customize"]))
    assert has_element?(view, "button#nav-restore-chat", "Restore")
  end

  test "a hidden item is still in the command palette" do
    user = person!()
    assert Enum.any?(palette(user), &(&1.id == "module:changelog"))

    view = open!(user)
    press(view, "hide", "changelog")
    assert "changelog" in listed(view, "hidden")
    refute "changelog" in sidebar(view)

    assert Enum.any?(palette(user), &(&1.id == "module:changelog" and &1.path == "/changelog"))
  end

  test "restore brings it back at the end" do
    user = person!()
    view = open!(user)
    before = listed(view, "four") ++ listed(view, "rest")
    assert Enum.at(before, 1) == "calendar"

    press(view, "hide", "calendar")
    refute "calendar" in sidebar(view)

    assert view |> doc() |> q(~s([data-role="nav-focus"])) |> LazyHTML.attribute("data-target") ==
             ["nav-restore-calendar"]

    press(view, "restore", "calendar")

    # Focus went to Restore after Hide, and goes to Hide after Restore.
    assert view |> doc() |> q(~s([data-role="nav-focus"])) |> LazyHTML.attribute("data-target") ==
             ["nav-hide-calendar"]

    # Back in every list, as the LAST item, not where it was.
    after_restore = listed(view, "four") ++ listed(view, "rest")
    assert List.last(after_restore) == "calendar"
    assert after_restore == List.delete(before, "calendar") ++ ["calendar"]
    assert List.last(sidebar(view)) == "calendar"
    assert List.last(more(view)) == "calendar"
    assert listed(view, "hidden") == []
    assert stored(user)["hidden"] == []
    assert render(view) =~ "Nothing is hidden."
  end

  test "Games appears only after Show" do
    Platform.FixtureExtension.register([__MODULE__.GamesExtension])
    assert Platform.Files.Browser.games_enabled?()
    user = person!()
    view = open!(user)

    # Off for everybody until turned on: in no list, and offered under
    # Hidden with "Show" (not "Restore": the person never hid it).
    refute "games" in sidebar(view)
    refute "games" in more(view)
    refute "games" in bar(view)
    assert listed(view, "hidden") == ["games"]
    assert has_element?(view, ~s(button#nav-show-games[aria-label="Show Games"]), "Show")
    refute has_element?(view, "#nav-restore-games")
    refute render(view) =~ "Nothing is hidden."

    press(view, "show", "games")

    assert "games" in sidebar(view)
    assert "games" in more(view)
    assert listed(view, "hidden") == []
    assert stored(user)["shown"] == ["games"]

    # Hidden again, it is off again, and still offered with "Show".
    press(view, "hide", "games")
    refute "games" in sidebar(view)
    assert has_element?(view, "button#nav-show-games", "Show")
  end

  test "reset to default clears the stored value" do
    user = person!()
    view = open!(user)
    default = listed(view, "four") ++ listed(view, "rest")

    press(view, "hide", "calendar")
    press(view, "up", "files")
    refute raw_nav(user) in [nil, %{"order" => [], "hidden" => [], "shown" => []}]

    view |> element(~s([data-role="nav-reset"])) |> render_click()

    assert raw_nav(user) == %{"order" => [], "hidden" => [], "shown" => []}
    assert listed(view, "four") ++ listed(view, "rest") == default
    assert listed(view, "hidden") == []
    assert bar(view) == ~w(chat calendar inbox tasks)
  end

  # Turned around on the architect's word (plan review, point 2): a stored
  # key that has no item right now is NOT dropped at the next save. A plugin
  # that is off for a day keeps its place, and a hidden one stays hidden.
  test "a stored key without an item is kept on save" do
    user =
      person!(%{
        "nav" => %{
          "order" => ["files", "away_plugin", "chat"],
          "hidden" => ["gone_plugin"],
          "shown" => ["old_switch"]
        }
      })

    view = open!(user)

    # Not shown anywhere on the screen or in a list.
    for key <- ~w(away_plugin gone_plugin old_switch) do
      refute has_element?(view, "#nav-item-#{key}"), key
      refute key in sidebar(view), key
    end

    assert Enum.take(listed(view, "four"), 2) == ~w(files chat)

    # Three saves of three kinds.
    press(view, "down", "files")
    press(view, "hide", "inbox")
    press(view, "restore", "inbox")

    nav = stored(user)
    assert "away_plugin" in nav["order"]
    # It kept its place: still directly after the key it followed.
    assert Enum.at(nav["order"], Enum.find_index(nav["order"], &(&1 == "files")) + 1) ==
             "away_plugin"

    assert "gone_plugin" in nav["hidden"]
    assert "old_switch" in nav["shown"]

    # Only Reset clears them.
    view |> element(~s([data-role="nav-reset"])) |> render_click()
    assert stored(user) == %{"order" => [], "hidden" => [], "shown" => []}
  end

  # ── one person, several windows; several people ─────────────────────────

  # Built as: the other window redraws AT ONCE, without a reload and without
  # a page change (a message on the person's own topic makes its shell
  # re-read the record).
  test "the other session of the same person redraws" do
    user = person!()

    # The "phone": another page of the same person, mounted before the change.
    {:ok, other, _html} = live(login(user), "/more")
    assert bar(other) == ~w(chat calendar inbox tasks)
    assert "files" in more(other)

    view = open!(user)
    press(view, "hide", "calendar")
    press(view, "up", "files")

    # No reload, no navigation: the same mounted page, rendered again.
    assert "calendar" not in bar(other)
    assert "calendar" not in sidebar(other)
    assert bar(other) == bar(view)
    assert sidebar(other) == sidebar(view)
    assert more(other) == more(view)

    # A second customise screen follows as well.
    other_screen = open!(user)
    press(view, "restore", "calendar")
    assert listed(other_screen, "hidden") == []
    assert List.last(listed(other_screen, "rest")) == "calendar"

    # And a write that does not come from a page at all reaches every one.
    {:ok, _} = Navigation.change(user.id, IconRail.navigable(nil), :reset)
    assert bar(other) == ~w(chat calendar inbox tasks)
    assert bar(view) == ~w(chat calendar inbox tasks)
  end

  test "another person's lists do not change" do
    one = person!()
    other = person!()

    {:ok, theirs, _html} = live(login(other), "/more")
    before = {bar(theirs), sidebar(theirs), more(theirs)}

    view = open!(one)
    press(view, "hide", "calendar")
    press(view, "up", "files")
    assert "calendar" not in bar(view)

    # Their open page, rendered again, and a fresh mount: both unchanged.
    assert {bar(theirs), sidebar(theirs), more(theirs)} == before
    {:ok, fresh, _html} = live(login(other), "/more")
    assert {bar(fresh), sidebar(fresh), more(fresh)} == before
    assert raw_nav(other) == nil
  end

  test "an event naming another person's id changes nothing for them" do
    one = person!()
    other = person!()
    view = open!(one)

    for {event, params} <- [
          {"nav_hide", %{"key" => "calendar"}},
          {"nav_move", %{"key" => "files", "dir" => "up"}},
          {"nav_show", %{"key" => "calendar"}},
          {"nav_restore", %{"key" => "calendar"}},
          {"nav_hide", %{"key" => "tasks"}},
          {"nav_reset", %{}},
          {"nav_hide", %{"key" => "inbox"}}
        ],
        id_param <- ~w(user_id id person_id current_user_id) do
      render_hook(view, event, Map.put(params, id_param, other.id))
    end

    # Nothing was written for the person named in the events.
    assert raw_nav(other) == nil
    {:ok, theirs, _html} = live(login(other), "/more")
    assert bar(theirs) == ~w(chat calendar inbox tasks)

    # Control: the same events did act, on the signed-in person.
    assert stored(one)["hidden"] == ["inbox"]
    refute "inbox" in bar(view)
  end

  test "an event with a key the person has no item for writes nothing" do
    user = person!()
    view = open!(user)

    for params <- [%{"key" => "never_registered"}, %{"key" => 7}, %{}] do
      render_hook(view, "nav_hide", params)
      render_hook(view, "nav_move", Map.put(params, "dir", "up"))
    end

    assert raw_nav(user) == nil
  end
end
