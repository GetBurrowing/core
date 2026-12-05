defmodule Platform.Plugins.ToolsTest do
  @moduledoc """
  The `plugins` MCP bundle (`0065-runtime-plugins.md § 8. Authoring path and authority (stage 4)`):
  authority through `Access.can?/2` alone, the path rules, write and load
  round trips through the REAL loader, the swap-only-on-success rule seen
  through the tool, `last_changed_by`, and one audit row per call.

  Mutation probes this file is built to kill:

    1. replacing the `Access.can?` refusal in `Platform.Plugins.Tools.execute/3`
       with `false`: both "forbidden" tests fail (the call runs);
    2. dropping the `..` check in `Platform.Plugins.Files.check_path/1`:
       "path traversal is refused" fails (the file lands outside the folder).
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Accounts.User
  alias Platform.Agents.{AgentRuntime, Burrow}
  alias Platform.Audit.Event
  alias Platform.Federation.{PluginTools, ToolSurface}
  alias Platform.Plugins.{Loader, Registry}
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @all_tools ~w(plugin_list plugin_read_file plugin_write_file plugin_delete_file plugin_load plugin_unload)

  setup do
    root = Path.join(System.tmp_dir!(), "plugin-tools-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = Application.get_env(:platform, :plugins_dir)
    Application.put_env(:platform, :plugins_dir, root)
    before = Map.new(Registry.statuses(), &{&1.name, true})

    on_exit(fn ->
      for %{name: name} <- Registry.statuses(), not Map.has_key?(before, name) do
        Loader.unload(name)
        Registry.forget(name)
      end

      if previous,
        do: Application.put_env(:platform, :plugins_dir, previous),
        else: Application.delete_env(:platform, :plugins_dir)

      File.rm_rf!(root)
    end)

    owner = user!("owner")
    membership!(owner, "admin")
    {:ok, agent} = Burrow.ensure(owner.id, "claude_code")
    runtime = Repo.get!(AgentRuntime, agent.runtime_id)

    %{
      root: root,
      owner: owner,
      agent: agent,
      runtime: runtime,
      ctx: %{runtime_id: runtime.runtime_id}
    }
  end

  defp user!(label) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "plugin-tools-#{label}-#{n}@example.com",
      name: "Plugin tools #{label} #{n}",
      oidc_sub: "oidc-plugin-tools-#{label}-#{n}"
    })
  end

  defp membership!(user, role) do
    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: role
    })
    |> Repo.insert!()
  end

  defp rows(tool) do
    Repo.all(
      from(e in Event,
        where: e.event_type == "platform.plugins.call" and e.action == ^tool,
        order_by: [asc: e.id]
      )
    )
  end

  defp call(tool, args, ctx), do: ToolSurface.execute(tool, args, ctx)

  defp timed(fun) do
    started = System.monotonic_time(:millisecond)
    result = fun.()
    {System.monotonic_time(:millisecond) - started, result}
  end

  # After one changing call with a frozen and an answering peer: the frozen
  # peer was asked once (by the call itself), the answering peer got the
  # mark, and the broadcast came. The broadcast is the task's last step, so
  # once it has arrived no further ask can be on its way.
  defp assert_mark_once(frozen, answering, name, agent) do
    assert_receive {:asked, ^frozen, _first}, 5_000
    assert_receive {:peer_marked, ^answering, ^name, %{"agent_id" => agent_id}}, 5_000
    assert agent_id == agent.id
    assert_receive {:plugin_changed, ^name, :changed_by}, 5_000
    refute_received {:asked, ^frozen, _again}
  end

  # A plugin whose extension answers `version/0` with `version`.
  defp extension_source(camel, version) do
    """
    defmodule Plugins.#{camel}.Extension do
      @moduledoc false
      @behaviour Platform.Extension
      @impl true
      def version, do: "#{version}"
      @impl true
      def canvas_kinds, do: []
      @impl true
      def mcp_tool_bundles, do: []
      @impl true
      def runtime_channel_events, do: []
      @impl true
      def handle_runtime_event(_e, _r, _p), do: :ok
      @impl true
      def runtime_disconnected(_r), do: :ok
      @impl true
      def live_hooks, do: []
      @impl true
      def experiment_surfaces, do: []
      @impl true
      def experiment_metrics, do: %{}
      @impl true
      def migrations_path, do: nil
    end
    """
  end

  defp write!(ctx, name, path, content) do
    assert {:ok, _} =
             call(
               "plugin_write_file",
               %{"name" => name, "path" => path, "content" => content},
               ctx
             )
  end

  describe "the bundle" do
    test "is a valid module, declared, and every tool needs plugins.manage" do
      assert "plugins" in Platform.Access.RuntimeProfiles.valid_modules()
      assert "plugins" in ToolSurface.all_bundles()
      assert Platform.Access.Registry.undeclared_bundles() == []

      names = for t <- ToolSurface.list_tools(["plugins"]), do: t.name
      assert Enum.sort(names) == Enum.sort(@all_tools)
      assert Enum.sort(PluginTools.names()) == Enum.sort(@all_tools)

      for t <- @all_tools,
          do: assert(Platform.Access.ToolPermissions.for_tool(t) == "plugins.manage")

      assert Platform.Access.ToolPermissions.bundle_permissions("plugins") ==
               MapSet.new(["plugins.manage"])

      assert Platform.Access.Registry.bundle_permission("plugins") == "mcp.plugins"
    end

    test "plugin_load's description states that a failing load keeps the running version" do
      load = Enum.find(PluginTools.definitions(), &(&1.name == "plugin_load"))
      assert load.description =~ "keeps the previous version running"
    end

    test "every tool's limitations say plugins are on by default and name the off value" do
      for t <- PluginTools.definitions() do
        assert t.limitations =~ "on by default", t.name
        assert t.limitations =~ "PLATFORM_PLUGINS_DIR=off", t.name
        refute t.limitations =~ "PLATFORM_PLUGINS_DIR unset", t.name
      end
    end

    # Task 01a2445a stage 3: a node that left the cluster is omitted from
    # `nodes` / `peers`, so an agent must not read its absence as success.
    # The served description (what an agent reads) carries both the shared
    # limitations sentence and the per-tool returns note.
    test "the cross-node tools say a node that left the cluster is not listed and has not acted" do
      for name <- ~w(plugin_load plugin_unload plugin_write_file) do
        tool = Enum.find(PluginTools.definitions(), &(&1.name == name))
        served = Platform.Federation.ToolDoc.render_description(tool)

        assert served =~ "not listed", name
        assert served =~ "is not listed at all", name
        assert served =~ "has NOT acted", name
        assert served =~ "at its next boot", name
        assert tool.returns =~ "a node that left the cluster is not listed", name
      end
    end

    test "is reachable through code mode for a root-admin runtime", %{runtime: runtime} do
      {:ok, _} =
        Platform.Access.RuntimeProfiles.set_tool_profile(runtime, ["code_mode", "plugins"])

      names = Platform.CodeMode.Bindings.tool_names(Repo.get!(AgentRuntime, runtime.id))
      for t <- @all_tools, do: assert(t in names, t)
    end
  end

  describe "authority" do
    test "a runtime whose owner is not a root admin is refused, and the refusal is audited" do
      member = user!("member")
      membership!(member, "member")

      {:ok, _agent, rt} =
        Platform.Agents.NativeAgents.create(member.id, %{name: "Plain", harness: "claude_code"})

      # Give it the bundle: the owner cap, not the profile, must refuse.
      {:ok, _} =
        Platform.Access.RuntimeProfiles.set_tool_profile(Repo.get!(AgentRuntime, rt.id), [
          "plugins"
        ])

      ctx = %{runtime_id: rt.runtime_id}

      assert {:error, %{code: "forbidden"}} =
               call(
                 "plugin_write_file",
                 %{"name" => "x", "path" => "lib/x.ex", "content" => ""},
                 ctx
               )

      assert [%{metadata: %{"result" => "forbidden"}}] = rows("plugin_write_file")
      assert {:error, %{code: "forbidden"}} = call("plugin_list", %{}, ctx)
    end

    test "a root-admin runtime restricted below plugins.manage is refused", %{
      runtime: runtime,
      ctx: ctx,
      root: root
    } do
      profile = Platform.Access.RuntimeProfiles.get(runtime)

      profile
      |> Ecto.Changeset.change(restricted_permissions: %{"admin.use" => "all"})
      |> Repo.update!()

      assert {:error, %{code: "forbidden"}} =
               call(
                 "plugin_write_file",
                 %{"name" => "x", "path" => "lib/x.ex", "content" => ""},
                 ctx
               )

      refute File.exists?(Path.join(root, "x"))
      assert [%{metadata: %{"result" => "forbidden"}}] = rows("plugin_write_file")
    end
  end

  describe "paths" do
    test "path traversal, absolute paths and other extensions are refused", %{
      ctx: ctx,
      root: root
    } do
      for path <- ["../escape.ex", "lib/../../escape.ex", "/etc/escape.ex", "lib//x.ex", "./x.ex"] do
        assert {:error, %{code: "invalid_path"}} =
                 call(
                   "plugin_write_file",
                   %{"name" => "p", "path" => path, "content" => "x"},
                   ctx
                 ),
               path
      end

      assert {:error, %{code: "invalid_path"}} =
               call(
                 "plugin_write_file",
                 %{"name" => "p", "path" => "lib\\x.ex", "content" => ""},
                 ctx
               )

      assert {:error, %{code: "invalid_path"}} =
               call(
                 "plugin_write_file",
                 %{"name" => "p", "path" => "run.sh", "content" => ""},
                 ctx
               )

      assert {:error, %{code: "invalid_name"}} =
               call(
                 "plugin_write_file",
                 %{"name" => "Bad", "path" => "lib/x.ex", "content" => ""},
                 ctx
               )

      assert {:error, %{code: "invalid_name"}} =
               call(
                 "plugin_write_file",
                 %{"name" => "..", "path" => "lib/x.ex", "content" => ""},
                 ctx
               )

      refute File.exists?(Path.join(root, "escape.ex"))
      refute File.exists?(Path.join(Path.dirname(root), "escape.ex"))
      assert File.ls!(root) == []
    end

    test "a symbolic link anywhere on the way is refused", %{ctx: ctx, root: root} do
      outside =
        Path.join(System.tmp_dir!(), "plugin-outside-#{System.unique_integer([:positive])}")

      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "secret.ex"), "outside")
      on_exit(fn -> File.rm_rf!(outside) end)

      File.mkdir_p!(Path.join(root, "linked"))
      File.ln_s!(outside, Path.join([root, "linked", "lib"]))

      assert {:error, %{code: "invalid_path"}} =
               call("plugin_read_file", %{"name" => "linked", "path" => "lib/secret.ex"}, ctx)

      assert {:error, %{code: "invalid_path"}} =
               call(
                 "plugin_write_file",
                 %{"name" => "linked", "path" => "lib/new.ex", "content" => "x"},
                 ctx
               )

      refute File.exists?(Path.join(outside, "new.ex"))

      # The plugin folder itself may not be a link either.
      File.ln_s!(outside, Path.join(root, "whole"))

      assert {:error, %{code: "invalid_path"}} =
               call("plugin_read_file", %{"name" => "whole", "path" => "secret.ex"}, ctx)
    end

    test "a file and a plugin have size caps", %{ctx: ctx} do
      big = String.duplicate("a", Platform.Plugins.Files.max_file_bytes() + 1)

      assert {:error, %{code: "too_large"}} =
               call(
                 "plugin_write_file",
                 %{"name" => "big", "path" => "README.md", "content" => big},
                 ctx
               )

      chunk = String.duplicate("a", Platform.Plugins.Files.max_file_bytes())
      n = div(Platform.Plugins.Files.max_plugin_bytes(), byte_size(chunk))
      for i <- 1..n, do: write!(ctx, "big", "doc#{i}.md", chunk)

      assert {:error, %{code: "too_large"}} =
               call(
                 "plugin_write_file",
                 %{"name" => "big", "path" => "one-more.md", "content" => chunk},
                 ctx
               )

      # Replacing a file counts its new size, not both.
      write!(ctx, "big", "doc1.md", chunk)
    end

    test "read, write and delete round-trip inside the folder", %{ctx: ctx, root: root} do
      write!(ctx, "notes", "assets/plugin.css", ".notes { color: var(--color-base-content); }")
      assert File.read!(Path.join([root, "notes", "assets", "plugin.css"])) =~ ".notes"

      assert {:ok, %{content: ".notes" <> _}} =
               call("plugin_read_file", %{"name" => "notes", "path" => "assets/plugin.css"}, ctx)

      assert {:ok, %{deleted: true}} =
               call(
                 "plugin_delete_file",
                 %{"name" => "notes", "path" => "assets/plugin.css"},
                 ctx
               )

      assert {:error, %{code: "not_found"}} =
               call("plugin_read_file", %{"name" => "notes", "path" => "assets/plugin.css"}, ctx)
    end
  end

  describe "load" do
    test "write then load comes up on, and plugin_list shows it with who changed it", %{
      ctx: ctx,
      agent: agent,
      owner: owner
    } do
      write!(ctx, "greeter", "lib/greeter/extension.ex", extension_source("Greeter", "1.0.0"))

      assert {:ok, %{status: "on", reason: nil, errors: nil, version: "1.0.0"}} =
               call("plugin_load", %{"name" => "greeter"}, ctx)

      assert Registry.active_module("greeter") == Plugins.Greeter.Extension

      assert {:ok, %{enabled: true, plugins: plugins, total: total, has_more: false}} =
               call("plugin_list", %{}, ctx)

      assert total == length(plugins)
      greeter = Enum.find(plugins, &(&1.name == "greeter"))
      assert greeter.status == "on"
      assert greeter.version == "1.0.0"
      assert [%{path: "lib/greeter/extension.ex"}] = greeter.files
      assert greeter.last_changed_by["agent"] == agent.name
      assert greeter.last_changed_by["agent_id"] == agent.id
      assert greeter.last_changed_by["for"] == owner.name
      assert is_binary(greeter.last_changed_by["at"])

      assert {:ok, %{status: "off"}} = call("plugin_unload", %{"name" => "greeter"}, ctx)
      assert Registry.active_module("greeter") == nil
    end

    # Task 01a246e2 stage 1: switching a plugin off archives its background
    # spaces (kept, not deleted) and the result says how many.
    test "plugin_unload archives the plugin's background spaces and counts them", %{ctx: ctx} do
      for key <- ~w(doc-a doc-b doc-c),
          do: {:ok, _} = Platform.Plugins.Spaces.get_or_create("summaries", key)

      assert {:ok, %{status: "off", archived_spaces: 3}} =
               call("plugin_unload", %{"name" => "summaries"}, ctx)

      assert Platform.Plugins.Spaces.count("summaries") == 0

      assert %{spaces: archived} =
               Platform.Plugins.Spaces.list("summaries", archived: true)

      assert length(archived) == 3

      assert {:ok, %{archived_spaces: 0}} =
               call("plugin_unload", %{"name" => "summaries"}, ctx)
    end

    # Task 01a2445a stage 3: the mark of who changed a plugin goes to every
    # peer, then `{:plugin_changed, name, :changed_by}` is broadcast once so
    # an open admin page re-reads it (the loader's own broadcast came before
    # the mark landed). Since stage 4 both happen after the tool replies, in
    # a supervised task, so the test waits for them.
    test "a load gives the peers who changed it, then broadcasts changed_by", %{
      ctx: ctx,
      agent: agent
    } do
      test_pid = self()
      peer = :"peer@stand-in"

      Application.put_env(:platform, :plugins_peer_nodes, [peer])

      Application.put_env(:platform, :plugins_peer_rpc, fn
        ^peer, Loader, :peer_mark_changed, [name, by], _timeout ->
          send(test_pid, {:peer_marked, name, by})
          :ok

        ^peer, Loader, :call_peer_sync, _args, _timeout ->
          {:skipped, :no_files}

        ^peer, Platform.Plugins.Cluster, :local_file_presence, _args, _timeout ->
          :absent
      end)

      on_exit(fn ->
        Application.delete_env(:platform, :plugins_peer_nodes)
        Application.delete_env(:platform, :plugins_peer_rpc)
      end)

      :ok = Platform.Plugins.subscribe()

      write!(ctx, "marked", "lib/marked/extension.ex", extension_source("Marked", "1.0.0"))
      assert_receive {:peer_marked, "marked", %{"agent_id" => agent_id}}, 5_000
      assert agent_id == agent.id
      assert_receive {:plugin_changed, "marked", :changed_by}, 5_000

      assert {:ok, %{status: "on", nodes: nodes}} =
               call("plugin_load", %{"name" => "marked"}, ctx)

      assert nodes[to_string(peer)].outcome == "skipped"
      assert_receive {:peer_marked, "marked", %{"agent" => agent_name}}, 5_000
      assert agent_name == agent.name
      # The broadcast comes after the mark, from the same task, and once.
      assert_receive {:plugin_changed, "marked", :changed_by}, 5_000
      refute_received {:plugin_changed, "marked", :changed_by}

      assert {:ok, %{status: "off"}} = call("plugin_unload", %{"name" => "marked"}, ctx)
      assert_receive {:peer_marked, "marked", _by}, 5_000
      assert_receive {:plugin_changed, "marked", :changed_by}, 5_000
    end

    # Task 01a2445a stage 4: a frozen peer (still connected, never answers)
    # used to cost a load or unload two per-node timeouts, the second spent
    # marking who changed the plugin on the node the call had just reported
    # unreachable. The stand-in behaves as `:erpc.call/5` does for such a
    # node: it waits out the timeout it is given, then raises
    # `{:erpc, :timeout}`.
    test "a frozen peer costs a call one timeout and is asked once; the answering peer is marked",
         %{ctx: ctx, agent: agent} do
      test_pid = self()
      frozen = :"frozen@stand-in"
      answering = :"answering@stand-in"
      timeout = 500

      Application.put_env(:platform, :plugins_peer_nodes, [frozen, answering])
      Application.put_env(:platform, :plugins_peer_timeout_ms, timeout)

      Application.put_env(:platform, :plugins_peer_rpc, fn
        ^frozen, _module, fun, _args, t ->
          send(test_pid, {:asked, frozen, fun})
          Process.sleep(t)
          :erlang.error({:erpc, :timeout})

        ^answering, Loader, :peer_mark_changed, [name, by], _t ->
          send(test_pid, {:peer_marked, answering, name, by})
          :ok

        ^answering, Loader, :call_peer_sync, _args, _t ->
          {:skipped, :no_files}

        ^answering, Platform.Plugins.Cluster, :local_file_presence, _args, _t ->
          :absent
      end)

      on_exit(fn ->
        Application.delete_env(:platform, :plugins_peer_nodes)
        Application.delete_env(:platform, :plugins_peer_rpc)
        Application.delete_env(:platform, :plugins_peer_timeout_ms)
      end)

      :ok = Platform.Plugins.subscribe()
      frozen_label = to_string(frozen)

      # Write: the frozen peer is unreachable in `peers`, asked once.
      {write_ms, write_result} =
        timed(fn ->
          call(
            "plugin_write_file",
            %{
              "name" => "frozen",
              "path" => "lib/frozen/extension.ex",
              "content" => extension_source("Frozen", "1.0.0")
            },
            ctx
          )
        end)

      assert {:ok, %{peers: %{^frozen_label => "unreachable"}}} = write_result
      assert write_ms < 2 * timeout, "write took #{write_ms} ms (timeout #{timeout} ms)"
      assert_mark_once(frozen, answering, "frozen", agent)

      # Load: compiling the plugin is not timed; the frozen peer is still asked once.
      assert {:ok, %{status: "on", nodes: nodes}} =
               call("plugin_load", %{"name" => "frozen"}, ctx)

      assert nodes[frozen_label].outcome == "unreachable"
      assert nodes[to_string(answering)].outcome == "skipped"
      assert_mark_once(frozen, answering, "frozen", agent)

      # Unload: timed, as in the failed review case.
      {unload_ms, unload_result} =
        timed(fn -> call("plugin_unload", %{"name" => "frozen"}, ctx) end)

      assert {:ok, %{status: "off", nodes: off}} = unload_result
      assert off[frozen_label].outcome == "unreachable"
      assert unload_ms < 2 * timeout, "unload took #{unload_ms} ms (timeout #{timeout} ms)"
      assert_mark_once(frozen, answering, "frozen", agent)
    end

    test "a plugin only written, never loaded, lists as Not loaded yet with who wrote it", %{
      ctx: ctx,
      agent: agent
    } do
      write!(ctx, "draft", "lib/draft/extension.ex", extension_source("Draft", "0.1.0"))
      assert {:ok, %{plugins: plugins}} = call("plugin_list", %{}, ctx)
      draft = Enum.find(plugins, &(&1.name == "draft"))
      assert draft.status == "off"
      assert draft.reason == "Not loaded yet"
      assert draft.last_changed_by["agent"] == agent.name
    end

    test "broken source comes back off with the error text, paths relative", %{
      ctx: ctx,
      root: root
    } do
      write!(
        ctx,
        "broken",
        "lib/broken/extension.ex",
        "defmodule Plugins.Broken.Extension do\n  def x(, do: 1\nend\n"
      )

      assert {:ok, %{status: "off", reason: reason, errors: errors, previous_version_kept: false}} =
               call("plugin_load", %{"name" => "broken"}, ctx)

      assert reason == "Failed to compile"
      assert errors =~ "lib/broken/extension.ex"
      refute errors =~ root
      # The compiler's full diagnostic, snippet included, as the admin page shows it.
      assert errors =~ "def x(, do: 1"
      assert length(String.split(errors, "\n")) > 3

      assert [%{metadata: %{"result" => "load_failed", "detail" => "Failed to compile"}}] =
               rows("plugin_load")
    end

    test "a failed reload keeps the running version on", %{ctx: ctx} do
      write!(ctx, "steady", "lib/steady/extension.ex", extension_source("Steady", "1.0.0"))
      assert {:ok, %{status: "on"}} = call("plugin_load", %{"name" => "steady"}, ctx)

      write!(ctx, "steady", "lib/steady/extension.ex", "defmodule Plugins.Steady.Extension do\n")

      assert {:ok,
              %{
                status: "on",
                previous_version_kept: true,
                reason: "Failed to compile",
                errors: errors,
                version: "1.0.0"
              }} = call("plugin_load", %{"name" => "steady"}, ctx)

      assert errors =~ "lib/steady/extension.ex"
      assert Registry.active_module("steady") == Plugins.Steady.Extension
      assert apply(Registry.active_module("steady"), :version, []) == "1.0.0"

      assert {:ok, %{plugins: plugins}} = call("plugin_list", %{}, ctx)
      steady = Enum.find(plugins, &(&1.name == "steady"))
      assert steady.status == "on"
      assert %{reason: "Failed to compile"} = steady.last_error
    end

    test "loading a plugin with no folder is not_found", %{ctx: ctx} do
      assert {:error, %{code: "not_found"}} = call("plugin_load", %{"name" => "ghost"}, ctx)
      assert Registry.status("ghost") == nil
    end
  end

  describe "every node" do
    # A second node stood in for as in Platform.Plugins.ClusterTest: the real
    # peer-side functions against a second loader with its own directory and
    # registry scope.
    setup %{root: root} do
      peer_dir = root <> "-peer"
      File.mkdir_p!(peer_dir)

      peer_loader =
        start_supervised!(
          {Loader, [name: nil, dir: peer_dir, registry_scope: :tools_test_peer]},
          id: :tools_test_peer_loader
        )

      Application.put_env(:platform, :plugins_peer_nodes, [:"peer@stand-in"])

      Application.put_env(:platform, :plugins_peer_rpc, fn
        :"peer@stand-in", Loader, :call_peer_sync, args, _t ->
          apply(Loader, :call_peer_sync, args ++ [[server: peer_loader]])

        :"peer@stand-in", Platform.Plugins.Cluster, :local_file_presence, args, _t ->
          apply(Platform.Plugins.Cluster, :local_file_presence, args ++ [peer_dir])
      end)

      on_exit(fn ->
        Application.delete_env(:platform, :plugins_peer_nodes)
        Application.delete_env(:platform, :plugins_peer_rpc)
        Registry.with_scope(:tools_test_peer, fn -> Registry.forget("shared") end)
        File.rm_rf!(peer_dir)
      end)

      %{peer_dir: peer_dir}
    end

    test "write reports which peers see the file; load and unload report every node", %{
      ctx: ctx,
      root: root,
      peer_dir: peer_dir
    } do
      source = extension_source("Shared", "1.0.0")
      path = "lib/shared/extension.ex"

      assert {:ok, %{peers: %{"peer@stand-in" => "absent"}}} =
               call(
                 "plugin_write_file",
                 %{"name" => "shared", "path" => path, "content" => source},
                 ctx
               )

      # The other node's folder gets the files (a shared folder would have them already).
      File.cp_r!(Path.join(root, "shared"), Path.join(peer_dir, "shared"))

      assert {:ok, %{peers: %{"peer@stand-in" => "present"}}} =
               call(
                 "plugin_write_file",
                 %{"name" => "shared", "path" => path, "content" => source},
                 ctx
               )

      local = to_string(node())

      assert {:ok, %{status: "on", nodes: nodes}} =
               call("plugin_load", %{"name" => "shared"}, ctx)

      assert nodes[local] == %{outcome: "on", version: "1.0.0", local: true}
      assert nodes["peer@stand-in"] == %{outcome: "on", version: "1.0.0", local: false}

      assert {:ok, %{nodes: again}} = call("plugin_load", %{"name" => "shared"}, ctx)

      assert again["peer@stand-in"] == %{
               outcome: "unchanged",
               reason: "same_fingerprint",
               local: false
             }

      assert {:ok, %{status: "off", nodes: off}} =
               call("plugin_unload", %{"name" => "shared"}, ctx)

      assert %{outcome: "off", reason: "Switched off", local: true} = off[local]
      assert %{outcome: "off", reason: "Switched off", local: false} = off["peer@stand-in"]

      assert Registry.with_scope(:tools_test_peer, fn -> Registry.active_module("shared") end) ==
               nil
    end
  end

  describe "plugins off" do
    test "every tool but plugin_list refuses, and plugin_list says off", %{ctx: ctx} do
      Application.delete_env(:platform, :plugins_dir)

      assert {:ok, %{enabled: false, plugins: [], env_var: "PLATFORM_PLUGINS_DIR"}} =
               call("plugin_list", %{}, ctx)

      for {tool, args} <- [
            {"plugin_write_file", %{"name" => "a", "path" => "lib/a.ex", "content" => ""}},
            {"plugin_read_file", %{"name" => "a", "path" => "lib/a.ex"}},
            {"plugin_delete_file", %{"name" => "a", "path" => "lib/a.ex"}},
            {"plugin_load", %{"name" => "a"}},
            {"plugin_unload", %{"name" => "a"}}
          ] do
        assert {:error, %{code: "plugins_off"}} = call(tool, args, ctx), tool
      end
    end
  end

  describe "PLATFORM_PLUGINS_DIR=off and the default directory" do
    setup do
      previous_default = Application.fetch_env(:platform, :plugins_default_dir)

      on_exit(fn ->
        case previous_default do
          {:ok, value} -> Application.put_env(:platform, :plugins_default_dir, value)
          :error -> Application.delete_env(:platform, :plugins_default_dir)
        end
      end)

      :ok
    end

    test "off: every tool but plugin_list refuses naming the setting, never a path",
         %{ctx: ctx, root: root} do
      Application.put_env(:platform, :plugins_default_dir, root)
      Application.put_env(:platform, :plugins_dir, " OFF ")

      assert {:ok, %{enabled: false, plugins: [], env_var: "PLATFORM_PLUGINS_DIR"}} =
               call("plugin_list", %{}, ctx)

      for {tool, args} <- [
            {"plugin_write_file", %{"name" => "a", "path" => "lib/a.ex", "content" => ""}},
            {"plugin_read_file", %{"name" => "a", "path" => "lib/a.ex"}},
            {"plugin_delete_file", %{"name" => "a", "path" => "lib/a.ex"}},
            {"plugin_load", %{"name" => "a"}},
            {"plugin_unload", %{"name" => "a"}}
          ] do
        assert {:error, %{code: "plugins_off"} = error} = call(tool, args, ctx), tool

        text = inspect(error)

        assert text =~
                 "runtime plugins are off on this install: PLATFORM_PLUGINS_DIR is set to off",
               tool

        refute text =~ root, tool
      end

      refute File.exists?(Path.join(root, "a"))
    end

    test "unset with a default: plugins are on at the default, which starts empty",
         %{ctx: ctx, root: root} do
      dir = Path.join(root, "default-plugins")
      Application.put_env(:platform, :plugins_default_dir, dir)
      Application.delete_env(:platform, :plugins_dir)

      assert {:ok, %{enabled: true, plugins: []}} = call("plugin_list", %{}, ctx)

      assert {:ok, _} =
               call(
                 "plugin_write_file",
                 %{"name" => "a", "path" => "lib/a.ex", "content" => "# a"},
                 ctx
               )

      assert File.regular?(Path.join([dir, "a", "lib", "a.ex"]))
    end

    test "unset with an uncreatable default: plugin_list is empty, writes refuse with the reason",
         %{ctx: ctx, root: root} do
      blocker = Path.join(root, "not-a-folder")
      File.write!(blocker, "")
      Application.put_env(:platform, :plugins_default_dir, Path.join(blocker, "plugins"))
      Application.delete_env(:platform, :plugins_dir)

      assert {:ok, %{enabled: true, plugins: []}} = call("plugin_list", %{}, ctx)

      assert {:error, error} =
               call(
                 "plugin_write_file",
                 %{"name" => "a", "path" => "lib/a.ex", "content" => "# a"},
                 ctx
               )

      assert inspect(error) =~ "could not create the plugins folder: not a directory"
      refute inspect(error) =~ "could not create a folder"
      refute inspect(error) =~ blocker
    end
  end

  describe "audit" do
    test "every tool writes exactly one row with actor, plugin, redacted args and result", %{
      ctx: ctx,
      agent: agent,
      owner: owner
    } do
      source = extension_source("Audited", "1.0.0")

      calls = [
        {"plugin_list", %{}},
        {"plugin_write_file",
         %{"name" => "audited", "path" => "lib/audited/extension.ex", "content" => source}},
        {"plugin_read_file", %{"name" => "audited", "path" => "lib/audited/extension.ex"}},
        {"plugin_load", %{"name" => "audited"}},
        {"plugin_unload", %{"name" => "audited"}},
        {"plugin_delete_file", %{"name" => "audited", "path" => "lib/audited/extension.ex"}}
      ]

      for {tool, args} <- calls do
        assert {:ok, _} = call(tool, args, ctx), tool
        assert [row] = rows(tool), tool
        assert row.actor_type == "agent"
        assert row.actor_id == agent.id
        assert row.resource_type == "plugin_tool"
        assert row.resource_id == (args["name"] || tool)
        assert row.metadata["tool"] == tool
        assert row.metadata["owner_id"] == owner.id
        assert row.metadata["result"] == "ok"
        assert is_binary(row.metadata["at"])
      end

      [write] = rows("plugin_write_file")
      refute inspect(write.metadata) =~ "defmodule"
      assert write.metadata["args"]["content"]["bytes"] == byte_size(source)

      assert write.metadata["args"]["content"]["sha256"] ==
               Base.encode16(:crypto.hash(:sha256, source), case: :lower)
    end

    test "a refused path still writes its row", %{ctx: ctx} do
      assert {:error, _} =
               call("plugin_read_file", %{"name" => "a", "path" => "../x.ex"}, ctx)

      assert [%{metadata: %{"result" => "error"}}] = rows("plugin_read_file")
    end
  end

  describe "the seeded skill" do
    test "seed_defaults inserts 'Writing a runtime plugin' once, with the module's body" do
      slug = "writing-a-runtime-plugin"

      count = fn ->
        Repo.aggregate(from(s in Platform.Skills.Skill, where: s.slug == ^slug), :count)
      end

      # The migration may already have seeded it on this database.
      Repo.delete_all(from(s in Platform.Skills.Skill, where: s.slug == ^slug))
      assert count.() == 0

      :ok = Platform.Skills.seed_defaults()
      assert count.() == 1
      :ok = Platform.Skills.seed_defaults()
      assert count.() == 1

      skill = Platform.Skills.get_skill_by_slug(slug)
      assert skill.name == "Writing a runtime plugin"
      assert skill.content == Platform.Plugins.Skill.body()
    end
  end
end
