defmodule Platform.Plugins.FilesTest do
  use ExUnit.Case, async: true

  alias Platform.Plugins.Files

  setup do
    root = Path.join(System.tmp_dir!(), "plugins-files-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(root) end)
    # The plugins folder does not exist yet, so a refused create leaves no parent.
    {:ok, dir: Path.join(root, "plugins")}
  end

  describe "write/5 when the plugins folder cannot be created" do
    test "a read-only volume names the real reason, not the missing parent", %{dir: dir} do
      assert {:error, :io, msg} =
               Files.write(dir, "demo", "main.js", "x", mkdir_p: fn _ -> {:error, :erofs} end)

      assert msg =~ "read-only file system"
      refute msg =~ "no such file or directory"
      refute msg =~ dir
    end

    test "a folder the app may not write names permission denied", %{dir: dir} do
      assert {:error, :io, msg} =
               Files.write(dir, "demo", "main.js", "x", mkdir_p: fn _ -> {:error, :eacces} end)

      assert msg =~ "permission denied"
      refute msg =~ "no such file or directory"
      refute msg =~ dir
    end
  end

  test "write/4 creates the missing plugins folder and the file", %{dir: dir} do
    refute File.exists?(dir)

    assert {:ok, %{bytes: 5}} = Files.write(dir, "demo", "lib/main.js", "hello")
    assert File.read!(Path.join([dir, "demo", "lib", "main.js"])) == "hello"
  end
end
