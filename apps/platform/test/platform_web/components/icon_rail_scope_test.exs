defmodule PlatformWeb.Components.IconRailScopeTest do
  @moduledoc """
  Task 01a1386d-fb6e stage 1: the shell rail (desktop sidebar, which
  replaced the icon rail in Burrow redesign 22, mobile bottom rail, More
  sheet) rendered from the permission registry and
  filtered by the actor's `%Platform.Access.Scope{}` through
  `Platform.Access.module_access?/3`.

    * For every internal actor class with no grants, the Scope path renders
      exactly the tiles the legacy `root_user` path renders, on all three
      surfaces.
    * A guest with no grants sees exactly `[:chat]` on all three; an
      internal member on the same render sees Tasks, Files and Org Memory
      (positive control).
    * A guest holding a `tasks.read` grant still sees no Tasks tile, because
      `:tasks` is not `guest_admissible` yet (task stage 3 flips it).
    * An extension rail item is shown only when the scope holds its
      declared permission.
    * A guest mount of `/chat` renders no Tasks, Files or Admin tile.
    * Every `:shell` live_session runs `{PlatformWeb.LiveAuth, :default}`, so
      the rail never renders without a Scope.
    * A MODULE LOCK (task 01a14721 stage 3) drops the locked modules' tiles
      from all three surfaces; an unlocked twin's tiles are unchanged.

  The actor classes mirror `Platform.Access.EquivalenceTest`'s rows (its
  fixtures are private to that file, so they are rebuilt here the same way).
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import Platform.TenancyFixtures

  alias Platform.Access
  alias Platform.Access.{Grant, Grants, Scope}
  alias Platform.Accounts
  alias Platform.ExternalUserFixtures, as: World
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.Components.{IconRail, MoreSheet, Sidebar}

  @router PlatformWeb.Router

  setup do
    w = World.external_world()
    root = acme_org_id()
    org_a = w.org_a.id
    org_b = w.org_b.id

    internal = [
      root_admin: human!(fn u -> member!(u, root, "admin") end),
      root_member: human!(fn u -> member!(u, root, "member") end),
      sub_admin: human!(fn u -> member!(u, org_a, "admin") end),
      sub_member: w.int,
      zero_membership: human!(fn _u -> :ok end)
    ]

    guests = [
      ext_member: w.ext,
      ext_admin: human!(fn u -> external!(u, org_a, "admin") end),
      ext_root_admin: human!(fn u -> external!(u, root, "admin") end),
      mixed:
        human!(fn u ->
          external!(u, org_a, "member")
          member!(u, org_b, "member")
        end)
    ]

    {:ok, project} =
      Tasks.create_project(%{
        name: "Rail scope #{System.unique_integer([:positive])}",
        repo_url: "git@github.com:test/rail-scope.git",
        org_id: org_a
      })

    %{w: w, internal: internal, guests: guests, project: project}
  end

  # ── Internal classes: Scope path == legacy path ─────────────────────────

  describe "internal actor classes with no grants" do
    test "Agents appears on desktop and the mobile More sheet for a member, never a guest", ctx do
      member = scope_of(ctx.internal[:root_member])
      guest = scope_of(ctx.guests[:ext_member])

      assert :agents in desktop_keys(%{access_scope: member})
      assert :agents in more_sheet_keys(%{access_scope: member})
      refute :agents in mobile_keys(%{access_scope: member})

      refute :agents in desktop_keys(%{access_scope: guest})
      refute :agents in more_sheet_keys(%{access_scope: guest})
    end

    test "the Scope path's keys equal the legacy root_user path's keys on every surface", ctx do
      # `root_user` is bound inside the block, not as a comprehension
      # filter: a `root_user = false` filter would drop every non-root row.
      diffs =
        Enum.flat_map(ctx.internal, fn {row, user} ->
          user = Accounts.get_user(user.id)
          scope = Scope.for_user(user)
          root_user = Tenancy.root_admin_preloaded?(user)
          legacy = %{root_user: root_user}
          via = %{root_user: root_user, access_scope: scope}

          for {surface, legacy_keys, scope_keys} <- [
                {:destinations, legacy_destination_keys(root_user),
                 scope_destination_keys(scope)},
                {:desktop, desktop_keys(legacy), desktop_keys(via)},
                {:mobile, mobile_keys(legacy), mobile_keys(via)},
                {:more_sheet, more_sheet_keys(legacy), more_sheet_keys(via)}
              ],
              legacy_keys != scope_keys,
              do: {row, surface, legacy: legacy_keys, scope: scope_keys}
        end)

      # Positive control: the comparison covered every row, root and not.
      assert length(ctx.internal) == 5
      assert Tenancy.root_admin_preloaded?(Accounts.get_user(ctx.internal[:root_admin].id))

      assert diffs == []
    end

    test "Admin and Prompts are Settings pages on every surface, for a root admin too", ctx do
      root = scope_of(ctx.internal[:root_admin])
      sub = scope_of(ctx.internal[:sub_admin])

      # Positive control: the Scope admits both for the root admin, so their
      # absence below is placement, not filtering.
      assert :admin in scope_destination_keys(root)
      assert :prompts in scope_destination_keys(root)

      # Admin left the More sheet for /settings (task 01a1557a-807f stage 2),
      # and the desktop sidebar lists exactly the sheet's rows (Burrow
      # redesign 22 stage 1), so neither is a sidebar row either.
      refute :admin in desktop_keys(%{access_scope: root})
      refute :prompts in desktop_keys(%{access_scope: root})
      refute :admin in more_sheet_keys(%{access_scope: root})

      refute :admin in desktop_keys(%{access_scope: sub})
      refute :prompts in desktop_keys(%{access_scope: sub})
      refute :admin in more_sheet_keys(%{access_scope: sub})
    end

    # The zero-membership user carries `files.read` through a `membership_org`
    # rule that resolves to no org. The rail rule is "carries", as member 2's
    # equivalence test pins; a "resolves non-empty" reading would drop Files
    # here and change an internal user's rail.
    test "zero-membership keeps Files although its files.read set is empty", ctx do
      scope = scope_of(ctx.internal[:zero_membership])

      assert Access.permitted_ids(scope, "files.read") == []
      assert Access.holds_anywhere?(scope, "files.read")
      assert :files in desktop_keys(%{access_scope: scope})
    end
  end

  # ── Guests ──────────────────────────────────────────────────────────────

  describe "guests" do
    test "a guest with no grants sees exactly [:chat] on all three surfaces", ctx do
      # Positive control on the same render: the internal member sees the
      # working modules.
      member = scope_of(ctx.internal[:sub_member])
      assert Enum.all?([:tasks, :files, :context], &(&1 in desktop_keys(%{access_scope: member})))
      # Tasks is one of the member's four tabs (task 01a2522a stage 3).
      assert :tasks in mobile_keys(%{access_scope: member})
      assert Enum.all?([:files, :context], &(&1 in more_sheet_keys(%{access_scope: member})))

      diffs =
        for {row, user} <- ctx.guests,
            scope = scope_of(user),
            {surface, keys} <- [
              {:destinations, scope_destination_keys(scope)},
              {:desktop, desktop_keys(%{access_scope: scope, root_user: true})},
              {:mobile, mobile_keys(%{access_scope: scope, root_user: true})}
            ],
            keys != [:chat],
            do: {row, surface, keys}

      assert diffs == []

      # The More sheet lists no Chat row (Chat is a bar tab), so a guest's
      # sheet has no module row at all; the member's has some (control). The
      # sheet carries no headings since task 01a1557a-807f stage 2.
      for {row, user} <- ctx.guests do
        assert more_sheet_keys(%{access_scope: scope_of(user), root_user: true}) == [],
               "#{row} sees More-sheet tiles"

        refute more_sheet_html(%{access_scope: scope_of(user), root_user: true}) =~
                 "more-sheet-section-label"
      end

      assert more_sheet_keys(%{access_scope: member}) != []

      # Desktop: no "More" label over an empty group for a guest; the
      # member's sidebar carries it (control).
      assert desktop_html(%{access_scope: member}) =~ ~s(data-role="sidebar-more-label")

      for {row, user} <- ctx.guests do
        refute desktop_html(%{access_scope: scope_of(user)}) =~ "sidebar-more-label",
               "#{row}'s sidebar renders an empty More label"
      end
    end

    test "a guest without meetings.join gets no Meetings tab in the bar", ctx do
      # Control: a member's bar carries Calendar; nobody's carries Meetings
      # since task 01a1b8a5 stage 4 retired it.
      member = scope_of(ctx.internal[:sub_member])
      assert Access.module_access?(member, :meetings)
      assert mobile_keys(%{access_scope: member}) == [:chat, :calendar, :inbox, :tasks]

      for {row, user} <- ctx.guests do
        scope = scope_of(user)
        refute Access.module_access?(scope, :meetings), "#{row} holds meetings.join"
        refute :meetings in mobile_keys(%{access_scope: scope}), "#{row} sees a Meetings tab"
        refute :voice in mobile_keys(%{access_scope: scope}), "#{row} sees a Voice tab"
      end
    end

    test "a guest holding tasks.read on a project still sees no Tasks tile", ctx do
      guest = ctx.w.ext

      {:ok, _} =
        Grants.grant(%{principal: guest, permission: "tasks.read", resource: ctx.project})

      scope = scope_of(guest)

      # The grant is on the Scope and counts as holding tasks.read anywhere
      # (positive control) ...
      assert Access.holds_anywhere?(scope, "tasks.read")
      # ... but `:tasks` is not guest-admissible in this stage.
      refute Access.module_access?(scope, :tasks)
      refute :tasks in desktop_keys(%{access_scope: scope})
      refute :tasks in more_sheet_keys(%{access_scope: scope})
      refute :tasks in scope_destination_keys(scope)
    end
  end

  # ── module_access?/3 edges ──────────────────────────────────────────────

  describe "module_access?/3" do
    test "fails closed for an unknown key and a nil scope", ctx do
      scope = scope_of(ctx.internal[:root_admin])

      assert Access.module_access?(scope, :chat)
      refute Access.module_access?(scope, :no_such_module)
      refute Access.module_access?(nil, :chat)
      refute Access.holds_anywhere?(nil, "chat.read")
    end

    test "an explicit permission overrides the entry's rail permission", ctx do
      member = scope_of(ctx.internal[:sub_member])

      assert Access.module_access?(member, :tasks)
      refute Access.module_access?(member, :tasks, "tasks.manage")
    end
  end

  # ── Extension rail items ────────────────────────────────────────────────

  describe "an extension rail item" do
    test "is shown only when the scope holds its declared permission" do
      Platform.FixtureExtension.register()

      holding = %Scope{actor: :someone, permissions: %{"fixture.use" => :all}}
      lacking = %Scope{actor: :someone, permissions: %{"chat.read" => :all}}

      # Positive control: the legacy path renders it for everyone.
      assert :fixture in legacy_destination_keys(false)

      assert :fixture in scope_destination_keys(holding)
      assert :fixture in desktop_keys(%{access_scope: holding})
      refute :fixture in scope_destination_keys(lacking)
      refute :fixture in desktop_keys(%{access_scope: lacking})
    end
  end

  # ── A guest's real /chat mount ──────────────────────────────────────────

  describe "a guest mount of /chat/<slug>" do
    test "renders the Chat tile and no Tasks, Files or Admin tile", ctx do
      # Positive control: an internal member's /chat renders those tiles.
      # `/chat/<slug>` of a channel both are in: the plug admits a guest to
      # its own org's channel on the app host, which mounts the `:shell`.
      path = "/chat/#{ctx.w.a.slug}"
      {:ok, _view, member_html} = live(World.login(build_conn(), ctx.w.int.id), path)
      member_tiles = rendered_tiles(member_html)
      assert Enum.all?(~w(tasks files), &(&1 in member_tiles))

      {:ok, _view, html} = live(World.login(build_conn(), ctx.w.ext.id), path)
      tiles = rendered_tiles(html)

      assert "chat" in tiles
      for key <- ~w(tasks files admin context prompts), do: refute(key in tiles)
    end
  end

  # ── Guard: the rail always has a Scope ──────────────────────────────────

  describe "every :shell live_session" do
    test "runs {PlatformWeb.LiveAuth, :default}, so the rail renders with a Scope" do
      sessions =
        for route <- Phoenix.Router.routes(@router),
            {_view, _action, _opts, %{name: name, extra: extra}} <-
              [route.metadata[:phoenix_live_view]],
            extra[:layout] == {PlatformWeb.Layouts, :shell},
            uniq: true,
            do: {name, Enum.map(extra[:on_mount] || [], &hook_id/1)}

      # Positive control: the enumeration finds the shell sessions.
      names = Enum.map(sessions, &elem(&1, 0))
      assert :authenticated in names
      assert :admin in names

      missing =
        for {name, hooks} <- sessions,
            {PlatformWeb.LiveAuth, :default} not in hooks,
            do: {name, hooks}

      assert missing == []
    end
  end

  # ── Module locks (task 01a14721 stage 3) ────────────────────────────────

  describe "a member locked out of every module but chat, tasks and meetings" do
    setup ctx do
      org = ctx.w.org_a.id
      locked = human!(fn u -> member!(u, org, "member") end)
      twin = human!(fn u -> member!(u, org, "member") end)
      %{org: org, locked: locked, twin: twin, before: surfaces(scope_of(locked))}
    end

    test "sees exactly Chat, Meetings and Tasks on the rail and no Admin in the More sheet",
         ctx do
      # Positive control: before the locks the same user sees the working
      # modules, exactly as the unlocked twin does.
      assert ctx.before == surfaces(scope_of(ctx.twin))
      assert Enum.all?([:files, :context, :inbox, :agents], &(&1 in ctx.before.destinations))

      lock_all_but!(ctx.locked, ctx.org, ~w(chat tasks meetings))
      locked = scope_of(ctx.locked)

      assert Enum.sort(scope_destination_keys(locked)) == [:chat, :meetings, :tasks, :voice]

      # Task 01a1b8a5 stage 4: Meetings is no navigation row even for a
      # viewer who holds it; the module itself stays open (`scope_destination_keys`).
      assert Enum.sort(desktop_keys(%{access_scope: locked})) == [:chat, :tasks, :voice]

      # Task 01a2522a stage 3: the bar is the first four of what the person
      # may see, in the default order. Calendar and Inbox are locked here, so
      # Voice moves up and nothing is left for the sheet: fewer tabs, no gap.
      assert mobile_keys(%{access_scope: locked}) == [:chat, :tasks, :voice]
      assert more_sheet_keys(%{access_scope: locked}) == []

      sheet = more_sheet_html(%{access_scope: locked})
      refute sheet =~ ">Admin</p>"
      refute desktop_html(%{access_scope: locked}) =~ ~s(data-destination="admin")

      # The unlocked twin is unchanged by the other user's locks.
      assert surfaces(scope_of(ctx.twin)) == ctx.before
    end

    # Since task 01a1b8a5 stage 4 Meetings is not a tab, so a meetings lock
    # leaves the bar exactly as it was: Calendar does not depend on calls.
    test "a meetings lock leaves four link tabs plus More (task 01a18d9f stage 5)", ctx do
      assert ctx.before.mobile == [:chat, :calendar, :inbox, :tasks]
      lock_all_but!(ctx.locked, ctx.org, Grant.lockable_modules() -- ["meetings"])
      locked = surfaces(scope_of(ctx.locked))

      assert locked.mobile == [:chat, :calendar, :inbox, :tasks]

      assigns = %{scope: scope_of(ctx.locked)}

      doc =
        ~H"""
        <IconRail.bottom_rail current_path="/chat" access_scope={@scope} />
        """
        |> rendered_to_string()
        |> LazyHTML.from_fragment()

      assert doc |> LazyHTML.query("[data-bottom-rail] a.bottom-nav-tab") |> Enum.count() == 4

      assert doc
             |> LazyHTML.query(~s([data-bottom-rail] button[data-destination="more"]))
             |> Enum.count() == 1
    end

    test "a single lock drops exactly that module's tile", ctx do
      lock_all_but!(ctx.locked, ctx.org, Grant.lockable_modules() -- ["files"])
      locked = surfaces(scope_of(ctx.locked))

      assert :files in ctx.before.destinations
      # Files is the only files-gated tile while no game_stream kind is
      # registered (the Canvases tile left with task 01a2522a stage 1).
      refute :canvases in ctx.before.destinations
      assert locked.destinations == ctx.before.destinations -- [:files]
      assert locked.more == ctx.before.more -- [:files]
      assert locked.mobile == ctx.before.mobile
    end
  end

  # Skills is a row like every other, with or without an Agents row before
  # it (the child drawing of task 01a2522a stage 2 was removed).
  describe "Skills and Agents" do
    setup ctx do
      org = ctx.w.org_a.id
      locked = human!(fn u -> member!(u, org, "member") end)
      %{org: org, locked: locked}
    end

    defp child_rows(html, selector) do
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector <> ~s([data-nav-child="true"]))
      |> LazyHTML.attribute("data-destination")
    end

    defp row_class(html, selector) do
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute("class")
      |> Enum.flat_map(&String.split/1)
    end

    test "Skills is an ordinary row, with and without Agents", ctx do
      # Before the lock this person sees both, Skills directly after Agents,
      # and Skills is drawn exactly as Agents is on both lists.
      before = scope_of(ctx.locked)
      assert :agents in desktop_keys(%{access_scope: before})

      for {html, selector} <- [
            {desktop_html(%{access_scope: before}), ".sidebar-row"},
            {more_sheet_html(%{access_scope: before}), ".more-sheet-row"}
          ] do
        keys = keys(html, selector <> "[data-destination]")
        assert Enum.take(Enum.drop_while(keys, &(&1 != :agents)), 2) == [:agents, :skills]
        assert child_rows(html, selector) == []

        assert row_class(html, selector <> ~s([data-destination="skills"])) ==
                 row_class(html, selector <> ~s([data-destination="agents"]))
      end

      lock_all_but!(ctx.locked, ctx.org, Grant.lockable_modules() -- ["agents"])
      locked = scope_of(ctx.locked)

      for {html, selector, child_class} <- [
            {desktop_html(%{access_scope: locked}), ".sidebar-row", "sidebar-row--child"},
            {more_sheet_html(%{access_scope: locked}), ".more-sheet-row", "more-sheet-row--child"}
          ] do
        keys = keys(html, selector <> "[data-destination]")
        refute :agents in keys
        # Nobody loses the way in: Skills is still a row.
        assert :skills in keys
        # And it is an ordinary one: no child mark, no child class.
        assert child_rows(html, selector) == []
        skills = selector <> ~s([data-destination="skills"])
        refute child_class in row_class(html, skills)
        assert row_class(html, skills) != []
      end

      # The sidebar's Skills icon is the full size again.
      icon =
        desktop_html(%{access_scope: locked})
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s(.sidebar-row[data-destination="skills"] .icon-badge-anchor > span))
        |> LazyHTML.attribute("class")
        |> Enum.flat_map(&String.split/1)

      assert "size-[18px]" in icon
      refute "size-[14px]" in icon
    end
  end

  defp lock_all_but!(user, org, keep) do
    for module <- Grant.lockable_modules() -- keep do
      {:ok, _} =
        Grants.deny(%{principal: {:user, user.id}, permission: module, resource: {:module, org}})
    end
  end

  defp surfaces(scope) do
    %{
      destinations: scope_destination_keys(scope),
      desktop: desktop_keys(%{access_scope: scope}),
      mobile: mobile_keys(%{access_scope: scope}),
      more: more_sheet_keys(%{access_scope: scope})
    }
  end

  # ── Helpers ─────────────────────────────────────────────────────────────

  defp hook_id(%{id: id}), do: id
  defp hook_id(other), do: other

  defp scope_of(user), do: user.id |> Accounts.get_user() |> Scope.for_user()

  defp legacy_destination_keys(root_user),
    do: [root_user: root_user] |> IconRail.destinations() |> Enum.map(& &1.key)

  defp scope_destination_keys(scope),
    do: [scope: scope] |> IconRail.destinations() |> Enum.map(& &1.key)

  defp desktop_keys(assigns),
    do:
      assigns
      |> desktop_html()
      |> keys("[data-sidebar] #sidebar-nav .sidebar-row")

  defp desktop_html(assigns) do
    assigns = Map.merge(%{current_path: "/chat", root_user: false, access_scope: nil}, assigns)

    rendered_to_string(~H"""
    <Sidebar.sidebar
      current_path={@current_path}
      root_user={@root_user}
      access_scope={@access_scope}
    />
    """)
  end

  defp mobile_keys(assigns) do
    assigns = Map.merge(%{current_path: "/chat", root_user: false, access_scope: nil}, assigns)

    rendered_to_string(~H"""
    <IconRail.bottom_rail
      current_path={@current_path}
      root_user={@root_user}
      access_scope={@access_scope}
    />
    """)
    |> keys("[data-bottom-rail] .bottom-nav-tab")
    |> List.delete(:more)
  end

  defp more_sheet_keys(assigns),
    do:
      assigns
      |> more_sheet_html()
      |> keys(".more-sheet-row[data-destination]:not([data-native-fallback])")

  defp more_sheet_html(assigns) do
    assigns = Map.merge(%{root_user: false, access_scope: nil}, assigns)

    rendered_to_string(~H"""
    <MoreSheet.more_sheet
      open={true}
      root_user={@root_user}
      access_scope={@access_scope}
      current_user={nil}
    />
    """)
  end

  defp keys(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("data-destination")
    |> Enum.map(&String.to_atom/1)
  end

  defp rendered_tiles(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("[data-sidebar] .sidebar-row, [data-bottom-rail] .bottom-nav-tab")
    |> LazyHTML.attribute("data-destination")
    |> Enum.uniq()
  end

  defp human!(fun) do
    user = World.create_user!()
    fun.(user)
    user
  end

  defp member!(user, org_id, role) do
    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: org_id, role: role})
    |> Repo.insert!()
  end

  defp external!(user, org_id, role) do
    {:ok, m} = Tenancy.mark_membership_external(%{user_id: user.id, org_id: org_id, role: role})
    m
  end
end
