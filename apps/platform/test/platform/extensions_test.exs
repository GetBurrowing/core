defmodule Platform.ExtensionsTest do
  @moduledoc """
  The `Platform.Extension` contract and the `Platform.Extensions` registry
  (ADR 0055, task 01a0ee08 stages 2 and 3).

    * POSITIVE CONTROL: `Platform.FixtureExtension` (test/support) contributes
      one recognisable entry to every seam, and each seam must show it. A seam
      that stops reading the registry loses its entry and its case goes red
      (mutations recorded in the stage summary: the `rail_items` append in
      `IconRail.canonical_destinations/0` and the `canvas_kinds` call in
      `Kinds.all/0`, each removed alone, turn their case red).
    * With `:extensions = []`, none appears and nothing raises.
    * PARITY: this project's own build configures NO module (the
      without-modules build), and every registry reads as main's did with
      Play's flag unset, minus Play's always-registered entries.
      The snapshots were MEASURED on main (eb30c8593) by a probe run in the
      test env on test-host, not copied from this branch. The with-Play parity
      cases moved with the module
      (apps/game_stream/test/platform/game_stream/extension_parity_test.exs).

  NOT async: every case writes `:platform, :extensions` (global app env),
  restored on exit.
  """

  use PlatformWeb.ChannelCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  alias Platform.Accounts.User
  alias Platform.Agents.AgentRuntime
  alias Platform.Chat.Canvas.Kinds
  alias Platform.Experiments.Metrics
  alias Platform.Experiments.Surfaces
  alias Platform.Extensions
  alias Platform.Federation
  alias Platform.Federation.ToolAuthorization
  alias Platform.Federation.ToolSurface
  alias Platform.FixtureExtension
  alias Platform.Repo
  alias PlatformWeb.Components.IconRail

  @core_kinds ~w(stack row card text markdown heading badge image code mermaid embed form action_row checklist checklist_item table prototype vote)

  setup do
    on_exit(fn -> Application.delete_env(:platform, :fixture_extension_test_pid) end)
    :ok
  end

  defp unique, do: System.unique_integer([:positive])

  defp insert_ext_user do
    Repo.insert!(%User{
      email: "ext-inbox-#{unique()}@example.com",
      name: "Extensions Inbox User",
      oidc_sub: "ext-inbox-#{unique()}"
    })
  end

  defp fixture_inbox_attrs(user) do
    %{
      user_id: user.id,
      kind: "fixture_request",
      source_type: "fixture_thing",
      source_id: Ecto.UUID.generate(),
      title: "A fixture asks"
    }
  end

  defp join_runtime do
    user =
      Repo.insert!(%User{
        email: "ext-#{unique()}@example.com",
        name: "Extensions User",
        oidc_sub: "ext-#{unique()}"
      })

    {:ok, runtime} =
      Federation.register_runtime(user.id, %{
        runtime_id: "ext-rt-#{unique()}",
        tool_profile: [],
        # Auth refuses an active runtime with no agent (task 01a1b34b).
        agent_id: Platform.PrototypeFixtures.agent!().id
      })

    {:ok, runtime, token} = Federation.activate_runtime(runtime)

    {:ok, socket} =
      connect(PlatformWeb.RuntimeSocket, %{"runtime_id" => runtime.runtime_id, "token" => token})

    {:ok, _reply, socket} = subscribe_and_join(socket, "runtime:#{runtime.runtime_id}", %{})
    {runtime, socket}
  end

  # Pushes frames, then a round trip, so every frame above has been handled.
  defp push_and_settle(socket, frames) do
    for {event, payload} <- frames, do: push(socket, event, payload)
    ref = push(socket, "pong", %{})
    assert is_reference(ref)
    :sys.get_state(socket.channel_pid)
  end

  describe "a registered extension appears in every seam (positive control)" do
    setup do
      FixtureExtension.register()
      Application.put_env(:platform, :fixture_extension_test_pid, self())
      :ok
    end

    test "canvas kind: registered, and described by its own module" do
      assert "fixture_widget" in Kinds.names()
      assert Kinds.get("fixture_widget") == FixtureExtension.Kinds.FixtureWidget
      summary = Enum.find(Kinds.summaries(), &(&1.kind == "fixture_widget"))
      assert summary.description == "Fixture widget, described by its own module."
    end

    test "tool bundle: known, grantable, listed, and its tools dispatched by exact name" do
      assert "fixture" in ToolSurface.all_bundles()
      assert "fixture" in Platform.Access.RuntimeProfiles.valid_modules()
      assert [%{name: "fixture_echo", bundle: "fixture"}] = ToolSurface.list_tools(["fixture"])
      assert Enum.any?(ToolSurface.tool_definitions(), &(&1.name == "fixture_echo"))

      assert {:ok, %{tool: "fixture_echo", args: %{"x" => 1}}} =
               ToolSurface.execute("fixture_echo", %{"x" => 1}, %{})

      # Owned but not listed (a switched-off tool): still the owner's to answer.
      assert {:ok, %{tool: "fixture_hidden"}} = ToolSurface.execute("fixture_hidden", %{}, %{})

      assert ToolAuthorization.deny_message("fixture_hidden") ==
               "fixture_hidden is switched off on this install"

      # Exact name, never a prefix: a name the bundle does not own is unknown.
      assert {:error, %{error: "Unknown tool: fixture_echo_2"}} =
               ToolSurface.execute("fixture_echo_2", %{}, %{})
    end

    test "tool context: an extension tool gets the calling agent's home org, never a client's" do
      tenant = Platform.TenancyFixtures.tenant_org_id("ext-tenant-#{unique()}")
      other = Platform.TenancyFixtures.tenant_org_id("ext-other-#{unique()}")

      pinned =
        Repo.insert!(%Platform.Agents.Agent{
          slug: "ext-pinned-#{unique()}",
          name: "Pinned",
          metadata: %{"org_id" => tenant}
        })

      unpinned =
        Repo.insert!(%Platform.Agents.Agent{slug: "ext-unpinned-#{unique()}", name: "Unpinned"})

      assert {:ok, %{agent_home_org: {:tenant, ^tenant}}} =
               ToolSurface.execute("fixture_echo", %{"org_id" => other}, %{
                 agent_id: pinned.id
               })

      assert {:ok, %{agent_home_org: :root}} =
               ToolSurface.execute("fixture_echo", %{}, %{agent_id: unpinned.id})

      # A client-supplied context key is overwritten, not trusted.
      assert {:ok, %{agent_home_org: {:tenant, ^tenant}}} =
               ToolSurface.execute("fixture_echo", %{}, %{
                 agent_id: pinned.id,
                 agent_home_org: :root
               })
    end

    test "runtime event: an owned frame reaches its extension; an inert one is logged once" do
      {runtime, socket} = join_runtime()
      assert Extensions.runtime_event_owner("fixture_ping") == FixtureExtension

      log =
        capture_log(fn ->
          push_and_settle(socket, [
            {"fixture_ping", %{"n" => 1}},
            {"fixture_inert", %{}},
            {"fixture_inert", %{}}
          ])
        end)

      rid = runtime.runtime_id
      assert_received {:fixture_event, "fixture_ping", ^rid, %{"n" => 1}}
      assert length(String.split(log, "fixture is switched off")) == 2, log
      assert Process.alive?(socket.channel_pid)
    end

    test "live hook: attached by PlatformWeb.Extensions.attach_live_hooks/1" do
      socket = PlatformWeb.Extensions.attach_live_hooks(%Phoenix.LiveView.Socket{})
      assert socket.assigns[:fixture_hook_attached] == true
    end

    test "experiment surface and metric: registered" do
      assert Surfaces.get("fixture.surface") == FixtureExtension.Surface
      assert FixtureExtension.Surface in Surfaces.list()
      assert Metrics.metric_module("fixture_metric") == FixtureExtension.Metric
      assert "fixture_metric" in Metrics.known_metrics()
      assert Enum.any?(Metrics.catalog(), &(&1.slug == "fixture_metric"))
    end

    test "rail item: in the destinations, through the same filters as a core item" do
      keys = Enum.map(IconRail.destinations(), & &1.key)
      assert :fixture in keys
      assert List.last(keys) == :fixture
    end

    test "migrations path: after core's, in the release and in the mix aliases" do
      path = FixtureExtension.migrations()
      assert Extensions.migrations_paths() == [path]

      assert Platform.Release.migrations_paths(Repo) ==
               [Ecto.Migrator.migrations_path(Repo), path]

      assert Platform.MixSupport.extension_migration_args() ==
               ["--migrations-path", "priv/repo/migrations", "--migrations-path", path]
    end

    test "assets: read at build time, absent keys filled; core starts no extension process" do
      assert [{FixtureExtension, assets}] = Extensions.assets()
      assert assets.js_hooks == FixtureExtension.assets().js_hooks
      assert assets.css == nil
      assert assets.tailwind_sources == FixtureExtension.assets().tailwind_sources

      # Stage 3 retired the stage-2 `children/0` seam: a BUILT-IN module's
      # processes are its own Application's, never core's. ADR 0065 brings
      # `children/0` back as an optional callback for RUNTIME plugins only,
      # read by `Platform.Plugins.Loader`; `Extensions` still starts nothing.
      refute function_exported?(Extensions, :children, 0)
      assert {:children, 0} in Platform.Extension.behaviour_info(:optional_callbacks)
      refute function_exported?(FixtureExtension, :children, 0)
    end

    test "assets: the generated @extensions entry and wrapper stylesheet name every input" do
      out = Path.join(System.tmp_dir!(), "ext-assets-#{unique()}")
      assets = Extensions.assets()
      js = Platform.Extensions.AssetEntry.js(assets, out)
      css = Platform.Extensions.AssetEntry.css(assets, "/src/platform/assets/css/app.css", out)

      hooks = Path.relative_to(FixtureExtension.assets().js_hooks, out, force: true)
      assert js =~ ~s(import ext0 from "#{hooks}")
      assert js =~ "export default {\n  ...ext0,\n}"

      assert css =~
               ~s(@import "#{Path.relative_to("/src/platform/assets/css/app.css", out, force: true)}";)

      for source <- FixtureExtension.assets().tailwind_sources do
        assert css =~ ~s(@source "#{Path.relative_to(source, out, force: true)}";)
      end
    end

    test "telemetry_handlers/0 is the one deferred optional callback; the role trio has readers" do
      # ADR 0055 section 2: telemetry handlers are declared and deliberately
      # read by nobody yet. routes/0 got its reader in task 01a140a9; roles/0,
      # responsibility_providers/0 and prompt_templates/0 got theirs in task
      # 01a22de1 stage 4 (test/platform/roles/extension_roles_test.exs).
      optional = Platform.Extension.behaviour_info(:optional_callbacks)

      for callback <- [
            routes: 0,
            telemetry_handlers: 0,
            roles: 0,
            responsibility_providers: 0,
            prompt_templates: 0
          ] do
        assert callback in optional
      end

      refute function_exported?(Extensions, :telemetry_handlers, 0)
      assert function_exported?(Extensions, :roles, 0)
      assert function_exported?(Extensions, :responsibility_providers, 0)
      assert function_exported?(Extensions, :prompt_templates, 0)
    end

    test "canvas kind: the inline chat-message path passes the renderer's viewer through" do
      require Phoenix.LiveViewTest

      canvas = %Platform.Chat.Canvas{
        id: Ecto.UUID.generate(),
        title: "Fixture",
        document: %{
          "version" => 1,
          "revision" => 1,
          "root" => %{"id" => "root", "type" => "fixture_widget", "props" => %{}}
        }
      }

      render = fn viewer ->
        Phoenix.LiveViewTest.render_component(
          &PlatformWeb.Components.ChatInlineCanvas.inline_canvas/1,
          msg: %{id: Ecto.UUID.generate()},
          canvas: canvas,
          title: "Fixture",
          mounted_ids: :all,
          viewer: viewer
        )
      end

      assert render.({:user, "u-1"}) =~ ~s(data-viewer="user:u-1")
      assert render.(nil) =~ ~s(data-viewer="none")
    end

    test "inbox kind: emitted, kept listed on open, labelled, and never core's push or mobile kind" do
      user = insert_ext_user()

      assert {:ok, item} = Platform.Inbox.emit(fixture_inbox_attrs(user))
      assert item.kind == "fixture_request"
      assert "fixture_request" in Platform.Inbox.Item.kinds()
      assert "fixture_thing" in Platform.Inbox.Item.source_types()
      assert "fixture_request" in Platform.Inbox.action_kinds()

      # Opening an action kind marks it read and leaves it listed.
      assert {:ok, opened} = Platform.Inbox.open_item(item.id, user.id)
      assert opened.read_at
      assert opened.dismissed_at == nil
      assert Enum.any?(Platform.Inbox.list_unread_for_user(user.id), &(&1.id == item.id))

      # The label and icon come from the extension's spec.
      html =
        Phoenix.LiveViewTest.rendered_to_string(
          PlatformWeb.Components.InboxItem.inbox_item(%{
            id: "inbox-item-#{item.id}",
            item: opened,
            space_label: nil,
            selectable: false,
            selected: false
          })
        )

      assert html =~ "Fixture needs you"
      assert html =~ "hero-beaker"

      # Core's own lists stay closed: no push, no external reach, no mobile approval.
      refute "fixture_request" in Platform.Inbox.push_kinds()
      refute "fixture_request" in Platform.Inbox.core_action_kinds()
      refute "fixture_request" in Platform.Mobile.AppEntities.approval_kinds()
      refute "fixture_request" in Platform.Inbox.Item.core_kinds()
    end

    test "routes/0 has a reader: the fixture's route is listed and found by prefix" do
      assert [%{prefix: "fixture", plug: FixtureExtension.EchoPlug}] = Extensions.routes()
      assert %{plug: FixtureExtension.EchoPlug} = Extensions.route_for("fixture")
      assert Extensions.route_for("nope") == nil
      assert Extensions.route_for(nil) == nil
    end

    test "live_pages/0 has a reader: the fixture's page is listed and found by prefix" do
      assert [%{prefix: "fixture", live_view: FixtureExtension.Page}] = Extensions.live_pages()
      assert %{live_view: FixtureExtension.Page} = Extensions.live_page_for("fixture")
      assert Extensions.live_page_for("nope") == nil
      assert Extensions.live_page_for(nil) == nil
      assert {:live_pages, 0} in Platform.Extension.behaviour_info(:optional_callbacks)
    end
  end

  describe "with :extensions = []" do
    setup do
      FixtureExtension.register([])
      :ok
    end

    test "an extension inbox kind is a changeset error while its extension is not registered" do
      user = insert_ext_user()

      assert {:error, changeset} = Platform.Inbox.emit(fixture_inbox_attrs(user))
      assert Keyword.has_key?(changeset.errors, :kind)
      assert Keyword.has_key?(changeset.errors, :source_type)
      assert Extensions.inbox_kinds() == []
      assert Platform.Inbox.Item.kinds() == Platform.Inbox.Item.core_kinds()
      # Core's non-approval `briefing` and `meeting_briefing` stay listed on
      # open but are never core (Mobile approval) action kinds (tasks 01a15ee1
      # stage 1 and 01a1694a stage 2), and neither is the UX role's
      # `ux_decision` (task 01a1af00 stage 3), nor the sign-in renewal notice
      # `agent_sign_in_expired` (task 01a27560 stage 3).
      assert Platform.Inbox.action_kinds() ==
               Platform.Inbox.core_action_kinds() ++
                 ["briefing", "meeting_briefing", "ux_decision", "agent_sign_in_expired"]

      assert PlatformWeb.Components.InboxItem.kind_label("fixture_request") == "Fixture request"
      assert PlatformWeb.Components.InboxItem.kind_icon("fixture_request") == "hero-bell"
    end

    test "the empty generated entry is exactly core's none.js registry" do
      assert Platform.Extensions.AssetEntry.js([], "/tmp") =~ "export default {\n}"
      assert Extensions.assets() == []
    end

    test "no extension entry appears in any seam, and nothing raises" do
      assert Kinds.names() == @core_kinds
      assert ToolSurface.all_bundles() == ToolSurface.core_bundles()
      refute "play" in Platform.Access.RuntimeProfiles.valid_modules()
      refute Enum.any?(ToolSurface.tool_definitions(), &String.starts_with?(&1.name, "play_"))
      refute Enum.any?(Surfaces.list(), &String.starts_with?(&1.key(), "game_stream."))
      refute Enum.any?(Metrics.known_metrics(), &String.starts_with?(&1, "game_stream"))
      refute :fixture in Enum.map(IconRail.destinations(root_user: true), & &1.key)
      assert Extensions.migrations_paths() == []
      assert Platform.MixSupport.extension_migration_args() == []
      assert Extensions.live_hooks() == []
      assert Extensions.routes() == []
      assert Extensions.live_pages() == []
      assert Extensions.live_page_for("fixture") == nil
      assert Extensions.runtime_disconnected("nobody") == :ok
      socket = %Phoenix.LiveView.Socket{}
      assert PlatformWeb.Extensions.attach_live_hooks(socket) == socket
      assert Extensions.validate() == :ok
    end

    test "a play tool call gets the ordinary unknown-tool error, not a crash" do
      assert {:error, %{error: "Unknown tool: play_session_start", recoverable: false}} =
               ToolSurface.execute("play_session_start", %{}, %{})

      assert ToolAuthorization.deny_message("play_session_start") =~ "unknown tool"
    end

    test "an unowned runtime event is logged once, dropped, and the channel lives" do
      {_runtime, socket} = join_runtime()

      log =
        capture_log(fn ->
          push_and_settle(socket, [
            {"play_signal", %{"session_id" => "x"}},
            {"play_session_status", %{"session_id" => "x"}},
            {"nobody_owns_this", %{}}
          ])
        end)

      assert length(String.split(log, "no installed extension owns this event")) == 2, log
      assert log =~ "play_signal from runtime_id="
      assert Process.alive?(socket.channel_pid)
    end

    test "a malformed frame for a core event is dropped silently, not logged as unowned" do
      {_runtime, socket} = join_runtime()
      log = capture_log(fn -> push_and_settle(socket, [{"reply", %{"no" => "space"}}]) end)
      refute log =~ "no installed extension owns this event"
      assert Process.alive?(socket.channel_pid)
    end

    test "a persisted grant of an absent module's bundle survives a save; a fresh one is refused" do
      user =
        Repo.insert!(%User{
          email: "orph-#{unique()}@example.com",
          name: "O",
          oidc_sub: "o-#{unique()}"
        })

      {:ok, runtime} = Federation.register_runtime(user.id, %{runtime_id: "orph-#{unique()}"})
      # A row written while Play was installed.
      {1, _} =
        Repo.update_all(
          from(r in Platform.Access.RuntimeProfile, where: r.runtime_id == ^runtime.id),
          set: [tool_profile: ["space", "play"]]
        )

      runtime = Repo.get!(AgentRuntime, runtime.id)

      assert {:ok, saved} =
               Platform.Access.RuntimeProfiles.set_tool_profile(runtime, [
                 "space",
                 "files",
                 "play"
               ])

      assert saved.tool_profile == ["space", "files", "play"]
      assert Platform.Access.RuntimeProfiles.tool_profile(runtime) == ["space", "files", "play"]

      # The same bundle ADDED to a row that never held it is refused.
      {:ok, fresh} = Federation.register_runtime(user.id, %{runtime_id: "fresh-#{unique()}"})

      assert {:error, :invalid_module} =
               Platform.Access.RuntimeProfiles.set_tool_profile(fresh, ["space", "play"])

      # And so is one on a new row.
      assert {:error, _} =
               Federation.register_runtime(user.id, %{
                 runtime_id: "new-#{unique()}",
                 tool_profile: ["play"]
               })
    end
  end

  describe "an extension whose processes are absent" do
    test "runtime_disconnected with the owner's Registry stopped returns :ok" do
      FixtureExtension.register()
      # The fixture's Registry is not running (its children are never
      # started here), and its callback does not tolerate that: the control.
      assert Process.whereis(FixtureExtension.registry()) == nil
      assert_raise ArgumentError, fn -> FixtureExtension.runtime_disconnected("rt") end

      log = capture_log(fn -> assert Extensions.runtime_disconnected("rt") == :ok end)
      assert log =~ "runtime_disconnected(rt) raised"
    end
  end

  describe "name clashes across merged registries" do
    defmodule BadRoutePrefix do
      @moduledoc false
      @behaviour Platform.Extension
      def canvas_kinds, do: []
      def mcp_tool_bundles, do: []
      def runtime_channel_events, do: []
      def handle_runtime_event(_e, _r, _p), do: :ok
      def runtime_disconnected(_r), do: :ok
      def live_hooks, do: []
      def experiment_surfaces, do: []
      def experiment_metrics, do: %{}
      def migrations_path, do: nil
      def routes, do: [%{prefix: "Bad/Prefix", plug: Platform.FixtureExtension.EchoPlug}]
    end

    defmodule BadLivePage do
      @moduledoc false
      @behaviour Platform.Extension
      def canvas_kinds, do: []
      def mcp_tool_bundles, do: []
      def runtime_channel_events, do: []
      def handle_runtime_event(_e, _r, _p), do: :ok
      def runtime_disconnected(_r), do: :ok
      def live_hooks, do: []
      def experiment_surfaces, do: []
      def experiment_metrics, do: %{}
      def migrations_path, do: nil

      def live_pages,
        do: [
          %{prefix: "fixture", live_view: Platform.FixtureExtension.Page},
          %{prefix: "Bad/Page", live_view: Platform.FixtureExtension.Page}
        ]
    end

    defmodule CoreToolClash do
      @moduledoc false
      @behaviour Platform.Extension
      def canvas_kinds, do: [Platform.Chat.Canvas.Kinds.Badge]

      def mcp_tool_bundles,
        do: [
          %{
            name: "canvas",
            definitions: [],
            tool_names: ["space_list"],
            execute: fn _, _, _ -> :ok end,
            owns_tool?: &(&1 == "task_get")
          }
        ]

      def runtime_channel_events, do: ["pong"]
      def handle_runtime_event(_e, _r, _p), do: :ok
      def runtime_disconnected(_r), do: :ok
      def live_hooks, do: []
      def experiment_surfaces, do: [Platform.Experiments.Surfaces.DispatchPrompt]
      def experiment_metrics, do: %{"cycle_time" => %{module: __MODULE__}}
      def migrations_path, do: nil
    end

    test "an extension reusing core names is refused, naming both owners, per registry" do
      FixtureExtension.register([CoreToolClash])
      assert {:error, messages} = Extensions.validate()
      owner = inspect(CoreToolClash)

      for expected <- [
            ~s(tool bundle name "canvas" is claimed by core and by #{owner}),
            ~s(tool name "space_list" is claimed by core and by #{owner}),
            ~s(tool name claim "task_get" is claimed by core and by #{owner}),
            ~s(runtime event name "pong" is claimed by core and by #{owner}),
            ~s(canvas kind name "badge" is claimed by core and by #{owner}),
            ~s(experiment surface key "dispatch.prompt" is claimed by core and by #{owner}),
            ~s(experiment metric slug "cycle_time" is claimed by core and by #{owner})
          ] do
        assert expected in messages, "missing #{inspect(expected)} in #{inspect(messages)}"
      end

      assert_raise ArgumentError, ~r/tool name "space_list" is claimed by core/, fn ->
        Extensions.validate!()
      end
    end

    test "two extensions sharing a name are refused, naming both" do
      FixtureExtension.register([FixtureExtension, FixtureExtension.Twin])
      assert {:error, messages} = Extensions.validate()

      assert ~s(tool bundle name "fixture" is claimed by #{inspect(FixtureExtension)} and by #{inspect(FixtureExtension.Twin)}) in messages

      assert ~s(tool name "fixture_echo" is claimed by #{inspect(FixtureExtension)} and by #{inspect(FixtureExtension.Twin)}) in messages

      assert ~s(route prefix "fixture" is claimed by #{inspect(FixtureExtension)} and by #{inspect(FixtureExtension.Twin)}) in messages

      assert ~s(live page prefix "fixture" is claimed by #{inspect(FixtureExtension)} and by #{inspect(FixtureExtension.Twin)}) in messages
    end

    test "one live page prefix alone validates; a second claim is the only clash" do
      FixtureExtension.register([FixtureExtension])
      assert Extensions.validate() == :ok

      FixtureExtension.register([FixtureExtension, BadLivePage])
      assert {:error, messages} = Extensions.validate()

      assert ~s(live page prefix "fixture" is claimed by #{inspect(FixtureExtension)} and by #{inspect(BadLivePage)}) in messages

      assert ~s(live page prefix "Bad/Page" of #{inspect(BadLivePage)} is not one lowercase path segment) in messages

      assert length(messages) == 2
    end

    defmodule FeedbackNameClash do
      @moduledoc false
      @behaviour Platform.Extension
      def canvas_kinds, do: []

      def mcp_tool_bundles,
        do: [
          %{
            name: "feedback_clash",
            definitions: [],
            tool_names: ["feedback_submit"],
            execute: fn _, _, _ -> :ok end
          }
        ]

      def runtime_channel_events, do: []
      def handle_runtime_event(_e, _r, _p), do: :ok
      def runtime_disconnected(_r), do: :ok
      def live_hooks, do: []
      def live_pages, do: []
      def experiment_surfaces, do: []
      def experiment_metrics, do: %{}
      def migrations_path, do: nil
    end

    defp with_feedback_policy(policy, fun) do
      previous = Application.fetch_env(:platform, :feedback_policy)
      Application.put_env(:platform, :feedback_policy, policy)

      try do
        fun.()
      after
        case previous do
          {:ok, value} -> Application.put_env(:platform, :feedback_policy, value)
          :error -> Application.delete_env(:platform, :feedback_policy)
        end
      end
    end

    # `validate!/0` runs in `Platform.Application.start/2` before
    # `Platform.Repo` starts, so it must not query. With the feedback mode on,
    # listing the `federation` bundle reads `install_sharing`; on 2026-11-08
    # that crash-looped an install with extensions configured at boot. The
    # handler is global, so it counts only queries from this process.
    test "validate runs no database query, even with the feedback mode on" do
      FixtureExtension.register([FixtureExtension])
      test_pid = self()
      handler_id = "extensions-validate-queries-#{unique()}"

      :ok =
        :telemetry.attach(
          handler_id,
          [:platform, :repo, :query],
          fn _event, _measurements, meta, _config ->
            if self() == test_pid, do: send(test_pid, {:repo_query, Map.get(meta, :query)})
          end,
          nil
        )

      try do
        with_feedback_policy("trusted", fn -> assert Extensions.validate() == :ok end)
      after
        :telemetry.detach(handler_id)
      end

      refute_received {:repo_query, _}
    end

    test "a gated core tool keeps its name while its capability is off" do
      with_feedback_policy("disabled", fn ->
        FixtureExtension.register([FeedbackNameClash])
        assert {:error, messages} = Extensions.validate()

        assert ~s(tool name "feedback_submit" is claimed by core and by #{inspect(FeedbackNameClash)}) in messages
      end)
    end

    defmodule CoreInboxClash do
      @moduledoc false
      @behaviour Platform.Extension
      def canvas_kinds, do: []
      def mcp_tool_bundles, do: []
      def runtime_channel_events, do: []
      def handle_runtime_event(_e, _r, _p), do: :ok
      def runtime_disconnected(_r), do: :ok
      def live_hooks, do: []
      def experiment_surfaces, do: []
      def experiment_metrics, do: %{}
      def migrations_path, do: nil

      def inbox_kinds,
        do: [
          %{
            kind: "chat_mention",
            source_type: "task",
            label: "Mine",
            icon: "hero-bell",
            stays_listed_on_open: true
          }
        ]
    end

    test "an inbox kind or source type reusing core's, or another extension's, is refused" do
      FixtureExtension.register([CoreInboxClash])
      assert {:error, messages} = Extensions.validate()
      owner = inspect(CoreInboxClash)
      assert ~s(inbox kind "chat_mention" is claimed by core and by #{owner}) in messages
      assert ~s(inbox source type "task" is claimed by core and by #{owner}) in messages

      FixtureExtension.register([FixtureExtension, FixtureExtension.Twin])
      assert {:error, messages} = Extensions.validate()
      a = inspect(FixtureExtension)
      b = inspect(FixtureExtension.Twin)
      assert ~s(inbox kind "fixture_request" is claimed by #{a} and by #{b}) in messages
      assert ~s(inbox source type "fixture_thing" is claimed by #{a} and by #{b}) in messages

      FixtureExtension.register([FixtureExtension])
      assert Extensions.validate() == :ok
    end

    test "a route prefix that is not one lowercase path segment is refused" do
      FixtureExtension.register([BadRoutePrefix])
      assert {:error, messages} = Extensions.validate()

      assert ~s(route prefix "Bad/Prefix" of #{inspect(BadRoutePrefix)} is not one lowercase path segment) in messages
    end
  end

  describe "RuntimeChannel's @core_events matches its own handle_in clauses" do
    test "every string event core handles is listed, and nothing else" do
      source = File.read!("lib/platform_web/channels/runtime_channel.ex")

      handled =
        ~r/def handle_in\(\s*"([^"]+)"/
        |> Regex.scan(source, capture: :all_but_first)
        |> List.flatten()
        |> Enum.uniq()
        |> Enum.sort()

      # The scan must see clauses both on one line and split over lines.
      assert "pong" in handled
      assert "reply_chunk" in handled
      assert handled == Enum.sort(PlatformWeb.RuntimeChannel.core_events())
    end
  end

  describe "parity with main (eb30c8593): this build configures no module" do
    # Measured on main at eb30c8593 in the test env with Play's flag
    # unset. On main the `play` bundle, Play's two surfaces and its two metrics
    # were registered even with the flag unset; this build has no module, so
    # those entries (and only those) are gone. Everything else is main's.
    @main_tool_names_off [
      {"canvas_create", "canvas"},
      {"canvas_patch", "canvas"},
      {"canvas_describe", "canvas"},
      {"canvas_list_kinds", "canvas"},
      {"canvas_template", "canvas"},
      {"canvas_versions", "canvas"},
      {"canvas_restore", "canvas"},
      {"send_media", "messaging"},
      {"react", "messaging"},
      {"plugin_call", "messaging"},
      {"project_list", "task"},
      {"org_list_descendants", "task"},
      {"project_update", "task"},
      {"project_create", "task"},
      {"epic_list", "task"},
      {"epic_update", "task"},
      {"epic_create", "task"},
      {"task_create", "task"},
      {"task_get", "task"},
      {"task_transition_list", "task"},
      {"runtime_event_list", "task"},
      {"execution_lease_list", "task"},
      {"task_list", "task"},
      {"task_complete", "task"},
      {"task_close_as_delivered", "task"},
      {"task_delivery_candidate_list", "task"},
      {"task_update", "task"},
      {"task_start", "task"},
      {"task_ack", "task"},
      {"alarm_silence", "task"},
      {"task_dependencies", "task"},
      {"task_attach_canvas", "task"},
      {"task_design_decline", "task"},
      {"task_detach_canvas", "task"},
      {"task_list_canvases", "task"},
      {"stack_create", "task"},
      {"stack_update", "task"},
      {"stack_get", "task"},
      {"stack_list", "task"},
      {"stack_add", "task"},
      {"stack_add_dependency", "task"},
      {"stack_remove_dependency", "task"},
      {"stack_eject", "task"},
      {"stack_abandon", "task"},
      {"stack_complete", "task"},
      {"stack_start", "task"},
      {"stack_retry_member_merge", "task"},
      {"stack_start_planning", "task"},
      {"stack_assign_agents", "task"},
      {"stack_attach_canvas", "task"},
      {"stack_detach_canvas", "task"},
      {"janitor_hand_back", "task"},
      {"plan_create", "plan"},
      {"plan_update", "plan"},
      {"plan_get", "plan"},
      {"plan_submit", "plan"},
      {"plan_approve", "plan"},
      {"plan_reject", "plan"},
      {"validation_payload_amend", "plan"},
      {"plan_architecture_verdict", "plan"},
      {"stage_architecture_audit", "plan"},
      {"stage_start", "plan"},
      {"stage_list", "plan"},
      {"validation_evaluate", "plan"},
      {"validation_pass", "plan"},
      {"stage_complete", "plan"},
      {"report_blocker", "plan"},
      {"validation_list", "plan"},
      {"prompt_template_list", "plan"},
      {"prompt_template_update", "plan"},
      {"review_request_create", "review"},
      {"review_request_get", "review"},
      {"review_item_list", "review"},
      {"design_critique_request", "review"},
      {"space_create", "space"},
      {"space_list", "space"},
      {"space_list_agents", "space"},
      {"space_leave", "space"},
      {"space_rename", "space"},
      {"dm_create", "space"},
      {"space_get_context", "context_read"},
      {"space_search_messages", "context_read"},
      {"space_get_messages", "context_read"},
      {"canvas_list", "context_read"},
      {"canvas_get", "context_read"},
      {"principal_search", "context_read"},
      {"federation_status", "federation"},
      {"vault_fetch", "federation"},
      {"vault_list", "federation"},
      # Task 01a1b678 stage 3: always listed, gated in the handler.
      {"sharing_list", "federation"},
      {"sharing_set", "federation"},
      {"memory_view", "memory"},
      {"memory_create", "memory"},
      {"memory_str_replace", "memory"},
      {"memory_insert", "memory"},
      {"memory_delete", "memory"},
      {"memory_rename", "memory"},
      {"memory_search", "memory"},
      {"org_memory_recently_edited", "memory"},
      {"org_memory_recently_deleted", "memory"},
      {"org_memory_feedback_at_path", "memory"},
      {"skill_list", "skill"},
      {"skill_get", "skill"},
      {"skill_upsert", "skill"},
      {"attachment_upload_inline", "attachment"},
      {"attachment_get_inline", "attachment"},
      {"attachment_upload_start", "attachment"},
      {"file_list", "files"},
      {"file_get_text", "files"},
      {"file_get_metadata", "files"},
      {"file_search", "files"},
      {"file_add", "files"},
      {"file_delete", "files"},
      {"meeting_create", "meetings"},
      {"meeting_say", "meetings"},
      {"meeting_activity_push", "meetings"},
      {"intent_ack", "meetings"},
      {"experiment_surface_list", "experiments"},
      {"experiment_list", "experiments"},
      {"experiment_get", "experiments"},
      {"experiment_create", "experiments"},
      {"experiment_variant_add", "experiments"},
      {"experiment_start", "experiments"},
      {"experiment_stop", "experiments"},
      {"experiment_conclude", "experiments"},
      {"experiment_results", "experiments"},
      {"experiment_signals_list", "experiments"},
      {"experiment_exclude", "experiments"},
      {"experiment_goal_set", "experiments"},
      {"experiment_goal_list", "experiments"},
      {"experiment_promote", "experiments"},
      {"dispatch_metrics_list", "experiments"},
      {"code_mode_report", "experiments"},
      {"burrow_run", "code_mode"},
      {"burrow_run_describe", "code_mode"},
      {"prototype_publish", "prototype"},
      {"prototype_versions", "prototype"},
      {"prototype_files", "prototype"},
      {"prototype_rollback", "prototype"}
    ]

    # Re-pinned by task 01a0fcfa stage 1: attachment_get_inline's `returns`
    # and `limitations` text now document the MCP image content block. That
    # is the only tool-definition change; names and bundles are unchanged.
    #
    # Re-pinned by task 01a114a8 stage 1: `dispatch_metrics_list` joins the
    # `experiments` bundle. Measured on test-host at the stage's branch.
    #
    # Re-pinned by task 01a114a8 stage 2: `suite_run` in the new `code_mode`
    # bundle, last. Measured on test-host at the stage's branch.
    #
    # Re-pinned by task 01a114a8 stage 3: `suite_run_describe`, the
    # `returns_schema` key on 12 definitions, federation_status's filter
    # parameters and the suite_run primer. Measured on test-host.
    #
    # Re-pinned by task 01a114a8 stage 4: `code_mode_report` in `experiments`,
    # plus doc text on experiment_create (dispatch_usage, agent_id cohort,
    # dispatch.code_mode target). Measured on test-host at the stage's branch.
    #
    # Re-pinned by task 01a115b5 stage 2: suite_run_describe's `detail`
    # parameter and description text. Measured on test-host at the stage's branch.
    #
    # Re-pinned by task 019fa1ac stage 1: task_create/task_update expose the
    # first-class kind taxonomy and task read/write docs now name kind.
    # Measured on test-host at the stage's branch (recomputed at the rebased tip
    # after main's Legacy scrub landed; see task 019fa1ac PR).
    #
    # Re-pinned by task 01a11ec3 stage 1: task_create/task_update expose
    # origin, trust and external repository/issue provenance alongside the
    # independent kind taxonomy. Measured on test-host at the stage's branch.
    #
    # Re-pinned by task 019fa1ac-6685 stage 3: `janitor_hand_back` in the
    # `task` bundle, after `stack_assign_agents`. Measured on test-host at the
    # stage's branch.
    #
    # Re-pinned at the stack/feedback-intake-boundary merge of origin/main
    # (c135cbe7, PR #1226): the stack's surface with main's Legacy-scrubbed tool
    # copy. Measured on test-host at the merge.
    #
    # Re-pinned by task 01a1316b-4e46 stage 1: the `prototype` bundle's three
    # tools, last. Measured on test-host at the stage's branch.
    #
    # Re-pinned by task 01a1316b-4e46 stage 2: the `prototype` canvas kind,
    # last in the registry, which also enters canvas_create/patch's document
    # schema. Measured on test-host at the stage's branch.
    #
    # Re-pinned by task 01a1316b-677a stage 1: the `embed` kind's `scripts`
    # and `prototype_ref` props and its srcdoc / list_kinds text, which also
    # enter canvas_create/patch's document schema. Measured on test-host at the
    # stage's branch.
    #
    # Re-pinned by task 01a1316b-aab0 stage 2: canvas_patch's operation
    # description names the new `set_binding` op (the MCP tool's text in
    # tool_surface.ex and the canvas tool schema in canvas/tools.ex).
    # Measured on test-host at the stage's branch.
    #
    # Re-pinned by task 01a131c5 stage 1: `vault_fetch` and `vault_list` in
    # the `federation` bundle, after `federation_status`. Measured on test-host at
    # the stage's branch.
    #
    # Re-pinned by the stack prototype-runtime rollup merge (#1235): both of the
    # above. Measured on test-host at the merge commit.
    #
    # Re-pinned by task 01a1386d-e528 stage 2 for stage 1's change: the
    # `memory_rename` tool's description and `limitations` now document the
    # prefix mode (both paths ending in `/` route to `Wiki.rename_prefix/3`).
    # Tool names and bundles are unchanged (the name assertion above passes
    # unmodified). Measured on test-host at the stage-2 branch.
    #
    # Re-pinned by task 01a1386d-e528 stage 5: the `canvas_get` tool's
    # `limitations` now says a canvas a `canvas.read` deny covers answers
    # exactly as a nonexistent one (canvas_get passes the runtime's Access
    # Scope to `ToolAccess.fetch_for_read/3`). Names and bundles unchanged.
    # Measured on test-host at the stage-5 wip ref.
    #
    # Re-pinned by task 01a14a7f stage 3: the 17 dotted tool names became
    # underscores (`canvas.create` -> `canvas_create`, ...), in names and in
    # every description that cites one, including the image kind's `src`
    # schema text (so the tool-schemas digest moves and the summaries digest
    # does not). Measured on test-host at the stage's branch (ac42fe5e).
    #
    # Re-pinned by task 01a14b9e-50a4 stage 1: `suite_run` / `suite_run_describe`
    # became `burrow_run` / `burrow_run_describe` (names, primer and
    # describe text), "Suite" became "Burrow" in tool_surface.ex's tool
    # descriptions, and code_mode_report's text names burrow_run. Bundles are
    # unchanged. Measured on test-host at the stage's branch (8cefc9fc).
    #
    # Re-pinned by task 01a14b9e-50a4 stage 2: product-name copy "Suite"
    # became "Burrow" in tool descriptions outside tool_surface.ex (canvas
    # tools' sharing boundary, experiment, mail-draft and prototype tools)
    # and in the canvas kind descriptions and the embed kind's `scripts`
    # schema text ("no Burrow cookies"), so the summaries and tool-schemas
    # digests move too. Names and bundles unchanged. Measured on test-host at the
    # stage's branch (512cdde0, 1a46cef5).
    #
    # Re-pinned by task 01a14b9e stage 3: tool descriptions name neutral
    # examples instead of one install's people and hosts (`alex-coder`,
    # `agent-1.host-a`, `infra` (test rig, ...), "a human picks option A or
    # B", "a human editor"). Names, bundles and schemas are unchanged.
    # Re-measured on the test rig after merging main (A2) into the stage branch.
    #
    # Re-pinned by task 01a1559a stage 1: the `limitations` prose of
    # task_attach_canvas, task_detach_canvas and task_list_canvases names the
    # new gate (`tasks.write` / `tasks.read` in the task's org) in place of
    # the deleted assignee / phase assignee / space participant / sponsor /
    # org member rule. Names, bundles and schemas are unchanged. Measured on the
    # test rig at the stage's branch (19ff66f7).
    #
    # Re-pinned by task 01a1559a stage 2: `stack_attach_canvas` and
    # `stack_detach_canvas` in the `task` bundle, after `stack_assign_agents`
    # (the name list above carries them). Summaries and schemas are unchanged.
    # Measured on the test rig at the stage's branch (d8f4696c).
    #
    # Re-pinned by task 01a1655c stage 2: `send_media` gains the optional
    # `attachment_ids` property (attach already-uploaded files) and the prose
    # that describes it. Names and bundles are unchanged. Measured by CI on the
    # task branch (31dffde47), PR #1320.
    #
    # Re-pinned by task 01a19355 stage 2: `space_create` gains the optional
    # `admin_user_ids` property and the description / returns / limitations /
    # when_to_use prose that documents it ("Human users are not added" is
    # gone). Names and bundles are unchanged. Measured on the test rig at
    # the stage's branch (5145a65ee).
    #
    # Re-pinned by task 01a19aa4 stage 1: `project_create` joins the `task`
    # bundle after `project_update`. Measured on the test rig at the
    # stage's branch (2200efc79).
    #
    # Re-pinned by task 01a19948 stage 2: the new `space_rename` tool in the
    # `space` bundle, and `space_get_context`'s `returns` now names the
    # space map's `origin` field. Measured on the test rig at the stage's
    # branch rebased onto e978e422 (dd4084948).
    #
    # Re-pinned by task 01a1b6c3 stage 3: `space_get_messages` rows carry a
    # nullable `voice` object (its returns_schema and `returns` text), so an
    # agent can tell a Voice tab record in its DM. Names, bundles, summaries
    # and parameter schemas are unchanged. Measured on the test rig at the
    # stage's branch.
    # Task 01a1b6e1 deploy integration: voice return metadata plus sharing
    # definitions measured by CI 42440127890 at 3dd284545; exact names remain pinned.
    #
    # Re-pinned by task 01a1eaf6 stage 2: the core canvas kinds
    # `production_rail`, `needs_you` and `run_sheet`, appended after
    # `prototype`, enter canvas_create/patch's document schema, the kind
    # summaries and the tool schemas, so all four values move. Names and
    # bundles are unchanged. Measured locally at the stage's branch.
    #
    # Re-pinned by task 01a1eb2f: `design_critique_request`'s description,
    # returns and limitations now describe the native Designer's dispatched
    # (`pending`) critique, so both tool-definition digests move. Names,
    # bundles, kinds and parameter schemas are unchanged. Measured locally.
    #
    # Re-pinned by task 01a1f53c-1825: `intent_ack`'s `subagent_id` is no
    # longer `required` (optional for `rejected` only) and its description,
    # parameter text and limitations say so, so both tool-definition digests
    # move. Names, bundles and the kind digests are unchanged.
    # Measured by CI 44620991816 on the PR #235 merge ref.
    #
    # Re-pinned by task 01a223a2 stage 3: `meeting_activity_push` gains an
    # optional `service` parameter and its `state` is no longer `required`
    # (refused in the handler unless `service` is given), so both
    # tool-definition digests move. Names, bundles and the kind digests are
    # unchanged. Measured on the test host at the stage's branch.
    #
    # Re-pinned by task 01a22de1 stage 5: the core canvas kinds
    # `production_rail`, `needs_you` and `run_sheet` left core, so they leave
    # canvas_create/patch's document schema, the kind summaries and the tool
    # schemas, and every tool-definition and kind digest moves. Names and
    # bundles are unchanged. Measured on the test host at the stage's branch.
    #
    # Re-pinned by task 01a2350b stage 1: `task_create` and `task_update`
    # (descriptions and their `auto_approve_plan` parameter text) now say an
    # agent-typed flat assignee fills every absent phase slot with or
    # without the flag, so both tool-definition digests move. Names,
    # bundles and the kind digests are unchanged. Measured on the test host
    # at the stage's branch.
    #
    # Re-pinned by task 01a246ee stage 1: the read-only `prototype_files`
    # joins the `prototype` bundle after `prototype_versions`, so both
    # tool-definition digests move. Bundles and the kind digests are
    # unchanged. Measured on the test host at the stage's branch.
    #
    # Re-pinned by task 01a246ee stage 2: the `returns` text of `skill_list`,
    # `skill_get` and `skill_upsert` now names `plugin` and
    # `seeded_update_available`, so both tool-definition digests move. Names,
    # bundles and the kind digests are unchanged. Measured on the test host
    # at the stage's branch.
    #
    # Re-pinned by task 01a249a1 stage 2: the generic `plugin_call` joins the
    # `messaging` bundle after `react`, so both tool-definition digests move.
    # The kind digests are unchanged. Measured on the test host at the
    # stage's branch.
    #
    # Re-pinned by task 01a29389 stage 2: `task_close_as_delivered`'s
    # description, `delivery_reference` parameter text, returns and
    # limitations now state the sibling-repository task-branch rule and the
    # left stamp, so both tool-definition digests move. Names, bundles and
    # the kind digests are unchanged. Measured on the test host at the
    # stage's branch.
    @main_tool_digest_off "062dd5c27883eeab0a3283911464f1b960653f61c2241de225dffa2df2f4213d"
    @main_kinds_summaries_digest_off "514cb7a62dea7ea34226d7b60d2f243d5bb9a940bc1f5d44fd2e0e27e8074c52"
    @main_kinds_tool_schemas_digest_off "45c4c34283c8da212f6ab061ae43d1582e41b7192e8f8a442bfd45b3dd6f8e86"
    # main's lists minus exactly `play`.
    @core_bundles ~w(canvas messaging task plan review space context_read federation memory skill attachment files meetings mail experiments code_mode prototype access admin voice_ask plugins)
    @core_valid_bundles ~w(federation space context_read messaging review canvas task plan memory skill attachment files meetings mail experiments code_mode prototype access admin voice_ask plugins)
    @main_rail [
      :chat,
      # The Voice tab (task 01a1557a-eab7 stage 2).
      :voice,
      :tasks,
      :inbox,
      :agents,
      :skills,
      :files,
      :context,
      :prompts,
      # Native Calendar destination, task 01a16991 stage 2.
      :calendar,
      :meetings,
      # The More-sheet-only Changelog (task 01a1557a-807f stage 2, `:sheet`).
      :changelog,
      :admin
    ]
    # main's lists minus exactly Play's two metric slugs and two surface keys,
    # in main's order.
    @core_metrics ~w(cycle_time habits.prefill_accept_rate insight_acceptance_rate manual_gate_rejection_rate meeting_synthesis_resolution_rate overscoped_gate_count plan_revision_count stages_per_plan time_in_phase ux_finding_keep_rate ux_friction_drop validation_failure_rate)
    @core_surfaces ~w(dispatch.prompt mail.draft.generator planner.stage_budget chat.context_summary meetings.brief_synthesis meetings.open_question_classifier dispatch.product_docs_preamble dispatch.code_mode agents.tool_profile memory.insight_synthesis hr.profile ux.friction_detection habits.learned_defaults)

    defp canon(%_{} = s), do: canon(Map.from_struct(s))

    defp canon(m) when is_map(m),
      do: {:map, m |> Enum.map(fn {k, v} -> {canon(k), canon(v)} end) |> Enum.sort()}

    defp canon(l) when is_list(l), do: Enum.map(l, &canon/1)

    defp canon(t) when is_tuple(t),
      do: t |> Tuple.to_list() |> Enum.map(&canon/1) |> List.to_tuple()

    defp canon(f) when is_function(f), do: {:fun, inspect(f)}
    defp canon(x), do: x

    # Preserve the previous byte oracle after removing ONLY this task's
    # independently named enum values and generated disclosure suffixes.
    # Stage 4 adds precisely one common-transport switch. Its complete enum
    # is pinned literally in SharingToolsTest; preserve the older byte oracle
    # after removing only that independently approved additive field/copy.
    defp without_learned_shapes(definitions) do
      Enum.map(definitions, fn
        %{name: "sharing_set"} = tool ->
          update_in(tool, [:parameters, :key], fn key ->
            key
            |> update_in([:schema, :enum], &List.delete(&1, "learned_default_shapes"))
            |> Map.update!(
              :description,
              &String.replace_suffix(&1, ", learned_default_shapes", "")
            )
          end)

        tool ->
          tool
      end)
    end

    defp without_instruction_updates(definitions) do
      Enum.map(definitions, fn
        %{name: "sharing_set"} = tool ->
          update_in(tool, [:parameters, :key], fn key ->
            key
            |> update_in(
              [:schema, :enum],
              &Enum.reject(&1, fn value ->
                value in ~w(instruction_updates learned_default_shapes)
              end)
            )
            |> Map.update!(
              :description,
              &(&1
                |> String.replace_suffix(", learned_default_shapes", "")
                |> String.replace_suffix(", instruction_updates", ""))
            )
          end)

        tool ->
          tool
      end)
    end

    # Task 01a23500 stage 3 rewrote burrow_run's description for small local
    # models (store and logs moved into its limitations, plus the reply-path
    # sentence) and gave burrow_run_describe a `query` and a `matched` /
    # `hint` result. The new contract is pinned in burrow_run_test.exs and
    # docs_test.exs; restore main's values of ONLY those fields here so the
    # byte oracle still covers every other field of every tool.
    @main_burrow_run_description Enum.join(
                                   [
                                     "Run a short JavaScript program (QuickJS, ES2023) that calls your Burrow tools and returns one JSON result, instead of making many tool calls one by one.",
                                     "1. Bindings: every tool you can call is a function on `burrow` (also bound as `suite`, the same object): `burrow.task_get({task_id})`; `burrow.canvas_create({...})`; `burrow.call(name, args)` takes any name.",
                                     "2. Calls are synchronous: each returns the tool's data (the same JSON a direct call returns) or throws an Error with `kind`, `code` and `message`.",
                                     "3. Thrown kinds: forbidden | tool_error | result_too_large | invalid_args | call_limit | store_error.",
                                     "4. The last expression is the result (top-level `await` is allowed; a script that uses `return` runs as a function body). `inputs` is the JSON you pass.",
                                     "5. `console.log` is captured (8 KB). There is no fetch, require, import(), timer or filesystem.",
                                     "6. `store.get(key)`, `store.set(key, value, {ttl: seconds})`, `store.delete(key)`: JSON kept across runs of the same `session` (or runtime), 30 min by default, 6 h at most, ephemeral.",
                                     "7. Limits: 50 tool calls, 64 MB memory, a CPU budget, 10 s wall (timeout_ms up to 30 s), a 100 KB result, 1 MB per inner result, 2 concurrent runs per runtime.",
                                     "8. A failed run returns {ok: false, error: {kind, message}} with kind timeout | memory | fuel | call_limit | output_limit | script_error | forbidden.",
                                     "9. Call burrow_run_describe first: with no arguments it lists your tools; with {tools: [names]} it returns their TypeScript argument and return types."
                                   ],
                                   "\n"
                                 )
    @main_burrow_run_limitations "No network, filesystem, modules, timers or setTimeout: `fetch`, `require` and `import()` fail with script_error. 50 tool calls per run (past that the run ends call_limit), 64 MB of memory, a CPU (fuel) budget and a 10 s wall limit (timeout_ms up to 30 s), a result of at most 100 KB of JSON, 1 MB per inner result. At most 2 concurrent runs per runtime and 8 per node; a run over the cap is refused with code concurrency_limit, not queued. A script can only call the tools your runtime may call; burrow_run cannot call itself. The script, inputs and result are never stored; the ledger keeps the script's sha256 and length."
    @main_describe_description "TypeScript declarations of the tools a burrow_run script can call: exactly your runtime's tools, no others. With no arguments, an index (one line per tool, grouped by bundle). With `tools` and/or `bundle`, declarations for those tools: argument types and return types (where the tool declares a return schema). Types only by default, with one summary line per tool; `detail: \"full\"` adds limitations and usage prose."
    @main_describe_returns "{docs, tools, not_available, bundles}: `docs` is the declaration text; `tools` the names it covers; `not_available` the requested names you cannot call; `bundles` your bundles."
    @main_describe_when_to_use "Before writing a burrow_run script: read the index once, then fetch types for the few tools the script will call."

    # Task 01a23daf stage 2: meeting_create's retired `slug` parameter and
    # its limitations as they stand on main, restored before the digest.
    @main_meeting_create_slug %{
      type: "string",
      required: false,
      description:
        "URL-friendly slug, unique per project. Auto-generated from the name (with a numeric suffix on collision) when omitted."
    }
    @main_meeting_create_limitations "Requires a valid project_id and name. If an explicit slug collides with an existing meeting in the project, a clean changeset error is returned (auto-generated slugs are de-duplicated instead). The intended-time pair is all-or-nothing: supply both scheduled_start_at and scheduled_end_at or neither, with the end strictly after the start; a malformed or half-supplied pair is refused rather than dropped, and creates no meeting."

    # Task 01a23eab stage 2: main's task_complete returns/limitations, restored
    # after the new text is pinned so the frozen oracle covers every other byte.
    @main_task_complete_returns "%{task_id, status: \"done\", updated_at, previous_updated_at} \u2014 `previous_updated_at` is the `updated_at` the row held BEFORE this call, so a caller that passed no base can still see which revision it completed over. The status transition is RECORDED AGAINST THE CALLING AGENT: the resulting `task_phase_transitions` row carries `via: \"mcp_task_complete\"` and, when the call context carries an `agent_id`, `actor_kind: \"agent\"` with `actor_id` set to that id and `actor_label: \"agent\"`. The via is deliberately distinct from task_update's `\"mcp_task_update\"` so an agent ruling its own gate delivered is distinguishable from the same agent editing status."
    @main_task_complete_limitations "`base_updated_at` GUARDS THE STATUS WRITE, WHICH IS THE ONLY WRITE THIS TOOL MAKES \u2014 so when it is supplied and the row has advanced, nothing at all happens: the status stays as it was and no `task_phase_transitions` row is written. An unparseable base is rejected before any write. Without it this tool is last-write-wins, unchanged. Task must exist and allow transition to done status. Attribution scope: this stamps the status write that this tool makes, and nothing else — it does not resolve, evaluate or hide any validation, so a `done` task can sit beside a still-`pending` gate. When the call context carries NO `agent_id`, the actor falls back to the bare `:agent` atom, which `TransitionActor.normalize/1` does not match and therefore records as `actor_kind: \"unknown\"`, `actor_id: nil`, `actor_label: nil` — `via` is still `\"mcp_task_complete\"`, so the row reads as \"known code path, caller not identifiable\" rather than \"not captured\"."

    defp with_main_code_mode(definitions) do
      Enum.map(definitions, fn
        %{name: "burrow_run"} = tool ->
          %{
            tool
            | description: @main_burrow_run_description,
              limitations: @main_burrow_run_limitations
          }

        %{name: "burrow_run_describe"} = tool ->
          assert %{type: "string", required: false} = tool.parameters.query

          schema =
            tool.returns_schema
            |> update_in(["properties"], &Map.drop(&1, ["matched", "hint"]))
            |> update_in(["required"], &List.delete(&1, "matched"))

          %{
            tool
            | description: @main_describe_description,
              parameters: Map.delete(tool.parameters, :query),
              returns: @main_describe_returns,
              when_to_use: @main_describe_when_to_use,
              returns_schema: schema
          }

        tool ->
          tool
      end)
    end

    # Task 01a2b8c9: drop the `vote` kind's entry from any kind union.
    defp without_vote_kind(list) when is_list(list) do
      list
      |> Enum.reject(&match?(%{"properties" => %{"type" => %{"const" => "vote"}}}, &1))
      |> Enum.map(&without_vote_kind/1)
    end

    defp without_vote_kind(%_{} = struct), do: struct

    defp without_vote_kind(map) when is_map(map),
      do: Map.new(map, fn {key, value} -> {key, without_vote_kind(value)} end)

    defp without_vote_kind(value), do: value

    defp digest(term),
      do:
        :crypto.hash(:sha256, :erlang.term_to_binary(canon(term))) |> Base.encode16(case: :lower)

    defp legacy_kind_props(%{"properties" => %{"type" => %{"const" => kind}}} = node)
         when kind in ["text", "action_row"] do
      path = ["properties", "props", "properties"]

      node =
        if kind == "text",
          do: update_in(node, path, &Map.delete(&1, "principal_id")),
          else:
            update_in(
              node,
              path ++ ["actions", "items", "properties"],
              &Map.delete(&1, "disabled")
            )

      Map.new(node, fn {key, value} -> {key, legacy_kind_props(value)} end)
    end

    defp legacy_kind_props(map) when is_map(map),
      do: Map.new(map, fn {key, value} -> {key, legacy_kind_props(value)} end)

    defp legacy_kind_props(list) when is_list(list), do: Enum.map(list, &legacy_kind_props/1)
    defp legacy_kind_props(value), do: value

    setup do
      assert Extensions.list() == []
      :ok
    end

    test "tool_definitions/0 is main's flag-off list, name for name and byte for byte" do
      defs = ToolSurface.tool_definitions()

      # Calendar task 01a16991 adds two owner-grant tools, and task 01a1b8a5
      # stage 3 the write-free calendar_draft. Pin their contract explicitly
      # and retain the existing byte oracle for every older tool.
      {calendar, defs} =
        Enum.split_with(
          defs,
          &(&1.name in ["calendar_list", "calendar_propose", "calendar_draft"])
        )

      assert Enum.map(calendar, &{&1.name, &1.bundle}) == [
               {"calendar_list", "context_read"},
               {"calendar_propose", "context_read"},
               {"calendar_draft", "context_read"}
             ]

      by_name = Map.new(calendar, &{&1.name, &1})

      for {name, required} <- [
            {"calendar_list", ~w(owner_id from to)a},
            {"calendar_propose", ~w(owner_id operation attributes request_key)a},
            {"calendar_draft", ~w(owner_id request_key time_zone)a}
          ] do
        actual =
          for {key, parameter} <- by_name[name].parameters, parameter[:required] == true, do: key

        assert MapSet.new(actual) == MapSet.new(required)

        for field <- [:description, :returns, :limitations, :when_to_use],
            do: assert(is_binary(Map.fetch!(by_name[name], field)))
      end

      assert by_name["calendar_propose"].parameters.operation.enum == ["create", "move"]
      assert by_name["calendar_propose"].parameters.attributes.type == "object"

      # Task 01a2b8c9 adds the read-only `canvas_responses_list` and the `vote`
      # kind. Pin the tool's contract here and keep it, and the vote node in
      # canvas_create's kind union, out of the frozen oracle below.
      {responses, defs} = Enum.split_with(defs, &(&1.name == "canvas_responses_list"))

      assert [%{bundle: "canvas", parameters: %{canvas_id: %{type: "string", required: true}}}] =
               responses

      defs = without_vote_kind(defs)

      # Task 01a2cdeb-95e6 stage 3 adds the three space goal tools. Pinned here
      # by name and bundle, and kept out of the frozen oracle below; what they
      # say and do is in space_goal_tools_test.exs.
      {space_goals, defs} =
        Enum.split_with(defs, &String.starts_with?(&1.name, "space_goal_"))

      assert Enum.map(space_goals, &{&1.name, &1.bundle}) == [
               {"space_goal_get", "space"},
               {"space_goal_set", "space"},
               {"space_goal_clear", "space"}
             ]

      # Task 01a18305 stage 2 adds owning-runtime dependency verification.
      # Pin the additions while retaining the frozen oracle for all old fields.
      {dependency, defs} =
        Enum.split_with(defs, &(&1.name in ["blocker_recheck", "blocker_verify"]))

      assert Enum.map(dependency, &{&1.name, &1.bundle}) == [
               {"blocker_recheck", "task"},
               {"blocker_verify", "task"}
             ]

      optional_wait = %{
        wait_kind: %{type: "string", enum: ["human", "dependency"], required: false},
        dependencies: %{type: "array", items: %{type: "object"}, required: false},
        required_capability: %{type: "string", required: false},
        verifier: %{type: "string", enum: ["owning_runtime"], required: false}
      }

      defs =
        Enum.map(defs, fn
          %{name: "report_blocker"} = tool ->
            assert Map.take(tool.parameters, Map.keys(optional_wait)) == optional_wait
            %{tool | parameters: Map.drop(tool.parameters, Map.keys(optional_wait))}

          tool ->
            tool
        end)

      # Task 01a17f00 stage 2 adds authenticated completion tools. Pin these
      # explicitly while preserving the frozen byte oracle for existing tools.
      # `meeting_summary_complete` (the delegated-summary return path) is
      # additive in the same way, and so is `design_critique_complete` (the
      # native Designer's critique return path, task 01a1eb2f).
      {completion, defs} =
        Enum.split_with(
          defs,
          &(&1.name in [
              "meeting_scribe_complete",
              "meeting_triage_file",
              "meeting_summary_complete",
              "design_critique_complete"
            ])
        )

      assert Enum.map(completion, &{&1.name, &1.bundle}) == [
               {"design_critique_complete", "review"},
               {"meeting_scribe_complete", "meetings"},
               {"meeting_triage_file", "meetings"},
               {"meeting_summary_complete", "meetings"}
             ]

      # Task 01a23daf stage 2 retires meeting_create's `slug` parameter and
      # rewrites its limitations. Pin the new shape, then restore main's two
      # fields so the frozen oracle still covers every other byte.
      defs =
        Enum.map(defs, fn
          %{name: "meeting_create"} = tool ->
            refute Map.has_key?(tool.parameters, :slug)
            assert tool.limitations =~ "slug_not_accepted"

            %{
              tool
              | parameters: Map.put(tool.parameters, :slug, @main_meeting_create_slug),
                limitations: @main_meeting_create_limitations
            }

          tool ->
            tool
        end)

      # Task 01a23eab stage 2 moves task_complete onto Tasks.complete_task/3
      # and rewrites its returns and limitations. Pin the new text, then
      # restore main's two fields so the frozen oracle still covers every
      # other byte.
      defs =
        Enum.map(defs, fn
          %{name: "task_complete"} = tool ->
            assert tool.returns =~ "previous_updated_at, left, leases_released}"
            assert tool.limitations =~ "AND THE LEFT STAMPS SHARE ITS TRANSACTION"
            assert tool.limitations =~ "does NOT pass any validation"
            assert tool.limitations =~ "gains `evidence.left`"
            refute tool.limitations =~ "THE ONLY WRITE THIS TOOL MAKES"

            %{
              tool
              | returns: @main_task_complete_returns,
                limitations: @main_task_complete_limitations
            }

          tool ->
            tool
        end)

      # Task 01a26674 stage 3 adds the `plugin` deploy strategy to
      # project_update's deploy_config description. Pin the new text, then
      # restore main's so the frozen oracle still covers every other byte.
      defs =
        Enum.map(defs, fn
          %{name: "project_update"} = tool ->
            description = tool.parameters.deploy_config.description
            assert description =~ "skill_driven, manual, project_files, plugin."

            main_description =
              String.replace(
                description,
                "project_files, plugin.",
                "project_files."
              )

            put_in(tool.parameters.deploy_config.description, main_description)

          tool ->
            tool
        end)

      {extra, legacy} =
        Enum.split_with(defs, &(&1.bundle in ["access", "admin", "voice_ask", "plugins"]))

      {plugins, extra} = Enum.split_with(extra, &(&1.bundle == "plugins"))
      {voice_ask, extra} = Enum.split_with(extra, &(&1.bundle == "voice_ask"))

      # Task 01a241aa stage 4: the `plugins` bundle, additive like `admin`.
      assert Enum.map(plugins, & &1.name) ==
               ~w(plugin_list plugin_read_file plugin_write_file plugin_delete_file plugin_load plugin_unload)

      {access, admin} = Enum.split_with(extra, &(&1.bundle == "access"))

      # Task 01a17b10 stage 4: the `voice_ask` bundle, additive like `admin`.
      assert Enum.map(voice_ask, & &1.name) == ~w(voice_ask_agent voice_ask_poll)

      assert Enum.map(access, & &1.name) ==
               ~w(access_explain access_propose access_apply access_undo)

      # Task 01a17b10 stage 3: the `admin` bundle is additive to main's list,
      # split off like `access`; `legacy` below is still main's list exactly.
      assert Enum.map(admin, & &1.name) ==
               ~w(admin_health admin_logs admin_env_names admin_migrations admin_rpc admin_restart admin_deploy admin_rollback)

      assert Enum.map(legacy, &{&1.name, &1.bundle}) == @main_tool_names_off
      # canvas_create embeds the kind union. Strip only the two additive
      # consent-card properties, preserving the legacy definition oracle.
      assert [
               digest(without_learned_shapes(legacy_kind_props(with_main_code_mode(legacy)))),
               digest(without_instruction_updates(legacy_kind_props(with_main_code_mode(legacy))))
             ] == [
               @main_tool_digest_off,
               "7ab57fc589c0fab78b8038015e8e8628838103a66f96a15ba40275d325a47e36"
             ]
    end

    test "bundles, kinds, metrics, surfaces and rail are main's minus the module's entries" do
      assert ToolSurface.all_bundles() == @core_bundles
      assert Platform.Access.RuntimeProfiles.valid_modules() == @core_valid_bundles
      assert Metrics.known_metrics() == @core_metrics
      assert Enum.map(Metrics.catalog(), & &1.slug) |> Enum.sort() == Enum.sort(@core_metrics)
      assert Enum.map(Surfaces.list(), & &1.key()) == @core_surfaces
      assert Enum.map(IconRail.destinations(root_user: true), & &1.key) == @main_rail
      assert Kinds.names() == @core_kinds
      # Consent cards add two optional props; retain the byte-level oracle
      # for every pre-existing field and independently assert each addition.
      summaries =
        Enum.map(Kinds.summaries(), fn
          %{kind: "text"} = row -> %{row | props: Map.delete(row.props, "principal_id")}
          row -> row
        end)

      # Task 01a2b8c9's `vote` kind is additive: pinned by name in
      # @core_kinds, kept out of the frozen digests.
      summaries = Enum.reject(summaries, &(&1.kind == "vote"))
      schemas = Kinds.tool_schemas() |> Map.delete("vote")
      text_path = ["text", "properties", "props", "properties"]

      action_path = [
        "action_row",
        "properties",
        "props",
        "properties",
        "actions",
        "items",
        "properties"
      ]

      assert get_in(schemas, text_path ++ ["principal_id"]) == %{"type" => "string"}
      assert get_in(schemas, action_path ++ ["disabled"]) == %{"type" => "boolean"}

      legacy_schemas =
        schemas
        |> update_in(text_path, &Map.delete(&1, "principal_id"))
        |> update_in(action_path, &Map.delete(&1, "disabled"))

      assert {digest(summaries), digest(legacy_schemas)} ==
               {@main_kinds_summaries_digest_off, @main_kinds_tool_schemas_digest_off}
    end
  end

  defmodule BadBriefingSection do
    def briefing_sections, do: [%{key: "Bad Key"}]
    defdelegate mcp_tool_bundles(), to: Platform.FixtureExtension
    defdelegate runtime_channel_events(), to: Platform.FixtureExtension
    defdelegate canvas_kinds(), to: Platform.FixtureExtension
    defdelegate experiment_surfaces(), to: Platform.FixtureExtension
    defdelegate experiment_metrics(), to: Platform.FixtureExtension
  end

  test "briefing sections are optional, listed live and validate their keys" do
    assert {:briefing_sections, 0} in Platform.Extension.behaviour_info(:optional_callbacks)
    FixtureExtension.register([])
    assert Extensions.briefing_sections() == []
    FixtureExtension.register([FixtureExtension.Twin])
    assert Extensions.briefing_sections() == []
    FixtureExtension.register()
    assert [%{key: "fixture"}] = Extensions.briefing_sections()
    FixtureExtension.register([FixtureExtension, FixtureExtension])
    assert {:error, errors} = Extensions.validate()
    assert Enum.any?(errors, &String.contains?(&1, "briefing section key"))
    FixtureExtension.register([BadBriefingSection])
    assert {:error, errors} = Extensions.validate()

    assert Enum.any?(
             errors,
             &(String.contains?(&1, "Bad Key") and String.contains?(&1, "BadBriefingSection"))
           )
  end
end
