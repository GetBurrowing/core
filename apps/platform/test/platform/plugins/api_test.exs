defmodule Platform.Plugins.ApiTest do
  @moduledoc """
  The plugin API version and its notes (`Platform.Plugins.Api`), checked at
  load by `Platform.Plugins.Loader.Checks.check_api/2` (task 01a25b38 stage
  1). Every load case goes through the real loader over the generic
  fixtures `api_digest` (a Digest plugin that omits `plugin_api/0` and calls
  one core function) and `api_future` (declares plugin API 99).

  A core one version ahead is stood in for with the test-only seams
  `:plugins_api_current` and `:plugins_api_notes`.

  Mutations this file is built to kill:

    1. dropping the lower bound (`note.version > declared`), i.e. applying
       every note up to current: "a plugin written for the current version
       stays on whatever older notes removed" fails;
    2. `>=` for the lower bound: the same test's declared == note version
       case fails;
    3. dropping the upper bound (`note.version <= current`): "a note above
       the current version changes nothing" fails;
    4. switching a plugin off for a deprecation: "a deprecated-only note
       keeps the plugin on with one warning" fails;
    5. dropping `check_api` from the loader's chain: the `api_future` case
       loads On.

  NOT async: the plugins directory, the plugin registry and the seams are
  node-wide.
  """
  use Platform.DataCase, async: false

  alias Platform.PluginFixtures
  alias Platform.Plugins.{Api, Contract, Loader, Registry, Store}
  alias Platform.Plugins.Loader.Checks

  @commit "0123456789abcdef0123456789abcdef01234567"
  @short "0123456"

  setup do
    root = PluginFixtures.plugins_dir!()
    previous_commit = Application.get_env(:platform, :build_commit)
    Application.put_env(:platform, :build_commit, @commit)

    on_exit(fn ->
      Application.delete_env(:platform, :plugins_api_current)
      Application.delete_env(:platform, :plugins_api_notes)

      if previous_commit,
        do: Application.put_env(:platform, :build_commit, previous_commit),
        else: Application.delete_env(:platform, :build_commit)
    end)

    %{root: root}
  end

  defp seam(current, notes) do
    Application.put_env(:platform, :plugins_api_current, current)
    Application.put_env(:platform, :plugins_api_notes, notes)
  end

  defp note(version, fields) do
    Map.merge(%{version: version, removed: [], deprecated: [], what_breaks: ""}, Map.new(fields))
  end

  defp digest(root, declared \\ nil) do
    dir = PluginFixtures.copy_fixture!(root, "api_digest")

    if declared do
      path = Path.join(dir, "lib/api_digest/extension.ex")

      File.write!(
        path,
        String.replace(
          File.read!(path),
          "@behaviour Platform.Extension\n",
          "@behaviour Platform.Extension\n\n  @impl true\n  def plugin_api, do: #{declared}\n"
        )
      )
    end

    Loader.load(root, "api_digest")
  end

  defp loaded?(module), do: :code.is_loaded(module) != false

  describe "Api" do
    test "is version 1 with no notes" do
      assert Api.current() == 1
      assert Api.notes() == []
    end

    test "plugin_api/0 is an optional plugin callback" do
      assert {:plugin_api, 0} in Contract.plugin_callbacks()
      refute {:plugin_api, 0} in Contract.required_callbacks()
    end
  end

  describe "a plugin that needs a newer plugin API" do
    test "stays off with the V4 wording, and the next plugin in the directory still loads",
         %{root: root} do
      PluginFixtures.copy_fixture!(root, "api_future")
      PluginFixtures.copy_fixture!(root, "warns_only")

      assert Loader.load_all(root) == [{"api_future", :off}, {"warns_only", :on}]

      status = Registry.status("api_future")
      assert status.status == :off
      assert status.reason == "Needs plugin API 99; this install has 1."
      assert status.error =~ "declares plugin_api/0 = 99"
      refute loaded?(Plugins.ApiFuture.Extension)
      refute Plugins.ApiFuture.Extension in Platform.Extensions.list()
      assert Registry.status("warns_only").status == :on
    end

    test "a plugin_api/0 that is not a positive integer switches the plugin off",
         %{root: root} do
      assert {:error, "Invalid plugin API version", text} = digest(root, ~s("2"))
      assert text =~ "not a positive integer"
      assert Registry.status("api_digest").status == :off
    end
  end

  describe "a plugin that omits plugin_api/0" do
    test "loads on as written for plugin API 1, and the store keeps it", %{root: root} do
      assert {:ok, Plugins.ApiDigest.Extension} = digest(root)

      status = Registry.status("api_digest")
      assert status.status == :on
      assert status.plugin_api == 1
      assert status.api_warnings == []

      assert {:ok, %{body: body}} = Store.get("_core", "plugin_status", "api_digest")
      assert body["plugin_api"] == 1
      assert body["api_warnings"] == []
    end
  end

  describe "a core one plugin API version ahead" do
    test "a removed callback the plugin implements switches it off with the note's words",
         %{root: root} do
      seam(2, [note(2, removed: [{:version, 0}], what_breaks: "the version call changed")])

      assert {:error, reason, text} = digest(root)
      assert reason == "Off since the update to #{@short}: the version call changed."
      assert text =~ "written for plugin API 1; this install has 2."
      assert text =~ "Plugin API 2 removed version/0"

      assert Registry.status("api_digest").status == :off
      assert Registry.status("api_digest").reason == reason
      refute loaded?(Plugins.ApiDigest.Extension)
    end

    test "a removed core function the plugin calls switches it off; one it does not call does not",
         %{root: root} do
      seam(2, [
        note(2,
          removed: ["Platform.Plugins.Api.notes/0"],
          what_breaks: "the notes call went away"
        )
      ])

      assert {:ok, Plugins.ApiDigest.Extension} = digest(root)
      Loader.unload("api_digest")
      File.rm_rf!(Path.join(root, "api_digest"))

      seam(2, [
        note(2,
          removed: ["Platform.Plugins.Api.current/0"],
          what_breaks: "the version lookup changed"
        )
      ])

      assert {:error, "Off since the update to #{@short}: the version lookup changed.", text} =
               digest(root)

      assert text =~ "Plugin API 2 removed Platform.Plugins.Api.current/0"
    end

    test "a deprecated-only note keeps the plugin on with one warning", %{root: root} do
      seam(2, [note(2, deprecated: [{:children, 0}], what_breaks: "children moved")])

      assert {:ok, Plugins.ApiDigest.Extension} = digest(root)

      status = Registry.status("api_digest")
      assert status.status == :on
      assert status.plugin_api == 1
      assert status.api_warnings == ["Uses children/0, which the next plugin API removes."]

      assert {:ok, %{body: body}} = Store.get("_core", "plugin_status", "api_digest")
      assert body["api_warnings"] == ["Uses children/0, which the next plugin API removes."]
    end

    test "a plugin written for the current version stays on whatever older notes removed",
         %{root: root} do
      seam(2, [
        note(1, removed: [{:version, 0}], what_breaks: "an older change"),
        note(2, removed: [{:children, 0}], what_breaks: "the current change")
      ])

      assert {:ok, Plugins.ApiDigest.Extension} = digest(root, 2)
      assert Registry.status("api_digest").status == :on
      assert Registry.status("api_digest").plugin_api == 2
    end

    test "a note above the current version changes nothing", %{root: root} do
      seam(2, [note(3, removed: [{:version, 0}], what_breaks: "a future change")])

      assert {:ok, Plugins.ApiDigest.Extension} = digest(root)
      assert Registry.status("api_digest").status == :on
    end
  end

  describe "a missing core call after a core update (V2)" do
    test "names the update when the last good load ran on a different core build",
         %{root: root} do
      Registry.put_status("core_gone", %{
        name: "core_gone",
        status: :on,
        module: nil,
        loaded_at: ~U[2026-12-01 10:00:00Z],
        core_commit: "fedcba9876543210fedcba9876543210fedcba98"
      })

      PluginFixtures.copy_fixture!(root, "core_gone")

      assert {:error, reason, _text} = Loader.load(root, "core_gone")

      assert reason ==
               "Off since the update to #{@short}: Calls Platform.RetiredForTest.gone/1 " <>
                 "and 1 more core functions this version of core does not have."
    end

    test "keeps the plain reason when the last good load ran on this build", %{root: root} do
      Registry.put_status("core_gone", %{
        name: "core_gone",
        status: :on,
        module: nil,
        loaded_at: ~U[2026-12-01 10:00:00Z],
        core_commit: @commit
      })

      PluginFixtures.copy_fixture!(root, "core_gone")

      assert {:error, "Calls Platform.RetiredForTest.gone/1 and 1 more" <> _, _text} =
               Loader.load(root, "core_gone")
    end

    test "a build that does not know its commit says the last core update" do
      assert Checks.since_prefix(
               :unknown,
               "Calls X.y/1, which this version of core does not have."
             ) ==
               "Off since the last core update: Calls X.y/1, which this version of core does not have."
    end
  end

  describe "Registry encode/decode" do
    test "round-trips plugin_api and api_warnings" do
      status = %{name: "x", status: :on, plugin_api: 3, api_warnings: ["Uses a/0, which goes."]}
      decoded = Registry.decode("x", Registry.encode(status))
      assert decoded.plugin_api == 3
      assert decoded.api_warnings == ["Uses a/0, which goes."]

      old = Registry.decode("x", %{"status" => "on"})
      assert old.plugin_api == nil
      assert old.api_warnings == []
    end
  end
end
