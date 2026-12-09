defmodule PlatformWeb.ChatLiveBackgroundTest do
  @moduledoc """
  A runtime plugin's background space in Chat (task 01a246e2 stage 2).

  People-visible surfaces measured through the real LiveView (surface 2, the
  sidebar Direct list, and surface 6, the Chat list search), each with a
  positive control in the same render, and the link landing states:

    * X1 - plugin on, viewer holds its first live page's permission: the
      notice heading "This conversation belongs to Summaries." and one
      "Open Summaries" link to `/m/summaries`;
    * X2 - plugin known but off (switched off, or off after a failed load)
      and the viewer holds the page permission recorded at its last load:
      "This conversation belongs to a plugin that isn't available." and
      "Back to Chat";
    * X3 - external session, unknown plugin, no page permission (plugin on
      or off), or no permission recorded: exactly what a missing
      conversation does (the same live redirect as a random id), so no HTML
      ever names the plugin or tells a plugin's conversation from a missing
      one (stage 5, review round 1).

  The committed Summaries fixture's page permission is `inbox.read`, which
  every internal role holds; these tests give their plugin `prompts.manage`
  (a plain member lacks it) for the viewer who may not open the page, and
  `skills.read` (a plain member holds it) for the one who may.

  X1 and X2 assert the visit inserted no `chat_participants` row.

  NOT async: the plugins directory and the active plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.Participant
  alias Platform.CodeModeFixtures
  alias Platform.ExternalUserFixtures
  alias Platform.PluginFixtures
  alias Platform.Plugins
  alias Platform.Plugins.{Loader, Registry, Spaces, Store}
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias PlatformWeb.ChatLive.BackgroundNotice

  @word "zebrafinch"

  # A generic Summaries plugin whose first live page needs `permission` of
  # rail module `key`.
  defp plugin_files(camel, prefix, title, key, permission) do
    [
      {"lib/#{prefix}/extension.ex",
       """
       defmodule Plugins.#{camel}.Extension do
         @moduledoc false
         @behaviour Platform.Extension

         @impl true
         def version, do: "1.0.0"
         @impl true
         def children, do: []
         @impl true
         def canvas_kinds, do: []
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
         def live_pages do
           [
             %{
               prefix: "#{prefix}",
               live_view: Plugins.#{camel}.Page,
               title: "#{title}",
               module: :#{key},
               permission: "#{permission}"
             }
           ]
         end
       end
       """},
      {"lib/#{prefix}/page.ex",
       """
       defmodule Plugins.#{camel}.Page do
         @moduledoc false
         use Phoenix.LiveView

         @impl true
         def mount(_params, _session, socket), do: {:ok, socket}

         @impl true
         def render(assigns), do: ~H(<div id="#{prefix}-root">#{title}</div>)
       end
       """}
    ]
  end

  defp load_plugin!(root, name, camel, title, key, permission) do
    PluginFixtures.write_plugin!(root, name, plugin_files(camel, name, title, key, permission))
    {:ok, _module} = Loader.load(root, name)
    :ok
  end

  # Plugin `name` off after a failed load: switched off, then its files no
  # longer compile, so the loader records it off with no running version.
  defp off_after_failed_load!(root, name) do
    :ok = Loader.unload(name)
    PluginFixtures.write_plugin!(root, name, [{"lib/#{name}/extension.ex", "defmodule ("}])
    assert {:error, _reason, _text} = Loader.load(root, name)
    assert %{status: :off, module: nil} = Registry.status(name)
    refute Plugins.on?(name)
    :ok
  end

  defp lacks_prompts_manage!(user) do
    scope = Platform.Access.Scope.for_user(Repo.get!(User, user.id))
    refute Platform.Access.holds_anywhere?(scope, "prompts.manage")
  end

  defp member! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "chat-background-#{n}@example.com",
        name: "Reader #{n}",
        oidc_sub: "chat-background-#{n}",
        preferences: %{"first_run_goal" => "existing"}
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.tenant_org_id("chat-background-#{n}"),
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  defp seat!(space, user) do
    {:ok, p} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp agent_mention!(space, user) do
    agent = CodeModeFixtures.insert_agent!()
    {:ok, seat} = Chat.add_agent_participant(space.id, agent.id)

    {:ok, msg} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: seat.id,
        content_type: "text",
        content: "@[#{user.name}] the summary is ready #{@word}"
      })

    msg
  end

  defp participant_rows(space, user) do
    Repo.aggregate(
      from(p in Participant,
        where:
          p.space_id == ^space.id and p.participant_type == "user" and
            p.participant_id == ^user.id
      ),
      :count
    )
  end

  defp lv_assigns(view), do: :sys.get_state(view.pid).socket.assigns

  setup %{conn: conn} do
    root = PluginFixtures.plugins_dir!()
    user = member!()
    %{root: root, user: user, conn: init_test_session(conn, current_user_id: user.id)}
  end

  describe "people surfaces through the LiveView" do
    test "surface 2: the sidebar lists the control group and never the background space",
         %{conn: conn, user: user} do
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-sidebar", name: "Summaries doc")
      {:ok, control} = Chat.create_space(%{kind: "group", name: "Control group"})

      for space <- [bg, control] do
        seat!(space, user)
        agent_mention!(space, user)
      end

      {:ok, view, html} = live(conn, "/chat")

      assert html =~ control.id
      refute html =~ bg.id
      refute Enum.any?(lv_assigns(view).dm_conversations, &(&1.id == bg.id))
      refute Map.has_key?(lv_assigns(view).unread_counts, bg.id)
    end

    test "surface 6: the Chat list search finds the control's message, not the background one",
         %{conn: conn, user: user} do
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-search")
      {:ok, control} = Chat.create_space(%{kind: "group", name: "Control group"})

      for space <- [bg, control] do
        seat!(space, user)
        agent_mention!(space, user)
      end

      {:ok, view, _html} = live(conn, "/chat")
      render_hook(view, "list_search", %{"value" => @word})

      hits = lv_assigns(view).list_search_results.messages
      assert Enum.map(hits, & &1.space_id) == [control.id]
    end
  end

  describe "X1: the plugin is on and the viewer may open its page" do
    test "a plain notice with one Open link, focus on the heading, no participant row",
         %{conn: conn, root: root, user: user} do
      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :skills, "skills.read")
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-x1")
      agent_mention!(bg, user)

      {:ok, view, html} = live(conn, "/chat/#{bg.id}")

      assert has_element?(view, "[data-role='background-notice'][data-state='open']")

      assert view |> element("#background-notice-heading") |> render() =~
               "This conversation belongs to Summaries."

      assert has_element?(view, "#background-notice-heading[tabindex='-1'][phx-mounted]")

      assert view
             |> element("a[data-role='background-notice-open'][href='/m/summaries']")
             |> render() =~
               "Open Summaries"

      refute has_element?(view, "[data-role='background-notice-back']")
      refute html =~ @word
      refute has_element?(view, "#message-list")
      assert participant_rows(bg, user) == 0
      refute Map.has_key?(lv_assigns(view).unread_counts, bg.id)

      # Moving on to an ordinary conversation renders the chat again.
      {:ok, control} = Chat.create_space(%{kind: "group", name: "Control group"})
      seat!(control, user)
      render_patch(view, "/chat/#{control.id}")
      refute has_element?(view, "[data-role='background-notice']")
      assert has_element?(view, "#message-list")
    end
  end

  describe "X2: the plugin is switched off" do
    test "the unavailable notice with Back to Chat, no participant row",
         %{conn: conn, root: root, user: user} do
      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :skills, "skills.read")
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-x2")
      :ok = Loader.unload("summaries")

      {:ok, view, html} = live(conn, "/chat/#{bg.id}")

      assert has_element?(view, "[data-role='background-notice'][data-state='unavailable']")

      assert view |> element("#background-notice-heading") |> render() =~
               "This conversation belongs to a plugin that isn&#39;t available."

      assert view |> element("a[data-role='background-notice-back'][href='/chat']") |> render() =~
               "Back to Chat"

      refute has_element?(view, "[data-role='background-notice-open']")
      refute html =~ "Summaries"
      assert participant_rows(bg, user) == 0
    end

    test "a holder of the page permission still gets X2 when the plugin is off after a failed load",
         %{conn: conn, root: root, user: user} do
      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :skills, "skills.read")
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-x2-off")
      :ok = off_after_failed_load!(root, "summaries")

      {:ok, view, html} = live(conn, "/chat/#{bg.id}")

      assert has_element?(view, "[data-role='background-notice'][data-state='unavailable']")
      assert has_element?(view, "a[data-role='background-notice-back'][href='/chat']")
      refute html =~ "Summaries"
      assert participant_rows(bg, user) == 0
    end

    test "the permission is stored with the status, so it outlives a restart", %{root: root} do
      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :prompts, "prompts.manage")
      :ok = Loader.unload("summaries")

      assert %{permission: "prompts.manage", guest_admissible: false} =
               Plugins.page_access("summaries")

      {:ok, %{body: body}} = Store.get(Store.core_plugin(), "plugin_status", "summaries")

      assert body["page_access"] == %{
               "permission" => "prompts.manage",
               "guest_admissible" => false
             }

      assert %{page_access: %{permission: "prompts.manage", guest_admissible: false}} =
               Registry.decode("summaries", body)
    end
  end

  describe "X3: exactly the missing-conversation behaviour" do
    # An internal reader's missing conversation: the redirect every X3 case
    # must match exactly.
    defp missing(conn), do: live(conn, "/chat/#{Ecto.UUID.generate()}")

    test "a plugin no install knows", %{conn: conn, user: user} do
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-x3-unknown")
      expected = missing(conn)
      assert {:error, {:live_redirect, %{to: "/chat"}}} = expected
      assert live(conn, "/chat/#{bg.id}") == expected
      assert participant_rows(bg, user) == 0
    end

    test "the plugin is on but the viewer lacks its page permission",
         %{conn: conn, root: root, user: user} do
      scope = Platform.Access.Scope.for_user(Repo.get!(User, user.id))
      refute Platform.Access.module_access?(scope, :prompts, "prompts.manage")

      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :prompts, "prompts.manage")
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-x3-perm")

      assert live(conn, "/chat/#{bg.id}") == missing(conn)
      assert participant_rows(bg, user) == 0
    end

    test "the plugin is switched off and the viewer lacks its page permission",
         %{conn: conn, root: root, user: user} do
      lacks_prompts_manage!(user)
      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :prompts, "prompts.manage")
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-x3-unloaded")
      :ok = Loader.unload("summaries")
      assert Plugins.known?("summaries")

      expected = missing(conn)
      assert {:error, {:live_redirect, %{to: "/chat"}}} = expected
      assert live(conn, "/chat/#{bg.id}") == expected
      assert participant_rows(bg, user) == 0
    end

    test "the plugin is off after a failed load and the viewer lacks its page permission",
         %{conn: conn, root: root, user: user} do
      lacks_prompts_manage!(user)
      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :prompts, "prompts.manage")
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-x3-off")
      :ok = off_after_failed_load!(root, "summaries")

      assert live(conn, "/chat/#{bg.id}") == missing(conn)
      assert participant_rows(bg, user) == 0
    end

    test "the plugin is off and no page permission was recorded: fail closed, even for a holder",
         %{conn: conn, root: root, user: user} do
      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :skills, "skills.read")
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-x3-unrecorded")
      :ok = Loader.unload("summaries")
      # A status stored before the permission was recorded carries none.
      Registry.put_status("summaries", Map.delete(Registry.status("summaries"), :page_access))
      assert Plugins.page_access("summaries") == nil

      assert live(conn, "/chat/#{bg.id}") == missing(conn)
      assert participant_rows(bg, user) == 0
    end

    test "an external session, even seated in the space", %{conn: conn, root: root} do
      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :skills, "skills.read")
      org = Platform.Tenancy.get_org_by_slug!("globex")
      ext = ExternalUserFixtures.external_user!(org)
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-x3-ext")
      seat!(bg, ext)

      # The router lets a seated external user through to ChatLive, which
      # then takes its missing-conversation path (`handle_route_stale/2` and
      # a navigate to /chat), the same as for an internal reader's missing id.
      assert live(ExternalUserFixtures.login(conn, ext.id), "/chat/#{bg.id}") ==
               missing(conn)
    end
  end

  describe "X2 agrees with the module-visibility check" do
    # An org member and its org id; `external: true` makes a guest scope.
    defp org_user!(external) do
      n = System.unique_integer([:positive])
      org_id = Platform.TenancyFixtures.tenant_org_id("chat-background-agree-#{n}")

      user =
        Repo.insert!(%User{
          email: "chat-background-agree-#{n}@example.com",
          name: "Agreement #{n}",
          oidc_sub: "chat-background-agree-#{n}"
        })

      %OrgMembership{}
      |> OrgMembership.changeset(%{
        user_id: user.id,
        org_id: org_id,
        role: "member",
        external: external
      })
      |> Repo.insert!()

      {user, org_id}
    end

    # `prompts.manage` is a module-admin permission no role carries: grant it
    # on one project, as the access context tests do.
    defp prompts_manager! do
      {user, org_id} = org_user!(false)
      {:ok, project} = Platform.Tasks.create_project(%{name: "agree #{user.id}", org_id: org_id})

      {:ok, _} =
        Platform.Access.Grants.grant(%{
          principal: user,
          permission: "prompts.manage",
          resource: project
        })

      user
    end

    defp scope_of(user), do: Platform.Access.Scope.for_user(Repo.get!(User, user.id))

    test "the off-plugin notice shows exactly when module_access? did while it was on",
         %{root: root} do
      non_holder = member!()
      lacks_prompts_manage!(non_holder)

      scopes = %{
        holder: scope_of(prompts_manager!()),
        non_holder: scope_of(non_holder),
        guest: scope_of(org_user!(true) |> elem(0))
      }

      assert Platform.Access.holds_anywhere?(scopes.holder, "prompts.manage")
      refute Platform.Access.Scope.guest?(scopes.holder)
      refute Platform.Access.Scope.guest?(scopes.non_holder)
      assert Platform.Access.Scope.guest?(scopes.guest)

      :ok = load_plugin!(root, "summaries", "Summaries", "Summaries", :prompts, "prompts.manage")
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-agree")

      recorded =
        Map.new(scopes, fn {who, scope} ->
          {who, Platform.Access.module_access?(scope, :prompts, "prompts.manage")}
        end)

      assert recorded == %{holder: true, non_holder: false, guest: false}

      :ok = off_after_failed_load!(root, "summaries")

      for {who, scope} <- scopes do
        expected = if recorded[who], do: %{state: :unavailable}, else: :hidden
        assert BackgroundNotice.landing(bg, scope, false) == expected, "#{who}"

        assert Platform.Access.module_access_for?(scope, "prompts.manage", false) ==
                 recorded[who],
               "#{who}"
      end
    end
  end
end
