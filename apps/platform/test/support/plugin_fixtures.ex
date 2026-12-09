defmodule Platform.PluginFixtures do
  @moduledoc """
  Loads the generic runtime plugin fixtures (`test/fixtures/plugins/`)
  through the real loader into a scratch plugins directory, and undoes it
  (ADR 0065). For web tests of what a runtime plugin contributes: pages,
  assets, rail rows, admin status.

  Callers must be `async: false`: the active plugin list and the plugins
  directory setting are node-wide.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Platform.Plugins.{Loader, Registry}

  @fixtures Path.expand("../fixtures/plugins", __DIR__)
  # The repo's example plugins (`examples/plugins/`), outside every image.
  @examples Path.expand("../../../../examples/plugins", __DIR__)

  @doc "The fixtures directory."
  def fixtures_dir, do: @fixtures

  @doc """
  A fresh plugins directory, set as `:plugins_dir` for the test, with every
  plugin the test loads unloaded and forgotten on exit. Returns the path.
  """
  def plugins_dir! do
    root = Path.join(System.tmp_dir!(), "plugins-web-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    before = Map.new(Registry.statuses(), &{&1.name, true})
    previous = Application.get_env(:platform, :plugins_dir)
    Application.put_env(:platform, :plugins_dir, root)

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

    root
  end

  @doc "Copies fixture `name` into `root` (as `as`)."
  def copy_fixture!(root, name, as \\ nil) do
    File.cp_r!(Path.join(@fixtures, name), Path.join(root, as || name))
    Path.join(root, as || name)
  end

  @doc "Copies example plugin `name` (`examples/plugins/<name>`) into `root`."
  def copy_example!(root, name) do
    File.cp_r!(Path.join(@examples, name), Path.join(root, name))
    Path.join(root, name)
  end

  @doc "Writes `files` (`[{relative_path, source}]`) into plugin `name` under `root`."
  def write_plugin!(root, name, files) do
    for {path, source} <- files do
      full = Path.join([root, name, path])
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, source)
    end

    Path.join(root, name)
  end

  @doc "Loads the `counter` fixture into a fresh plugins directory; returns the directory."
  def load_counter! do
    root = plugins_dir!()
    copy_fixture!(root, "counter")
    {:ok, _module} = Loader.load(root, "counter")
    root
  end
end
