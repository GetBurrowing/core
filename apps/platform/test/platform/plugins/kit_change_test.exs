defmodule Platform.Plugins.KitChangeTest do
  @moduledoc """
  A plugin whose call to a kit component no longer matches the kit is
  switched off with the component named in words (task 01a24f2c stage 3,
  design canvas 01a24f33 "K1"). Such a call still compiles: an unknown or
  missing attribute, or an undefined kit function, is only a compiler
  warning. `Platform.Plugins.Loader.Checks.compile/1` reads the warnings for
  any that name `Platform.Plugins.Kit`.

  Every case goes through the real loader over the generic fixtures.

  POSITIVE CONTROL: `warns_only` also compiles with a warning, one that does
  not name the kit, and loads On. So a kit reason below is the kit check
  firing, not "any warning".

  NOT async: the plugins directory and the plugin registry are node-wide.
  """
  use ExUnit.Case, async: false

  alias Platform.PluginFixtures
  alias Platform.Plugins.{Loader, Registry}

  setup do
    %{root: PluginFixtures.plugins_dir!()}
  end

  defp load(root, name) do
    PluginFixtures.copy_fixture!(root, name)
    Loader.load(root, name)
  end

  defp status(name), do: Enum.find(Registry.statuses(), &(&1.name == name))

  test "an attribute the markdown block does not declare names the markdown block",
       %{root: root} do
    assert {:error, "Uses the markdown block, which changed in this update.", text} =
             load(root, "kit_stale_attr")

    # The compiler's own words, with the file relative to the plugin folder.
    assert text =~ ~s(undefined attribute "tone")
    assert text =~ "Platform.Plugins.Kit.markdown/1"
    assert text =~ "lib/kit_stale_attr/page.ex"
    refute text =~ root
    assert status("kit_stale_attr").status == :off
  end

  test "a plugin switched off for a kit change leaves none of its modules loaded",
       %{root: root} do
    # The compiler loads every module it compiles before the kit check reads
    # the warnings, so the loader must purge them when it switches the plugin
    # off. Built as atoms so this file names no module it does not define.
    page = Module.concat([Plugins, KitStaleAttr, Page])
    extension = Module.concat([Plugins, KitStaleAttr, Extension])

    assert {:error, "Uses the markdown block, which changed in this update.", _text} =
             load(root, "kit_stale_attr")

    assert status("kit_stale_attr").status == :off

    loaded =
      for {m, _} <- :code.all_loaded(),
          String.starts_with?(Atom.to_string(m), "Elixir.Plugins.KitStaleAttr"),
          do: m

    assert loaded == []

    refute :code.is_loaded(page)
    refute :code.is_loaded(extension)
  end

  test "a missing required text names the markdown block", %{root: root} do
    assert {:error, "Uses the markdown block, which changed in this update.", text} =
             load(root, "kit_no_text")

    assert text =~ ~s(missing required attribute "text")
    assert text =~ "lib/kit_no_text/page.ex"
  end

  test "a kit function that does not exist names a kit component, not a module",
       %{root: root} do
    assert {:error, reason, text} = load(root, "kit_gone")
    assert reason == "Uses a kit component that changed in this update."
    refute reason =~ "Platform."
    assert text =~ "Platform.Plugins.Kit.gallery/1"
    assert text =~ "lib/kit_gone/page.ex"
  end

  test "a warning that does not name the kit leaves the plugin On", %{root: root} do
    assert {:ok, Plugins.WarnsOnly.Extension} = load(root, "warns_only")
    assert status("warns_only").status == :on
  end

  test "an unused import of the kit leaves the plugin On", %{root: root} do
    # The compiler warns "unused import Platform.Plugins.Kit", which names the
    # kit, yet nothing the plugin calls has changed shape.
    assert {:ok, Plugins.KitUnusedImport.Extension} = load(root, "kit_unused_import")
    assert status("kit_unused_import").status == :on
  end

  test "the words for each component come from one function on the kit" do
    assert Platform.Plugins.Kit.component_label(:markdown) == "the markdown block"
    assert Platform.Plugins.Kit.component_label(:canvas) == "the canvas block"
    assert Platform.Plugins.Kit.component_label(:gallery) == nil

    for {component, _} <- Platform.Plugins.Kit.__components__() do
      assert is_binary(Platform.Plugins.Kit.component_label(component)),
             "#{component} has no words in component_label/1"
    end
  end
end
