defmodule PlatformWeb.Components.IconRailTest do
  @moduledoc """
  The canonical destination list and the phone tab bar (`bottom_rail/1`).
  The desktop icon rail these tests also covered was deleted by Burrow
  redesign 22 stage 1; its replacement, the desktop sidebar, is pinned in
  `sidebar_test.exs`.
  """

  use ExUnit.Case, async: true
  import Phoenix.Component
  import Phoenix.LiveViewTest
  import PlatformWeb.Components.IconRail

  defp render_bottom_rail(assigns) do
    assigns =
      Map.merge(
        %{
          current_path: "/chat",
          root_user: false
        },
        assigns
      )

    assigns = Map.merge(%{more_open: false, inbox_unread_count: 0}, assigns)

    rendered_to_string(~H"""
    <.bottom_rail
      current_path={@current_path}
      root_user={@root_user}
      more_open={@more_open}
      inbox_unread_count={@inbox_unread_count}
    />
    """)
  end

  describe "destinations/1" do
    test "UI copy: Org memory and Agents (task 01a1557a-807f stage 2 renames)" do
      by_key = Map.new(destinations(root_user: true), &{&1.key, &1})
      assert by_key[:context].label == "Org memory"
      assert by_key[:agents].label == "Agents"
      # Renames are UI copy only: keys and routes stay.
      assert by_key[:context].path == "/org_memory"
      assert by_key[:agents].path == "/control"
    end

    test "Changelog is a More-sheet destination" do
      dest = Enum.find(destinations(root_user: true), &(&1.key == :changelog))
      assert %{cluster: :sheet, path: "/changelog", hero_icon: "hero-newspaper"} = dest
      assert :changelog in Enum.map(more_sheet_rows(nil, true), & &1.key)
    end

    test "returns 11 destinations for a non-Acme user (Admin + Prompts filtered out)" do
      # Count bumped from 7 → 8 when ADR-0042 stage 5 added the Files
      # destination (working cluster, root_only?: false), 8 → 9 when
      # task 019fe6ba added Experiments, 9 → 10 when task 019fea0d added
      # Pipeline, and back 10 → 9 when task 019fed1e removed Pipeline again
      # (it moved to an admin-only cog in the Tasks header), 10 → 9 when
      # task 01a1557a-7a71 stage 4 retired Activity, and 9 -> 10 when task
      # 01a1557a-807f stage 2 added the More-sheet-only Changelog, and 10 -> 11
      # when task 01a1557a-b5f9 stage 3 added the More-sheet-only Canvases,
      # and 11 -> 12 when task 01a1557a-eab7 stage 2 added Voice, and 13 -> 12
      # when task 01a2522a stage 1 removed Canvases again, and 12 -> 11 when
      # its stage 2 moved Experiments into Settings > Admin.
      # Any future destination addition should bump the matching guard below.
      list = destinations(root_user: false)
      assert length(list) == 11
      refute Enum.any?(list, &(&1.key == :admin))
      # Prompts is also root_only?: true as of 2026-05-20 (admin-only access
      # at the route level; previously rendered for members but redirected
      # on click — bug fixed by filtering root_only? in all clusters).
      refute Enum.any?(list, &(&1.key == :prompts))
      # Files (ADR-0042 stage 5) is visible to every authenticated user.
      assert Enum.any?(list, &(&1.key == :files))
    end

    test "returns all 13 destinations for an Acme user (Admin + Prompts included)" do
      # 13 -> 14 when task 01a1557a-eab7 stage 2 added Voice; 15 -> 14 when
      # task 01a2522a stage 1 removed Canvases; 14 -> 13 when its stage 2
      # moved Experiments into Settings > Admin.
      list = destinations(root_user: true)
      assert length(list) == 13
      assert Enum.any?(list, &(&1.key == :admin))
      assert Enum.any?(list, &(&1.key == :prompts))
      assert Enum.any?(list, &(&1.key == :files))
    end

    test "Canvases is not a destination (task 01a2522a stage 1)" do
      for root_user <- [false, true] do
        list = destinations(root_user: root_user)
        refute Enum.any?(list, &(&1.key == :canvases))
        refute Enum.any?(list, &(&1.label == "Canvases"))
        refute Enum.any?(list, &(&1.path == "/files?tab=browse&type=canvas"))
      end

      refute :canvases in more_sheet_order()
      # Games has no destination while no game_stream kind is registered.
      refute Enum.any?(destinations(root_user: true), &(&1.key == :games))
    end

    test "the matcher: Files on every /files URL, the canvases filter included" do
      list = destinations(root_user: true)

      assert active_destination_key(list, "/files?tab=browse&type=canvas") == :files
      assert active_destination_key(list, "/files?tab=browse") == :files
      assert active_destination_key(list, "/files") == :files
      assert active_destination_key(list, "/files/abc") == :files
      assert active_destination_key(list, "/filesystem") == nil
    end

    test "Experiments is no destination; its address belongs to the Settings row" do
      # Task 01a2522a stage 2: Experiments moved into Settings > Admin. The
      # reachability guard of task 019fe6ba (a member who may read the page
      # must have a way in) now lives in settings_live_test.exs: `a member
      # who may read experiments finds the row in Settings`.
      for opts <- [[root_user: false], [root_user: true]] do
        refute Enum.any?(destinations(opts), &(&1.key == :experiments))
        refute Enum.any?(destinations(opts), &(&1.path == "/control/experiments"))
      end

      assert "/control/experiments" in settings_paths()
      rows = more_sheet_rows(nil, true)
      # Positive control: Agents' /control is a row and wins its own page.
      assert more_sheet_current_key(rows, "/control") == :agents
      assert more_sheet_current_key(rows, "/control/some-agent") == :agents
      assert more_sheet_current_key(rows, "/control/experiments") == :settings
      assert more_sheet_current_key(rows, "/control/experiments/some-slug") == :settings
      assert more_sheet_current_key(rows, "/control/usage") == :settings
    end

    test "child_keys/1: Skills is a child only directly after Agents" do
      rows = fn keys -> Enum.map(keys, &%{key: &1}) end

      assert child_keys(rows.([:files, :agents, :skills, :changelog])) == [:skills]
      # Not directly after Agents: an ordinary row.
      assert child_keys(rows.([:agents, :files, :skills])) == []
      assert child_keys(rows.([:skills, :agents])) == []
      # No Agents row at all.
      assert child_keys(rows.([:files, :skills, :changelog])) == []
      assert child_keys(rows.([:skills])) == []
      assert child_keys([]) == []
      # The real list, for an actor who sees everything: Skills follows Agents.
      assert child_keys(more_sheet_rows(nil, true)) == [:skills]
    end

    test "the rail offers no Pipeline destination at all" do
      # Task 019fed1e REVERSES task 019fea0d's entry: pipeline is a Tasks
      # concern reached from the admin-only cog in the Tasks header, not a
      # shell destination, and its route moved to `/admin/pipeline`.
      #
      # NOTE THE LIST. This asserts against the UNFILTERED
      # `destinations(root_user: true)`. Against the member list a
      # re-added entry marked `root_only?: true` is filtered out, so the
      # refute would pass while the tile was back in the rail for admins —
      # the filtered list hides exactly the state under test.
      list = destinations(root_user: true)

      assert list != [], "no destinations at all — this guard would be vacuous"
      refute Enum.any?(list, &(&1.key == :pipeline))
      refute Enum.any?(list, &String.contains?(&1.path, "/control/pipeline"))
    end

    test "every /control destination in the rail is member-visible" do
      # The class-level guard rather than one test per page. Both /control
      # surfaces shipped unreachable, one after the other, because "route
      # added" was treated as "shipped". This fails if a future /control tile
      # is added as root_only? while its route stays in :authenticated.
      #
      # NOTE the list this iterates. Written first against
      # `destinations(root_user: false)`, this test was VACUOUS: setting a
      # /control entry to root_only?: true filters it OUT of that list, so the
      # loop never saw it and the refute never fired — the guard could not
      # fail for the exact regression it exists to catch. Proven by mutation:
      # flipping :pipeline to root_only?: true left this test green.
      # It must iterate the UNFILTERED list, where a hidden entry is still
      # present and can be inspected.
      control_dests =
        destinations(root_user: true)
        |> Enum.filter(&String.starts_with?(&1.path, "/control"))

      assert control_dests != [], "no /control destinations found — this guard would be vacuous"

      for dest <- control_dests do
        refute dest.root_only?,
               "#{dest.key} points at #{dest.path} but is hidden from non-Acme members"
      end
    end

    test "every entry has the required keys" do
      for dest <- destinations(root_user: true) do
        assert is_atom(dest.key)
        assert is_binary(dest.label)
        assert is_binary(dest.path)
        assert is_binary(dest.hero_icon)
        assert String.starts_with?(dest.hero_icon, "hero-")
        assert dest.cluster in [:live, :working, :admin, :sheet]
        assert is_boolean(dest.root_only?)
      end
    end

    test "root_only? entries are Prompts and Admin, in canonical order" do
      # Ordered assertion: if anyone adds another root_only? entry without
      # updating this list, the test fails immediately. Canonical order is
      # the position in canonical_destinations/0 (Prompts is in the working
      # cluster between Context+Memory and Meetings; Admin is the last entry
      # in the admin cluster).
      acme_only = destinations(root_user: true) |> Enum.filter(& &1.root_only?)
      assert Enum.map(acme_only, & &1.key) == [:prompts, :admin]
    end

    test "cluster assignment" do
      # Live = Chat / Tasks / Inbox (Activity retired, task 01a1557a-7a71 stage 4)
      # Working = Skills / Context / Prompts / Meetings (Memory tabs under Context per Robin 2026-05-18)
      # Admin = Admin
      by_key =
        destinations(root_user: true)
        |> Enum.into(%{}, fn dest -> {dest.key, dest.cluster} end)

      assert by_key[:chat] == :live
      assert by_key[:tasks] == :live
      assert by_key[:inbox] == :live
      refute Map.has_key?(by_key, :activity)

      assert by_key[:skills] == :working
      assert by_key[:context] == :working
      assert by_key[:prompts] == :working
      assert by_key[:meetings] == :working
      assert by_key[:calendar] == :working

      refute Map.has_key?(by_key, :memory)

      assert by_key[:admin] == :admin
    end
  end

  describe "bottom_rail/1 mobile wrapper" do
    test "renders the bottom-nav wrapper with lg:hidden" do
      html = render_bottom_rail(%{})
      assert html =~ "bottom-nav"
      assert html =~ "lg:hidden"
      assert html =~ ~s(data-bottom-rail)
    end

    test "carries role=navigation and aria-label on the mobile wrapper" do
      html = render_bottom_rail(%{})
      assert html =~ ~s(role="navigation")
      assert html =~ ~s(aria-label="Main navigation")
    end

    # Task 01a18d9f stage 5 (the product lead, 2026-10-30): at most four link tabs on the
    # phone. Task 01a2522a stage 3: with nothing saved they are the default's
    # first four, Chat, Calendar, Inbox, Tasks, and the desktop sidebar's top
    # group is the same four.
    test "mobile_tab_keys/0 is the default's first four: Chat, Calendar, Inbox, Tasks" do
      assert mobile_tab_keys() == [:chat, :calendar, :inbox, :tasks]
      assert mobile_tab_keys() == Platform.Navigation.default_four()
      assert desktop_rail_keys() == mobile_tab_keys()
    end

    test "renders exactly four link tabs plus More, in order: Chat, Calendar, Inbox, Tasks, More" do
      html = render_bottom_rail(%{})
      assert bar_keys(html) == ["chat", "calendar", "inbox", "tasks", "more"]
      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query("[data-bottom-rail] a.bottom-nav-tab") |> Enum.count() == 4

      assert doc |> LazyHTML.query("[data-bottom-rail] button.bottom-nav-tab") |> Enum.count() ==
               1
    end

    test "Voice and Activity are not in the bar" do
      doc = LazyHTML.from_fragment(render_bottom_rail(%{}))

      for key <- ["voice", "activity"] do
        assert doc
               |> LazyHTML.query(~s([data-bottom-rail] [data-destination="#{key}"]))
               |> Enum.count() == 0
      end
    end

    test "More tab is a button firing phx-click=open_more_sheet, a dialog trigger" do
      html = render_bottom_rail(%{})
      assert html =~ ~s(phx-click="open_more_sheet")
      [more] = more_button(html)
      assert LazyHTML.attribute(more, "aria-label") == ["More"]
      assert LazyHTML.attribute(more, "aria-haspopup") == ["dialog"]
      assert LazyHTML.attribute(more, "aria-expanded") == ["false"]
    end

    test "tab count is invariant to root_user (Admin lives in More sheet)" do
      acme = render_bottom_rail(%{root_user: true})
      non_acme = render_bottom_rail(%{root_user: false})

      assert count_data_destination_matches(acme) == 5
      assert count_data_destination_matches(non_acme) == 5
    end
  end

  describe "bottom_rail/1 icons" do
    test "inactive tabs render the outline icon, the active tab the -solid one" do
      html = render_bottom_rail(%{current_path: "/calendar"})

      assert icon_for(html, "calendar") == "hero-calendar-solid"
      assert icon_for(html, "chat") == "hero-chat-bubble-oval-left-ellipsis"
      assert icon_for(html, "inbox") == "hero-inbox"
      assert icon_for(html, "more") == "hero-ellipsis-horizontal"
    end

    test "More's icon goes solid when More is active" do
      html = render_bottom_rail(%{more_open: true})
      assert icon_for(html, "more") == "hero-ellipsis-horizontal-solid"
      assert icon_for(html, "chat") == "hero-chat-bubble-oval-left-ellipsis"
    end

    test "the shared destinations' hero_icon is untouched (the More sheet keeps it)" do
      by_key = Map.new(destinations(root_user: true), &{&1.key, &1.hero_icon})
      assert by_key[:chat] == "hero-chat-bubble-left-right"
      assert by_key[:tasks] == "hero-rectangle-stack"
      assert by_key[:meetings] == "hero-video-camera"
    end
  end

  describe "bottom_rail/1 active state" do
    test "applies .bottom-nav-tab--active only to the tile whose path matches current_path" do
      html = render_bottom_rail(%{current_path: "/inbox"})
      assert active_keys(html) == ["inbox"]
    end

    test "/calendar and its subpages light Calendar" do
      for path <- ["/calendar", "/calendar/booking", "/calendar/settings"] do
        assert active_keys(render_bottom_rail(%{current_path: path})) == ["calendar"], path
      end
    end

    test "/tasks lights its own tab; /voice, a More row, lights More" do
      for path <- ["/tasks", "/tasks/123"] do
        assert active_keys(render_bottom_rail(%{current_path: path})) == ["tasks"], path
      end

      assert active_keys(render_bottom_rail(%{current_path: "/voice"})) == ["more"]
    end

    test "active mobile tile carries aria-current=page" do
      html = render_bottom_rail(%{current_path: "/calendar"})
      assert active_keys(html) == ["calendar"]

      assert html =~ ~r/data-destination="calendar"[^>]*aria-current="page"/s or
               html =~ ~r/aria-current="page"[^>]*data-destination="calendar"/s
    end

    # Task 01a1b8a5 stage 4: Meetings is retired and a call is a Calendar
    # event, so a call room (and the old listing path) light Calendar.
    test "a call room lights Calendar; no Meetings tab exists" do
      for path <- ["/meetings/standup-abc", "/meetings", "/meetings?view=archive"] do
        html = render_bottom_rail(%{current_path: path})
        assert active_keys(html) == ["calendar"], path
        refute html =~ ~s(data-destination="meetings")
      end

      assert active_keys(render_bottom_rail(%{current_path: "/meetingsx"})) == []
    end

    test "every mobile tab carries an aria-label" do
      html = render_bottom_rail(%{})

      for label <- ["Chat", "Calendar", "Inbox", "More"] do
        assert html =~ ~s(aria-label="#{label}"),
               "expected aria-label=#{inspect(label)} on mobile bottom-rail"
      end
    end

    test "a nested chat route (/chat/:slug) lights the Chat tab" do
      # On mobile this is the user's only 'where am I' cue inside a conversation.
      html = render_bottom_rail(%{current_path: "/chat/some-space"})
      assert active_keys(html) == ["chat"]
    end

    test "more_open lights More, and only More, with aria-expanded=true" do
      html = render_bottom_rail(%{current_path: "/chat", more_open: true})
      assert active_keys(html) == ["more"]
      [more] = more_button(html)
      assert LazyHTML.attribute(more, "aria-expanded") == ["true"]
      refute html =~ ~s(aria-current="page")
    end

    test "a More-sheet page (/skills) lights More" do
      html = render_bottom_rail(%{current_path: "/skills"})
      assert active_keys(html) == ["more"]
    end

    test "/changelog, a sheet-only row, lights More" do
      assert active_keys(render_bottom_rail(%{current_path: "/changelog"})) == ["more"]
    end

    test "/settings and the pages it carries light More" do
      for path <- ["/settings", "/control/usage", "/admin", "/admin/prompts", "/access"] do
        assert active_keys(render_bottom_rail(%{current_path: path, root_user: true})) == ["more"],
               path
      end
    end

    test "More sends close_more_sheet while the sheet is open, open_more_sheet otherwise" do
      for {open?, event} <- [{true, "close_more_sheet"}, {false, "open_more_sheet"}] do
        [more] = more_button(render_bottom_rail(%{more_open: open?}))
        assert LazyHTML.attribute(more, "phx-click") == [event]
      end
    end

    test "/tasks/pipeline, linked from the Settings Admin sheet, stays under Tasks" do
      assert active_keys(render_bottom_rail(%{current_path: "/tasks/pipeline", root_user: true})) ==
               ["tasks"]
    end

    # Task 01a1fc7f stage 2: /more is the More tab's page (the open iPhone
    # Duo), so More is selected there, on the web tab and the native bridge.
    test "/more lights More, and only More, and the native bridge says more" do
      html = render_bottom_rail(%{current_path: "/more"})
      assert active_keys(html) == ["more"]

      [bridge] =
        html |> LazyHTML.from_fragment() |> LazyHTML.query("#native-tab-bridge") |> Enum.to_list()

      assert LazyHTML.attribute(bridge, "data-active-key") == ["more"]
      assert active_keys(render_bottom_rail(%{current_path: "/morex"})) == []
    end

    test "/more leaves the Inbox badge on the Inbox tab" do
      doc =
        LazyHTML.from_fragment(
          render_bottom_rail(%{current_path: "/more", inbox_unread_count: 3})
        )

      badge =
        LazyHTML.query(
          doc,
          ~s([data-bottom-rail] a[data-destination="inbox"] [data-role="inbox-badge"])
        )

      assert badge |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) == ["3"]
      assert doc |> LazyHTML.query(~s([data-role="inbox-badge"])) |> Enum.count() == 1
    end

    test "a path nothing lists lights nothing" do
      assert active_keys(render_bottom_rail(%{current_path: "/nowhere"})) == []
    end

    test "the More button never carries aria-current (it is a sheet trigger, not a route)" do
      html = render_bottom_rail(%{current_path: "/skills", more_open: true})
      refute html =~ ~r/data-destination="more"[^>]*aria-current/s
    end
  end

  # Task 01a1b673 stage 2, design canvas 01a1b674: a count badge on the
  # Inbox tab's icon, 1-9 then 9+, and nothing at 0. No bare dot anywhere.
  describe "bottom_rail/1 Inbox count badge" do
    for {count, label} <- [{1, "1"}, {7, "7"}, {9, "9"}, {10, "9+"}, {12, "9+"}] do
      test "#{count} unread shows #{label} on the Inbox icon and names the tab" do
        html = render_bottom_rail(%{inbox_unread_count: unquote(count)})
        doc = LazyHTML.from_fragment(html)

        badge =
          LazyHTML.query(
            doc,
            ~s([data-bottom-rail] a[data-destination="inbox"] .icon-badge-anchor [data-role="inbox-badge"])
          )

        assert badge |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim())) == [unquote(label)]
        assert LazyHTML.attribute(badge, "class") == ["inbox-badge"]
        assert LazyHTML.attribute(badge, "aria-hidden") == ["true"]
        # Exactly one badge in the bar, and only on Inbox.
        assert doc |> LazyHTML.query(~s([data-role="inbox-badge"])) |> Enum.count() == 1

        inbox = LazyHTML.query(doc, ~s([data-bottom-rail] a[data-destination="inbox"]))
        assert LazyHTML.attribute(inbox, "aria-label") == ["Inbox, #{unquote(count)} need you"]
        [more] = more_button(html)
        assert LazyHTML.attribute(more, "aria-label") == ["More"]
        refute html =~ "inbox-unread-dot"
        refute html =~ "bottom-nav-dot"
      end
    end

    test "absent from the DOM at 0 (no dot, no 0), and the tab is plain Inbox" do
      html = render_bottom_rail(%{inbox_unread_count: 0})
      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query(~s([data-role="inbox-badge"])) |> Enum.count() == 0
      refute html =~ "inbox-unread-dot"
      refute html =~ "bottom-nav-dot"

      inbox = LazyHTML.query(doc, ~s([data-bottom-rail] a[data-destination="inbox"]))
      assert Enum.count(inbox) == 1
      assert LazyHTML.attribute(inbox, "aria-label") == ["Inbox"]
      # Positive control: the anchor is there, only the badge is not.
      assert doc
             |> LazyHTML.query(~s(a[data-destination="inbox"] .icon-badge-anchor))
             |> Enum.count() == 1
    end

    test "the phone tab and the desktop row render the same badge node" do
      shape = fn html ->
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(.icon-badge-anchor > [data-role="inbox-badge"]))
        |> Enum.map(fn n ->
          {LazyHTML.tag(n), LazyHTML.attribute(n, "class"), LazyHTML.attribute(n, "aria-hidden"),
           n |> LazyHTML.text() |> String.trim()}
        end)
      end

      phone = shape.(render_bottom_rail(%{inbox_unread_count: 12}))

      assigns = %{}

      desktop =
        shape.(
          rendered_to_string(~H"""
          <PlatformWeb.Components.Sidebar.sidebar current_path="/chat" inbox_unread_count={12} />
          """)
        )

      assert phone == [{["span"], ["inbox-badge"], ["true"], "9+"}]
      assert desktop == phone
    end
  end

  defp bar_keys(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-bottom-rail] [data-destination]")
    |> LazyHTML.attribute("data-destination")
  end

  defp active_keys(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-bottom-rail] .bottom-nav-tab--active")
    |> LazyHTML.attribute("data-destination")
  end

  defp more_button(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s([data-bottom-rail] button[data-destination="more"]))
    |> Enum.to_list()
  end

  defp icon_for(html, key) do
    [class] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-bottom-rail] [data-destination="#{key}"] .bottom-nav-icon))
      |> LazyHTML.attribute("class")

    class |> String.split() |> Enum.find(&String.starts_with?(&1, "hero-"))
  end

  defp count_data_destination_matches(html) do
    Regex.scan(~r/data-destination="[^"]+"/, html) |> length()
  end

  # Badge labels. The desktop sidebar (PlatformWeb.Components.Sidebar) and
  # ShellLive's AppBadge read these; the rendered badges are pinned in
  # sidebar_test.exs.
  describe "badge labels" do
    # Task 01a1b673 stage 2 (canvas 01a1b674): 1-9, then 9+. One cap, the
    # count is filtered upstream (`Inbox.reachable_unread_count/1`, task
    # 01a00066 stage 4), so a second cap for any viewer would detonate here.
    test "badge_text/1 is 1-9 then 9+, nil at 0 or below, with NO second cap" do
      assert badge_text(0) == nil
      assert badge_text(-3) == nil
      assert badge_text(nil) == nil
      assert badge_text(1) == "1"
      assert badge_text(7) == "7"
      assert badge_text(9) == "9"
      assert badge_text(10) == "9+"
      assert badge_text(12) == "9+"
      assert badge_text(100) == "9+"
      assert badge_text(10_000) == "9+"

      # Exactly one threshold in 1..250: the value stops changing after 9.
      distinct = 1..250 |> Enum.map(&badge_text/1) |> Enum.uniq()
      assert distinct == Enum.map(1..9, &Integer.to_string/1) ++ ["9+"]
    end

    test "inbox_aria_label/2 names the real count, and is the plain label at 0" do
      assert inbox_aria_label("Inbox", 0) == "Inbox"
      assert inbox_aria_label("Inbox", nil) == "Inbox"
      assert inbox_aria_label("Inbox", 1) == "Inbox, 1 need you"
      assert inbox_aria_label("Inbox", 12) == "Inbox, 12 need you"
    end

    test "chat_badge_text/1 caps at 99+ and has NO second cap below it" do
      assert chat_badge_text(0) == nil
      assert chat_badge_text(-1) == nil
      assert chat_badge_text(1) == "1"

      # The old cap's boundary. 9 is an ordinary number now.
      assert chat_badge_text(8) == "8"
      assert chat_badge_text(9) == "9"

      # Mid-range, which is what proves there is no second cap between 9 and 99.
      assert chat_badge_text(40) == "40"

      assert chat_badge_text(99) == "99"
      assert chat_badge_text(100) == "99+"
      assert chat_badge_text(1_000) == "99+"

      # Exactly 100 distinct labels in 1..250: "1".."99" and then "99+".
      distinct = 1..250 |> Enum.map(&chat_badge_text/1) |> Enum.uniq()
      assert Enum.count(distinct) == 100
      assert List.last(distinct) == "99+"
    end

    # The two caps differ since task 01a1b673 (Inbox 9+, Chat 99+). This
    # holds them apart: `badge_text/1` also feeds ShellLive's `AppBadge`
    # document-title label, so neither may move with the other.
    test "badge_text/1 and chat_badge_text/1 keep separate caps" do
      assert badge_text(40) == "9+"
      assert chat_badge_text(40) == "40"
      assert badge_text(150) == "9+"
      assert chat_badge_text(150) == "99+"
    end
  end
end

defmodule PlatformWeb.Components.IconRailMailFlagTest do
  @moduledoc """
  The Email destination is gated by `Platform.Mail.Config.enabled?/0` (task
  01a0cf21-29ba-7001-8690-3c59d6cb17c6 stage 4): flag off, no Email tile
  anywhere the list reaches (the desktop sidebar's More group, the bar); flag
  on, one Email row.

  A separate module because it flips `:mail_enabled` in application env,
  which the async `IconRailTest` above must never observe.
  """
  use ExUnit.Case, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import PlatformWeb.Components.IconRail

  defp with_mail(enabled) do
    previous = Application.fetch_env(:platform, :mail_enabled)
    Application.put_env(:platform, :mail_enabled, enabled)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:platform, :mail_enabled, value)
        :error -> Application.delete_env(:platform, :mail_enabled)
      end
    end)
  end

  defp render_rail(root_user) do
    assigns = %{root_user: root_user}

    rendered_to_string(~H"""
    <PlatformWeb.Components.Sidebar.sidebar current_path="/chat" root_user={@root_user} />
    <.bottom_rail current_path="/chat" />
    """)
  end

  test "flag off: no Email destination in the list or the rendered rails" do
    with_mail(false)

    for acme? <- [false, true] do
      refute Enum.any?(destinations(root_user: acme?), &(&1.key == :email))
      html = render_rail(acme?)
      # Positive control: the rail rendered its other Working tiles.
      assert html =~ ~s(data-destination="calendar")
      refute html =~ ~s(data-destination="email")
      refute html =~ ~s(href="/email")
    end
  end

  test "flag on: exactly one Email destination, in Working, for members and Acme users" do
    with_mail(true)

    for acme? <- [false, true] do
      assert [email] = Enum.filter(destinations(root_user: acme?), &(&1.key == :email))
      assert email.cluster == :working
      assert email.path == "/email"
      assert email.hero_icon == "hero-envelope"
      refute email.root_only?

      html = render_rail(acme?)
      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query(~s([data-destination="email"])) |> Enum.count() == 1
    end
  end

  test "enabled?/1 treats an entry without a predicate as on" do
    assert enabled?(%{key: :chat})
    assert enabled?(%{key: :x, enabled?: fn -> true end})
    refute enabled?(%{key: :x, enabled?: fn -> false end})
  end
end

defmodule PlatformWeb.Components.IconRailExtensionMoreTest.SocialStub do
  @moduledoc false
  # Stands in for the Social module's extension, which the platform suite does
  # not load: one rail item at Social's real path.
  # No canvas kinds: the More sheet's Games row asks the kind registry
  # (`Browser.games_enabled?/0`), which reads every extension's kinds.
  def canvas_kinds, do: []

  def rail_items,
    do: [
      %{
        key: :social,
        label: "Social",
        path: "/m/social",
        hero_icon: "hero-megaphone",
        cluster: :working,
        root_only?: false
      }
    ]
end

defmodule PlatformWeb.Components.IconRailExtensionMoreTest do
  @moduledoc """
  An extension's page is a More-sheet row, so the bar lights More on it
  (task 01a1557a-807f stage 2). async: false — swaps `:extensions`.
  """
  use ExUnit.Case, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import PlatformWeb.Components.IconRail

  test "/m/social lights More once Social's rail item is installed" do
    assigns = %{}

    render = fn ->
      rendered_to_string(~H"""
      <.bottom_rail current_path="/m/social" root_user={false} />
      """)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-bottom-rail] .bottom-nav-tab--active")
      |> LazyHTML.attribute("data-destination")
    end

    Platform.FixtureExtension.register([])
    # Control: with no extension, nothing lists /m/social.
    assert render.() == []

    Platform.FixtureExtension.register([__MODULE__.SocialStub])
    assert render.() == ["more"]
  end
end
