defmodule Platform.Plugins.ConfigTest do
  @moduledoc """
  How `Platform.Plugins.Config.plugins_dir/0` reads `PLATFORM_PLUGINS_DIR`
  (ADR 0065): `off` switches runtime plugins off, a directory is used as-is,
  and unset or empty falls back to `:plugins_default_dir`, which only prod
  releases set (`config/runtime.exs`).

  Mutation probes this file is built to kill:

    1. setting `:plugins_default_dir` for every env instead of in the
       `:prod` branch of `config/runtime.exs`: "the test env has no default
       directory, so the suite never loads from a real path" fails;
    2. making the off check case-sensitive or untrimmed: "off, in any case
       and with surrounding whitespace, switches plugins off" fails on
       `" OFF "`.
  """

  use ExUnit.Case, async: false

  alias Platform.Plugins.Config

  @default "/srv/example/plugins"

  setup do
    previous = Application.fetch_env(:platform, :plugins_dir)
    previous_default = Application.fetch_env(:platform, :plugins_default_dir)

    on_exit(fn ->
      restore(:plugins_dir, previous)
      restore(:plugins_default_dir, previous_default)
    end)

    :ok
  end

  defp restore(key, {:ok, value}), do: Application.put_env(:platform, key, value)
  defp restore(key, :error), do: Application.delete_env(:platform, key)

  defp set_raw(nil), do: Application.delete_env(:platform, :plugins_dir)
  defp set_raw(value), do: Application.put_env(:platform, :plugins_dir, value)

  describe "with a default directory (prod releases)" do
    setup do
      Application.put_env(:platform, :plugins_default_dir, @default)
      :ok
    end

    test "unset uses the default directory: plugins are on" do
      set_raw(nil)
      assert Config.plugins_dir() == @default
      assert Config.enabled?()
    end

    test "empty counts as unset, not as off: plugins are on" do
      for value <- ["", "   "] do
        set_raw(value)
        assert Config.plugins_dir() == @default, inspect(value)
      end
    end

    test "off, in any case and with surrounding whitespace, switches plugins off" do
      for value <- ["off", " OFF ", "Off\n"] do
        set_raw(value)
        assert Config.plugins_dir() == nil, inspect(value)
        refute Config.enabled?()
        assert Config.off_reason() == "PLATFORM_PLUGINS_DIR is set to off"
      end
    end

    test "any other value is the directory" do
      set_raw("/x")
      assert Config.plugins_dir() == "/x"

      set_raw("/data/off")
      assert Config.plugins_dir() == "/data/off"
    end
  end

  describe "with no default directory (dev and test)" do
    setup do
      Application.delete_env(:platform, :plugins_default_dir)
      :ok
    end

    test "unset or empty means off" do
      for value <- [nil, ""] do
        set_raw(value)
        assert Config.plugins_dir() == nil, inspect(value)
        assert Config.off_reason() == "PLATFORM_PLUGINS_DIR is not set"
      end
    end

    test "a directory still switches plugins on" do
      set_raw("/x")
      assert Config.plugins_dir() == "/x"
    end
  end

  test "the test env has no default directory, so the suite never loads from a real path" do
    # Read through `setup`'s snapshot: this is what config/*.exs left.
    Application.delete_env(:platform, :plugins_dir)
    assert Application.get_env(:platform, :plugins_default_dir) == nil
    assert Config.plugins_dir() == nil
  end

  test "the off value and the setting's name" do
    assert Config.off_value() == "off"
    assert Config.env_var() == "PLATFORM_PLUGINS_DIR"
  end
end
