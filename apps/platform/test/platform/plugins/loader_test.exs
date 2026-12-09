defmodule Platform.Plugins.LoaderTest do
  @moduledoc """
  The runtime plugin loader and its failure rule (ADR 0065, task 01a241aa
  stage 1). Every case loads real plugin directories through the real
  compiler; fixtures are generic (`test/fixtures/plugins/`).

  Mutation probes this file is built to kill:

    1. removing the rescue around the compile step: "a compiler that
       raises switches the plugin off as Failed to compile" fails (the raise
       reaches the outer guard, whose reason is "Failed to load");
    2. skipping the namespace pre-scan: "a module outside the namespace is
       refused before compiling" fails (the core module's bytecode changes
       and the plugin comes up on);
    3. (task 01a2445a stage 3) `Loader.peer_mark_changed/3` creating a
       status for a plugin this boot has not seen (as `mark_changed/2`
       does): "an unseen name leaves no status and does not touch the
       store" fails.
  """

  use ExUnit.Case, async: false

  # `Platform.Plugins` is deliberately NOT aliased: `Plugins.Counter...`
  # below must name the plugin namespace, not `Platform.Plugins.Counter...`.
  alias Platform.Extensions
  alias Platform.FixtureExtension
  alias Platform.Plugins.{Config, Contract, Loader, Registry}
  alias Platform.Plugins.Loader.Checks

  @fixtures Path.expand("../../fixtures/plugins", __DIR__)

  defmodule RaisingCompiler do
    @moduledoc false
    # Compiles for real, so the plugin's modules ARE loaded, then raises:
    # the loader must purge them and switch the plugin off.
    def compile(files, opts) do
      {:ok, _modules, _} = Kernel.ParallelCompiler.compile(files, opts)
      raise "compiler crashed on purpose"
    end
  end

  defmodule Declares do
    @moduledoc false
    # Answers whatever declarations the test put in its process dictionary.
    def plugin_tools, do: Process.get(:declared_tools)
  end

  setup do
    root = Path.join(System.tmp_dir!(), "plugins-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    before = Map.new(Registry.statuses(), &{&1.name, true})

    on_exit(fn ->
      for %{name: name} <- Registry.statuses(), not Map.has_key?(before, name) do
        Loader.unload(name)
        Registry.forget(name)
      end

      Application.delete_env(:platform, :plugins_compiler)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp copy_fixture(root, name, as \\ nil) do
    File.cp_r!(Path.join(@fixtures, name), Path.join(root, as || name))
  end

  defp write_plugin(root, name, files) do
    for {path, source} <- files do
      full = Path.join([root, name, path])
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, source)
    end
  end

  defp loaded?(module), do: :code.is_loaded(module) != false

  describe "a good plugin" do
    test "loads, joins Extensions.list/0, rail_items/0 and live pages, and starts its process",
         %{root: root} do
      copy_fixture(root, "counter")

      assert Loader.load_all(root) == [{"counter", :on}]

      assert Plugins.Counter.Extension in Extensions.list()
      assert Plugins.Counter.Extension in Registry.active()
      assert Enum.any?(Extensions.rail_items(), &(&1.key == :counter))
      assert %{live_view: Plugins.Counter.Page} = Extensions.live_page_for("counter")

      status = Registry.status("counter")
      assert status.status == :on
      assert status.version == "1.0.0"
      assert status.reason == nil
      assert status.core_commit == Platform.BuildInfo.commit()
      assert %DateTime{} = status.loaded_at

      pid = Registry.children_pid("counter")
      assert is_pid(pid) and Process.alive?(pid)
      assert [{_, agent, :worker, _}] = Supervisor.which_children(pid)
      assert Agent.get(agent, & &1) == 0
    end

    test "built-in modules stay first and validate/0 still checks only them" do
      FixtureExtension.register()
      assert Extensions.builtins() == [FixtureExtension]
      assert hd(Extensions.list()) == FixtureExtension
      assert Extensions.validate() == :ok
      assert Extensions.validate() == Extensions.validate(Extensions.builtins())
    end
  end

  describe "the failure rule" do
    test "a syntax error switches only that plugin off, with a path relative to its folder",
         %{root: root} do
      FixtureExtension.register()
      copy_fixture(root, "counter")

      write_plugin(root, "broken", %{
        "lib/broken.ex" => "defmodule Plugins.Broken.Extension do\n  def x, do: 1\n"
      })

      assert Loader.load_all(root) == [{"broken", :off}, {"counter", :on}]

      status = Registry.status("broken")
      assert status.status == :off
      assert status.reason == "Failed to compile"
      assert status.error =~ "lib/broken.ex:"
      refute status.error =~ root
      refute status.error =~ System.tmp_dir!()

      # The compiler's whole diagnostic, not one summary line: the message,
      # the source snippet and its markers, every path relative.
      assert status.error =~ "missing terminator: end"
      assert status.error =~ "unclosed delimiter"
      assert status.error =~ "def x, do: 1"
      assert length(String.split(status.error, "\n")) > 3
      refute status.error =~ ~r{(^|[\s(])/}m

      # Other plugins and the built-ins are untouched.
      assert FixtureExtension in Extensions.list()
      assert Plugins.Counter.Extension in Extensions.list()
      refute Enum.any?(Extensions.list(), &(inspect(&1) =~ "Broken"))
    end

    test "a compile error reported by the compiler switches the plugin off and purges it",
         %{root: root} do
      write_plugin(root, "halfway", %{
        "lib/a_good.ex" => "defmodule Plugins.Halfway.Good do\n  def ok, do: :ok\nend\n",
        "lib/b_bad.ex" => "defmodule Plugins.Halfway.Bad do\n  def x, do: undefined_thing\nend\n"
      })

      assert Loader.load_all(root) == [{"halfway", :off}]
      status = Registry.status("halfway")
      assert status.reason == "Failed to compile"
      assert status.error =~ "lib/b_bad.ex:2"
      assert status.error =~ "undefined_thing"
      refute status.error =~ root
      refute loaded?(Plugins.Halfway.Good)
      refute loaded?(Plugins.Halfway.Bad)
    end

    test "a compiler that raises switches the plugin off as Failed to compile", %{root: root} do
      copy_fixture(root, "counter")
      Application.put_env(:platform, :plugins_compiler, RaisingCompiler)

      assert Loader.load_all(root) == [{"counter", :off}]
      status = Registry.status("counter")
      assert status.reason == "Failed to compile"
      assert status.error =~ "compiler crashed on purpose"
      refute Plugins.Counter.Extension in Extensions.list()
      # It compiled before raising; the loader purged what it loaded.
      refute loaded?(Plugins.Counter.Extension)
      refute loaded?(Plugins.Counter.Page)
    end

    test "a plugin claiming a core tool name is off: Name clashes with core", %{root: root} do
      copy_fixture(root, "clash")
      assert "skill_list" in Platform.Federation.ToolSurface.reserved_tool_names()

      assert Loader.load_all(root) == [{"clash", :off}]
      status = Registry.status("clash")
      assert status.reason == "Name clashes with core"
      assert status.error =~ ~s("skill_list")
      refute Plugins.Clash.Extension in Extensions.list()
      refute loaded?(Plugins.Clash.Extension)
    end

    test "a plugin clashing with another plugin names that plugin", %{root: root} do
      copy_fixture(root, "counter")

      write_plugin(root, "twin", %{
        "lib/twin.ex" =>
          File.read!(Path.join(@fixtures, "counter/lib/counter/extension.ex"))
          |> String.replace("Plugins.Counter.Extension", "Plugins.Twin.Extension")
          |> String.replace("Plugins.Counter.Page", "Plugins.Twin.Page")
          |> String.replace("key: :counter", "key: :twin")
          |> String.replace("def children, do: [{Agent, fn -> 0 end}]", "def children, do: []")
      })

      assert Loader.load_all(root) == [{"counter", :on}, {"twin", :off}]
      assert Registry.status("twin").reason == "Name clashes with counter"
      assert Registry.status("twin").error =~ ~s(live page prefix "counter")
    end

    test "a raising children/0 is off: Crashed while starting, and purged", %{root: root} do
      copy_fixture(root, "crashing")

      assert Loader.load_all(root) == [{"crashing", :off}]
      status = Registry.status("crashing")
      assert status.reason == "Crashed while starting"
      assert status.error =~ "crashing on purpose"
      refute Plugins.Crashing.Extension in Extensions.list()
      refute loaded?(Plugins.Crashing.Extension)
      assert Registry.children_pid("crashing") == nil
    end

    test "a module outside the namespace is refused before compiling", %{root: root} do
      copy_fixture(root, "outside")
      md5 = Platform.Extensions.module_info(:md5)

      assert Loader.load_all(root) == [{"outside", :off}]
      status = Registry.status("outside")
      assert status.reason == "Module outside namespace"
      assert status.error =~ "lib/outside.ex:"
      assert status.error =~ "Platform.Extensions is outside Plugins.Outside"

      # Nothing was compiled: neither the plugin nor the core module it named.
      refute loaded?(Plugins.Outside.Extension)
      assert Platform.Extensions.module_info(:md5) == md5
      assert function_exported?(Platform.Extensions, :validate, 1)
    end

    test "an invalid directory name is off without reading it", %{root: root} do
      copy_fixture(root, "counter", "Bad-Name")

      assert Loader.load_all(root) == [{"Bad-Name", :off}]
      assert Registry.status("Bad-Name").reason == "Invalid name"
      refute loaded?(Plugins.Counter.Extension)
    end

    test "a build-time callback or a missing callback is off", %{root: root} do
      source = File.read!(Path.join(@fixtures, "crashing/lib/crashing.ex"))

      write_plugin(root, "assets", %{
        "lib/x.ex" =>
          source
          |> String.replace("Plugins.Crashing", "Plugins.Assets")
          |> String.replace(
            ~s[def children, do: raise("crashing on purpose")],
            "def assets, do: %{}"
          )
      })

      write_plugin(root, "partial", %{
        "lib/x.ex" =>
          "defmodule Plugins.Partial.Extension do\n  @behaviour Platform.Extension\n  def canvas_kinds, do: []\nend\n"
      })

      assert Loader.load_all(root) == [{"assets", :off}, {"partial", :off}]
      assert Registry.status("assets").reason == "Uses a build-time callback"
      assert Registry.status("partial").reason == "Missing callbacks"
      assert Registry.status("partial").error =~ "mcp_tool_bundles/0"
    end
  end

  describe "plugins off" do
    test "an unset or empty directory reads nothing and records nothing" do
      before = Registry.statuses()
      previous = Application.get_env(:platform, :plugins_dir)

      try do
        Application.delete_env(:platform, :plugins_dir)
        assert Config.plugins_dir() == nil
        refute Config.enabled?()
        Application.put_env(:platform, :plugins_dir, "")
        assert Config.plugins_dir() == nil
      after
        if previous,
          do: Application.put_env(:platform, :plugins_dir, previous),
          else: Application.delete_env(:platform, :plugins_dir)
      end

      assert Loader.load_all(nil) == []
      assert Loader.load_all("") == []
      assert {:ok, _} = Loader.init(dir: nil)
      assert Registry.statuses() == before
      assert Config.env_var() == "PLATFORM_PLUGINS_DIR"
    end
  end

  describe "the plugins directory at boot" do
    # A fresh install has no plugins directory; a broken data volume cannot
    # make one. Neither may raise or stop the boot, and the folder starts
    # EMPTY: nothing is created inside it.
    test "a missing directory is created, left empty, and loads nothing", %{root: root} do
      dir = Path.join(root, "plugins")
      refute File.exists?(dir)

      log = ExUnit.CaptureLog.capture_log(fn -> assert Loader.load_all(dir) == [] end)

      assert File.dir?(dir)
      assert File.ls!(dir) == []
      refute log =~ "[Plugins]"
    end

    test "a missing parent is created too", %{root: root} do
      dir = Path.join([root, "platform", "plugins"])
      assert Loader.load_all(dir) == []
      assert File.dir?(dir)
    end

    # Uses a regular file where the parent folder should be, so mkdir fails
    # with :enotdir for every user, root included (root ignores chmod 0500,
    # which would make a permissions-based version of this test vacuous).
    test "a directory that cannot be created loads nothing, warns once, and never raises",
         %{root: root} do
      blocker = Path.join(root, "platform")
      File.write!(blocker, "")
      dir = Path.join(blocker, "plugins")

      log = ExUnit.CaptureLog.capture_log(fn -> assert Loader.load_all(dir) == [] end)

      assert length(Regex.scan(~r/\[Plugins\]/, log)) == 1
      assert log =~ "cannot create the plugins directory"
      assert log =~ "enotdir"
      refute log =~ root
      {result, _log} = ExUnit.CaptureLog.with_log(fn -> Loader.init(dir: dir) end)
      assert {:ok, _} = result
    end

    test "a read-only or forbidden data volume loads nothing and names the reason",
         %{root: root} do
      dir = Path.join(root, "plugins")

      for reason <- [:erofs, :eacces] do
        log =
          ExUnit.CaptureLog.capture_log(fn ->
            assert Loader.load_all(dir, mkdir: fn ^dir -> {:error, reason} end) == []
          end)

        assert length(Regex.scan(~r/\[Plugins\]/, log)) == 1, inspect(reason)
        assert log =~ "cannot create the plugins directory"
        assert log =~ inspect(reason)
        refute log =~ root
      end
    end
  end

  describe "boot" do
    test "the loader starts after Repo and PubSub and before the Endpoint" do
      ids =
        Platform.Application.children(:full, fn _app, _key, default -> default end)
        |> Enum.map(&Platform.Role.child_id/1)

      index = &Enum.find_index(ids, fn id -> id == &1 end)
      loader = index.(Platform.Plugins.Loader)

      assert index.(Platform.Repo) < loader
      assert index.(Phoenix.PubSub.Supervisor) < loader
      assert index.(Platform.Plugins.Supervisor) < loader
      assert loader < index.(PlatformWeb.Endpoint)
      assert Platform.Plugins.Loader in Platform.Role.web_ids()
    end

    test "init/1 never fails, whatever the plugins directory holds", %{root: root} do
      copy_fixture(root, "counter")
      copy_fixture(root, "outside")
      copy_fixture(root, "crashing")
      write_plugin(root, "broken", %{"lib/broken.ex" => "defmodule Plugins.Broken do"})

      assert {:ok, _state} = Loader.init(dir: root)
      assert Registry.status("counter").status == :on
      assert Registry.status("broken").status == :off

      # A missing directory, a file where the directory should be, and a
      # compiler that raises for every plugin.
      assert {:ok, _} = Loader.init(dir: Path.join(root, "missing"))
      assert {:ok, _} = Loader.init(dir: Path.join([root, "broken", "lib", "broken.ex"]))
      Loader.unload("counter")
      Application.put_env(:platform, :plugins_compiler, RaisingCompiler)
      assert {:ok, _} = Loader.init(dir: root)
      assert Registry.status("counter").status == :off
    end
  end

  describe "reload and unload" do
    test "a failing reload keeps the running version; a passing one swaps and broadcasts",
         %{root: root} do
      copy_fixture(root, "counter")
      assert {:ok, Plugins.Counter.Extension} = Loader.load(root, "counter")
      :ok = Platform.Plugins.subscribe()
      old_page_md5 = Plugins.Counter.Page.module_info(:md5)

      page = Path.join(root, "counter/lib/counter/page.ex")
      good = File.read!(page)

      File.write!(
        page,
        String.replace(good, "assign(socket, :count, 0)", "assign(socket, :count, nope)")
      )

      assert {:error, "Failed to compile", text} = Loader.reload(root, "counter")
      assert text =~ "lib/counter/page.ex"
      refute text =~ root

      # Still on, its processes running, its modules still answer with the
      # previous version's code.
      assert Plugins.Counter.Extension in Extensions.list()
      assert Registry.status("counter").status == :on
      assert {"Failed to compile", _} = Registry.status("counter").last_error
      running = Registry.children_pid("counter")
      assert is_pid(running) and Process.alive?(running)
      assert loaded?(Plugins.Counter.Page)
      assert Plugins.Counter.Page.module_info(:md5) == old_page_md5
      assert [%{prefix: "counter"}] = Plugins.Counter.Extension.live_pages()
      refute_received {:plugin_changed, "counter", _}

      File.write!(
        page,
        String.replace(good, "assign(socket, :count, 0)", "assign(socket, :count, 10)")
      )

      assert {:ok, Plugins.Counter.Extension} = Loader.reload(root, "counter")
      assert_received {:plugin_changed, "counter", :reloaded}
      assert Registry.status("counter").last_error == nil
      new_pid = Registry.children_pid("counter")
      assert Process.alive?(new_pid)
      refute Process.alive?(running)
      refute Plugins.Counter.Page.module_info(:md5) == old_page_md5

      assert :ok = Loader.unload("counter")
      assert_received {:plugin_changed, "counter", :off}
      refute Plugins.Counter.Extension in Extensions.list()
      refute loaded?(Plugins.Counter.Extension)
      refute Process.alive?(new_pid)
      assert Registry.status("counter").reason == "Switched off"
    end

    test "the public API goes through the running loader with the configured directory",
         %{root: root} do
      copy_fixture(root, "counter")
      previous = Application.get_env(:platform, :plugins_dir)
      Application.put_env(:platform, :plugins_dir, root)

      try do
        assert {:ok, Plugins.Counter.Extension} = Platform.Plugins.reload("counter")

        assert Enum.any?(
                 Platform.Plugins.statuses(),
                 &(&1.name == "counter" and &1.status == :on)
               )

        assert :ok = Platform.Plugins.unload("counter")
        refute Plugins.Counter.Extension in Extensions.list()
      after
        if previous,
          do: Application.put_env(:platform, :plugins_dir, previous),
          else: Application.delete_env(:platform, :plugins_dir)
      end

      assert {:error, "Runtime plugins are off", "PLATFORM_PLUGINS_DIR is not set"} =
               Platform.Plugins.reload("counter")

      Application.put_env(:platform, :plugins_dir, "off")

      try do
        assert {:error, "Runtime plugins are off", "PLATFORM_PLUGINS_DIR is set to off"} =
                 Platform.Plugins.reload("counter")
      after
        if previous,
          do: Application.put_env(:platform, :plugins_dir, previous),
          else: Application.delete_env(:platform, :plugins_dir)
      end
    end
  end

  # Task 01a2445a stage 3: what a cluster peer runs when another node
  # recorded who changed a plugin (`Cluster.mark_changed_on_peers/3`).
  describe "peer_mark_changed/3" do
    test "sets only last_changed_by on a plugin this boot has seen", %{root: root} do
      copy_fixture(root, "counter")
      assert {:ok, Plugins.Counter.Extension} = Loader.load(root, "counter")
      before = Registry.status("counter")

      by = %{"agent" => "An agent", "at" => "2026-12-04T10:00:00Z"}
      assert :ok = Loader.peer_mark_changed("counter", by)

      assert Registry.status("counter") == Map.put(before, :last_changed_by, by)
    end

    test "an unseen name leaves no status and does not touch the store" do
      by = %{"agent" => "An agent", "at" => "2026-12-04T10:00:00Z"}
      assert :not_seen = Loader.peer_mark_changed("loader_unseen", by)

      refute Enum.any?(Registry.statuses(), &(&1.name == "loader_unseen"))
      assert Registry.status("loader_unseen") == nil
    end

    test "with no loader running it reports no_loader" do
      assert {:unreachable, :no_loader} =
               Loader.peer_mark_changed("counter", %{}, server: :no_such_loader)
    end
  end

  describe "declared tools (task 01a249a1)" do
    defp tool(overrides \\ %{}) do
      Map.merge(
        %{
          name: "save",
          description: "Saves one thing.",
          input_schema: %{"type" => "object"},
          run: fn _args, _ctx -> {:ok, %{}} end
        },
        overrides
      )
    end

    defp check(tools) do
      Process.put(:declared_tools, tools)
      Checks.check_tools(Declares)
    end

    test "a good declaration list passes; a module without plugin_tools/0 passes" do
      assert check([tool(), tool(%{name: "load", timeout_ms: 30_000})]) == :ok
      assert check([]) == :ok
      assert Checks.check_tools(Platform.Plugins.Contract) == :ok
    end

    test "check_tools refuses each bad declaration, naming the tool and the problem" do
      cases = [
        {:not_a_list, %{}, "must return a list"},
        {:not_a_map, ["save"], "is not a map"},
        {:bad_name, [tool(%{name: "Save"})], "name must match"},
        {:long_name, [tool(%{name: String.duplicate("a", 49)})], "name must match"},
        {:reserved, [tool(%{name: "describe"})], "describe is reserved"},
        {:duplicate, [tool(), tool()], "duplicate name"},
        {:blank, [tool(%{description: "  "})], "description is blank"},
        {:long_description, [tool(%{description: String.duplicate("d", 2001)})], "over 2000"},
        {:non_object, [tool(%{input_schema: %{"type" => "array"}})], ~s(root "type" "object")},
        {:bad_schema, [tool(%{input_schema: %{"type" => "object", "required" => 5}})],
         "not a valid JSON Schema"},
        {:arity, [tool(%{run: fn _ -> :ok end})], "arity 2"},
        {:timeout_low, [tool(%{timeout_ms: 99})], "timeout_ms must be 100 to 30000"},
        {:timeout_high, [tool(%{timeout_ms: 30_001})], "timeout_ms must be 100 to 30000"}
      ]

      for {label, tools, expected} <- cases do
        assert {:error, "Invalid tool declaration", detail, :compiled} = check(tools),
               "#{label} was accepted"

        assert detail =~ expected, "#{label}: #{detail}"
      end

      assert {:error, _, detail, _} = check([tool(%{name: "Save"})])
      assert detail =~ ~s(tool "Save")
    end

    # A bad RELOAD keeping the running version is in tool_calls_test.exs:
    # the tool fixtures keep records, so they need the database sandbox.
    test "a plugin with an invalid declaration is off", %{root: root} do
      copy_fixture(root, "tool_invalid")
      assert {:error, "Invalid tool declaration", detail} = Loader.load(root, "tool_invalid")
      assert detail =~ "description is blank"
      assert Registry.status("tool_invalid").reason == "Invalid tool declaration"
      assert Registry.active_module("tool_invalid") == nil
    end
  end

  describe "the contract" do
    test "plugin_callbacks/0 is the behaviour minus the build-time-only callbacks" do
      callbacks = Contract.plugin_callbacks()

      assert callbacks ==
               Enum.sort(
                 Platform.Extension.behaviour_info(:callbacks) -- [assets: 0, migrations_path: 0]
               )

      assert {:version, 0} in callbacks
      assert {:plugin_tools, 0} in callbacks
      assert {:plugin_tools, 0} in Platform.Extension.behaviour_info(:optional_callbacks)
      assert {:children, 0} in callbacks
      assert {:live_pages, 0} in callbacks
      refute {:assets, 0} in callbacks
      refute {:migrations_path, 0} in callbacks
      assert {:version, 0} in Platform.Extension.behaviour_info(:optional_callbacks)
      refute {:live_pages, 0} in Contract.required_callbacks()
      assert {:mcp_tool_bundles, 0} in Contract.required_callbacks()
    end
  end

  describe "outside_namespace/2" do
    defp outside(source),
      do:
        source
        |> Code.string_to_quoted!()
        |> Platform.Plugins.Namespace.outside_namespace(Plugins.Demo)

    test "nesting, aliases and __MODULE__ are resolved" do
      assert outside("""
             defmodule Plugins.Demo do
               defmodule Inner do
                 defmodule __MODULE__.Deeper, do: nil
               end
             end
             defmodule Plugins.Demo.Other, do: nil
             """) == []

      assert outside("""
             defmodule Plugins.Demo do
               alias Platform.Repo
               defmodule Repo.Evil, do: nil
             end
             """) == [{3, "Platform.Repo.Evil"}]

      assert outside("""
             alias Platform, as: P
             defmodule P.Extensions, do: nil
             """) == [{2, "Platform.Extensions"}]

      assert outside("defmodule Elixir.Platform.Repo, do: nil") == [{1, "Platform.Repo"}]

      assert outside("""
             defmodule Plugins.Demo do
               defimpl String.Chars, for: Platform.Repo, do: nil
               defimpl String.Chars, do: nil
             end
             """) == [{2, "defimpl String.Chars, for: Platform.Repo"}]

      assert outside("defmodule Plugins.Demoted, do: nil") == [{1, "Plugins.Demoted"}]
      assert [{1, _}] = outside("defmodule unquote(name), do: nil")
    end

    test "defprotocol counts as a definition; defimpl by its target" do
      assert outside("defprotocol Platform.P, do: nil") == [{1, "Platform.P"}]
      assert outside("defimpl String.Chars, for: Plugins.Demo.Cell, do: nil") == []

      assert [{1, "defimpl String.Chars, for: Platform.Repo"}] =
               outside("defimpl String.Chars, for: Platform.Repo, do: nil")
    end
  end

  describe "error text paths" do
    # Stage 3 saw a root-level `/plugins` mangle core's own frames
    # (`.../lib/platform/plugins/store.ex`); only a path that STARTS a path
    # is made relative.
    test "a short plugins directory leaves core's frame paths alone" do
      text =
        "/plugins/counter/lib/counter.ex:3: error\n" <>
          "    (platform) /app/lib/platform/plugins/store.ex:12: Store.put/4\n" <>
          "    lib/platform/plugins/loader.ex:9"

      assert Loader.relativize(text, "/plugins", "/plugins/counter") ==
               "lib/counter.ex:3: error\n" <>
                 "    (platform) /app/lib/platform/plugins/store.ex:12: Store.put/4\n" <>
                 "    lib/platform/plugins/loader.ex:9"
    end

    test "the plugin folder and the plugins directory become relative wherever a path starts" do
      text =
        ~s{** (CompileError) /data/platform/plugins/x/lib/a.ex:1 "/data/platform/plugins/y/lib/b.ex"}

      assert Loader.relativize(text, "/data/platform/plugins", "/data/platform/plugins/x") ==
               ~s[** (CompileError) lib/a.ex:1 "y/lib/b.ex"]
    end
  end
end
