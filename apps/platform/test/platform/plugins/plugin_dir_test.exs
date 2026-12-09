plugin_dir = System.get_env("PLUGIN_DIR")

# A runtime plugin's own ExUnit files (`<PLUGIN_DIR>/test/*_test.exs`), run
# against the plugin as the REAL loader compiles it
# (`0065-runtime-plugins.md § 8a. The example plugin (stage 5)`).
#
#     PLUGIN_DIR=/abs/path/to/<name> mix test --include plugin_dir \
#       test/platform/plugins/plugin_dir_test.exs
#
# Without `PLUGIN_DIR` this file defines one test, tagged `:plugin_dir` and
# excluded by default (test_helper.exs). With it, the plugin is loaded here,
# while the test files are still being required, so the plugin's modules
# exist when its own test files compile; those files are then required and
# their tests run beside the check below. `--include` rather than `--only`:
# the plugin's tests carry no tag of core's.
if plugin_dir do
  defmodule Platform.Plugins.PluginDirTest.Boot do
    @moduledoc false
    alias Ecto.Adapters.SQL.Sandbox

    # Loads `dir` through the real loader in a fresh process (this file is
    # being required by the compiler, and the loader runs a compiler of its
    # own), inside a sandbox checkout of that process: the on-load upgrade
    # and the status write need the database, and the checkout is returned
    # so nothing the load wrote survives.
    def load!(dir) do
      fn -> load_in_process!(Path.expand(dir)) end
      |> Task.async()
      |> Task.await(:infinity)
    end

    defp load_in_process!(dir) do
      :ok = Sandbox.checkout(Platform.Repo)

      try do
        case Platform.Plugins.Loader.load(Path.dirname(dir), Path.basename(dir)) do
          {:ok, module} ->
            module

          other ->
            status = Platform.Plugins.Registry.status(Path.basename(dir))

            raise "PLUGIN_DIR #{dir} did not load: #{inspect(other)}\n" <>
                    "#{inspect(status && Map.take(status, [:reason, :error]))}"
        end
      after
        Sandbox.checkin(Platform.Repo)
      end
    end
  end

  Platform.Plugins.PluginDirTest.Boot.load!(plugin_dir)

  for file <- plugin_dir |> Path.join("test/*_test.exs") |> Path.wildcard() |> Enum.sort() do
    Code.require_file(file)
  end
end

defmodule Platform.Plugins.PluginDirTest do
  use Platform.DataCase, async: false

  alias Platform.Plugins.{Loader, Registry}

  @moduletag :plugin_dir

  @plugin_dir System.get_env("PLUGIN_DIR")

  test "the plugin under PLUGIN_DIR loads on through the real loader and ships tests" do
    assert is_binary(@plugin_dir),
           "set PLUGIN_DIR to the absolute path of a plugin folder (this test is excluded by default)"

    dir = Path.expand(@plugin_dir)
    name = Path.basename(dir)

    assert {:ok, module} = Loader.load(Path.dirname(dir), name)
    assert %{status: :on} = Registry.status(name)
    assert module in Platform.Extensions.list()

    tests = Path.wildcard(Path.join(dir, "test/*_test.exs"))
    assert tests != [], "#{name} has no test/*_test.exs files"
  end
end
