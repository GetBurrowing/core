defmodule Platform.Plugins.CoreChangeTest do
  @moduledoc """
  A plugin that calls a core function or component this version of core
  does not have is switched off at load, naming the call (task 01a25096).
  Such a call still compiles: an undefined remote function is only a
  runtime (verification) warning, so without the check the plugin loads On
  and crashes the first time the call runs.
  `Platform.Plugins.Loader.Checks.compile/1` reads the warnings with
  `Checks.core_change/1`, after the kit check.

  The load cases go through the real loader over the generic fixtures.

  POSITIVE CONTROLS: `warns_only` (an unused variable) and `own_missing` (a
  call to the plugin's own absent module) also compile with warnings and
  load On. So a "Calls ..." reason below is the core check firing, not "any
  warning" and not "any undefined function".

  Mutations this file is built to kill:

    1. dropping `core_change/1` from `compile/1`: the `core_gone` cases load
       On;
    2. removing the `\\A` anchor from the match: the behaviour-callback and
       unused-import unit cases match;
    3. removing the kit exclusion AND running the core check before the kit
       check: `kit_gone` reads "Calls Platform.Plugins.Kit.gallery/1, ...".

  NOT async: the plugins directory and the plugin registry are node-wide.
  """
  use ExUnit.Case, async: false

  alias Platform.PluginFixtures
  alias Platform.Plugins.{Loader, Registry}
  alias Platform.Plugins.Loader.Checks

  @two_calls "Calls Platform.RetiredForTest.gone/1 and 1 more core functions " <>
               "this version of core does not have."

  setup do
    %{root: PluginFixtures.plugins_dir!()}
  end

  defp load(root, name) do
    PluginFixtures.copy_fixture!(root, name)
    Loader.load(root, name)
  end

  defp status(name), do: Enum.find(Registry.statuses(), &(&1.name == name))

  defp loaded_under(prefix) do
    for {module, _} <- :code.all_loaded(),
        String.starts_with?(Atom.to_string(module), "Elixir." <> prefix),
        do: module
  end

  describe "loading" do
    test "a missing core function and a missing core component switch the plugin off, naming the first",
         %{root: root} do
      assert {:error, reason, text} = load(root, "core_gone")
      assert reason == @two_calls

      # The compiler's own words, with the file relative to the plugin folder.
      assert text =~ "Platform.RetiredForTest.gone/1 is undefined"
      assert text =~ "PlatformWeb.CoreComponents.retired_for_test_badge/1 is undefined"
      assert text =~ "lib/core_gone/page.ex"
      refute text =~ root

      assert status("core_gone").status == :off
      assert status("core_gone").reason == @two_calls
      assert loaded_under("Plugins.CoreGone") == []
    end

    test "a call to the plugin's own missing module is not a core call: it loads On",
         %{root: root} do
      assert {:ok, Plugins.OwnMissing.Extension} = load(root, "own_missing")
      assert status("own_missing").status == :on
    end

    test "a warning that names no core call leaves the plugin On", %{root: root} do
      assert {:ok, Plugins.WarnsOnly.Extension} = load(root, "warns_only")
      assert status("warns_only").status == :on
    end

    test "a missing kit component keeps the kit reason", %{root: root} do
      assert {:error, "Uses a kit component that changed in this update.", _text} =
               load(root, "kit_gone")

      assert {:error, "Uses the markdown block, which changed in this update.", _text} =
               load(root, "kit_stale_attr")
    end

    test "a reload that calls a missing core function keeps the running version",
         %{root: root} do
      PluginFixtures.copy_fixture!(root, "counter")
      assert {:ok, Plugins.Counter.Extension} = Loader.load(root, "counter")
      old_page_md5 = Plugins.Counter.Page.module_info(:md5)

      page = Path.join(root, "counter/lib/counter/page.ex")

      File.write!(
        page,
        String.replace(
          File.read!(page),
          "assign(socket, :count, 0)",
          "assign(socket, :count, Platform.RetiredForTest.gone(0))"
        )
      )

      reason = "Calls Platform.RetiredForTest.gone/1, which this version of core does not have."
      assert {:error, ^reason, text} = Loader.reload(root, "counter")
      assert text =~ "lib/counter/page.ex"
      refute text =~ root

      assert Registry.status("counter").status == :on
      assert {^reason, _} = Registry.status("counter").last_error
      assert Plugins.Counter.Page.module_info(:md5) == old_page_md5
      assert Plugins.Counter.Extension in Platform.Extensions.list()
    end
  end

  describe "Checks.core_change/1" do
    defp diag(message, line \\ 3),
      do: %{file: "lib/x/page.ex", position: {line, 5}, message: message, severity: :warning}

    test "an undefined core function, with or without a suggestion, matches" do
      assert {:error, "Calls Platform.X.y/2, which this version of core does not have.", text,
              :compiled} =
               Checks.core_change([
                 diag("Platform.X.y/2 is undefined or private. Did you mean:\n\n  * y/1\n")
               ])

      assert text =~ "lib/x/page.ex:3: warning: Platform.X.y/2 is undefined"

      assert {:error, "Calls PlatformWeb.CoreComponents.gone_badge/1, " <> _, _, :compiled} =
               Checks.core_change([
                 diag(
                   "PlatformWeb.CoreComponents.gone_badge/1 is undefined or private",
                   4
                 )
               ])

      assert {:error, "Calls Platform.Something.gone?/1, " <> _, _, :compiled} =
               Checks.core_change([
                 diag(
                   "Platform.Something.gone?/1 is undefined (module Platform.Something is " <>
                     "not available or is yet to be defined)"
                 )
               ])
    end

    test "the reason names the first call by file then line and counts the other calls once" do
      diagnostics = [
        diag("PlatformWeb.CoreComponents.b/1 is undefined or private", 20),
        diag("Platform.A.a/1 is undefined or private", 9),
        diag("Platform.A.a/1 is undefined or private", 30),
        diag("Platform.C.c/0 is undefined or private", 12)
      ]

      assert {:error, reason, text, :compiled} = Checks.core_change(diagnostics)

      assert reason ==
               "Calls Platform.A.a/1 and 2 more core functions this version of core does not have."

      # Every matching diagnostic is in the text, in file and line order.
      assert text |> String.split("\n") |> Enum.map(&hd(String.split(&1, ": "))) ==
               ["lib/x/page.ex:9", "lib/x/page.ex:12", "lib/x/page.ex:20", "lib/x/page.ex:30"]

      refute reason =~ "lib/"
    end

    test "deprecations, unused warnings and behaviour warnings do not match" do
      assert Checks.core_change([diag("Platform.X.f/1 is deprecated. Use g/1 instead")]) == nil
      assert Checks.core_change([diag("unused import Platform.Foo")]) == nil
      assert Checks.core_change([diag("unused alias Foo")]) == nil
      assert Checks.core_change([diag(~s(variable "unused" is unused))]) == nil

      assert Checks.core_change([
               diag(
                 "required callback version/0 is undefined in behaviour Platform.Extension " <>
                   "(in module Plugins.X.Extension)"
               )
             ]) == nil

      assert Checks.core_change([
               diag(
                 "got \"@impl true\" for function foo/0 but no behaviour specifies such " <>
                   "callback. The known callbacks are: Platform.Extension.version/0 is undefined"
               )
             ]) == nil
    end

    test "stdlib, dependency and the plugin's own calls do not match" do
      assert Checks.core_change([diag("Enum.gone/1 is undefined or private")]) == nil
      assert Checks.core_change([diag("Phoenix.LiveView.gone/1 is undefined or private")]) == nil

      assert Checks.core_change([
               diag(
                 "Plugins.OwnMissing.Helper.f/1 is undefined (module Plugins.OwnMissing.Helper " <>
                   "is not available or is yet to be defined)"
               )
             ]) == nil

      # A plugin module nested under a `Platform` segment of its own is not
      # core: only the start of the message names the called module.
      assert Checks.core_change([
               diag("Plugins.OwnMissing.Platform.Helper.f/1 is undefined or private")
             ]) == nil

      # A module that merely starts with the word is not core.
      assert Checks.core_change([diag("PlatformFoo.x/1 is undefined or private")]) == nil
    end

    test "the kit and its submodules are left to the kit check" do
      assert Checks.core_change([diag("Platform.Plugins.Kit.gallery/1 is undefined or private")]) ==
               nil

      assert Checks.core_change([diag("Platform.Plugins.Kit.Blocks.x/1 is undefined or private")]) ==
               nil

      # A sibling of the kit is core.
      assert {:error, "Calls Platform.Plugins.Kitchen.x/1, " <> _, _, :compiled} =
               Checks.core_change([diag("Platform.Plugins.Kitchen.x/1 is undefined or private")])
    end
  end
end
