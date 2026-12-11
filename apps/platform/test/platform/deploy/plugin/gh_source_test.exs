defmodule Platform.Deploy.Plugin.GhSourceTest do
  @moduledoc """
  `Platform.Deploy.Plugin.GhSource` (task 01a26674 stage 2), driven through
  an injected runner that writes a crafted tarball, so no `gh` and no
  network are involved.

  Mutation probe: letting a link entry through `Tarball` (treating
  `:symlink` / `:link` like `:regular`) fails "a symbolic link under the
  plugin folder refuses the whole archive".
  """

  use ExUnit.Case, async: true

  alias Platform.Deploy.Plugin.GhSource

  @sha String.duplicate("b", 40)

  setup do
    dir = Platform.TestTemp.mkdir!("gh-source")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  # Entries: {name, binary} for a regular file, {name, {:disk, path}} to add
  # a file (or link) from disk as-is.
  defp tarball(dir, entries) do
    tar = Path.join(dir, "crafted-#{System.unique_integer([:positive])}.tar.gz")
    {:ok, t} = :erl_tar.open(String.to_charlist(tar), [:write, :compressed])

    for {name, content} <- entries do
      case content do
        {:disk, path} ->
          :ok = :erl_tar.add(t, String.to_charlist(path), String.to_charlist(name), [])

        bin ->
          :ok = :erl_tar.add(t, bin, String.to_charlist(name), [])
      end
    end

    :ok = :erl_tar.close(t)
    tar
  end

  defp runner(tar, test_pid \\ self()) do
    fn args, dest ->
      send(test_pid, {:gh_args, args})
      File.cp!(tar, dest)
      :ok
    end
  end

  defp fetch(tar, path \\ "plugins/notes"),
    do: GhSource.fetch("example/plugins", @sha, path, runner: runner(tar))

  test "reads only the plugin folder, relative to it, and asks gh for the tarball", %{dir: dir} do
    tar =
      tarball(dir, [
        {"example-plugins-bbbbbbb/README.md", "repo readme"},
        {"example-plugins-bbbbbbb/plugins/notes/lib/notes/extension.ex", "defmodule X do end"},
        {"example-plugins-bbbbbbb/plugins/notes/README.md", "# Notes"},
        {"example-plugins-bbbbbbb/plugins/notes_other/README.md", "not mine"}
      ])

    assert {:ok, files} = fetch(tar)

    assert files == [
             {"README.md", "# Notes"},
             {"lib/notes/extension.ex", "defmodule X do end"}
           ]

    assert_received {:gh_args, ["api", "repos/example/plugins/tarball/" <> @sha]}
  end

  test "a symbolic link under the plugin folder refuses the whole archive", %{dir: dir} do
    target = Path.join(dir, "secret.txt")
    File.write!(target, "outside the archive")
    link = Path.join(dir, "link")
    File.ln_s!(target, link)

    tar =
      tarball(dir, [
        {"top/plugins/notes/README.md", "# Notes"},
        {"top/plugins/notes/lib/leak.ex", {:disk, link}}
      ])

    assert {:error, :link_entry} = fetch(tar)
  end

  test "a hard link under the plugin folder refuses the whole archive", %{dir: dir} do
    src = Path.join(dir, "src")
    File.mkdir_p!(Path.join(src, "top/plugins/notes"))
    File.write!(Path.join(src, "top/plugins/notes/a.md"), "a")
    File.ln!(Path.join(src, "top/plugins/notes/a.md"), Path.join(src, "top/plugins/notes/b.md"))
    tar = Path.join(dir, "hard.tar.gz")
    {_, 0} = System.cmd("tar", ["-czf", tar, "-C", src, "top"])

    assert {:ok, table} = :erl_tar.table(String.to_charlist(tar), [:compressed, :verbose])
    assert Enum.any?(table, &(elem(&1, 1) == :link))

    assert {:error, :link_entry} = fetch(tar)
  end

  test "a `..` entry anywhere refuses the whole archive", %{dir: dir} do
    tar =
      tarball(dir, [
        {"top/plugins/notes/README.md", "# Notes"},
        {"top/plugins/notes/../../../evil.ex", "x"}
      ])

    assert {:error, :unsafe_entry} = fetch(tar)
  end

  test "an absolute entry refuses the whole archive", %{dir: dir} do
    tar = tarball(dir, [{"top/plugins/notes/README.md", "# Notes"}, {"/etc/evil.ex", "x"}])
    assert {:error, :unsafe_entry} = fetch(tar)
  end

  test "a folder that is not in the archive, and a non-tarball, are named errors", %{dir: dir} do
    tar = tarball(dir, [{"top/plugins/other/README.md", "x"}])
    assert {:error, :path_not_found} = fetch(tar)

    junk = Path.join(dir, "junk.tar.gz")
    File.write!(junk, "not a tarball")
    assert {:error, :not_a_tarball} = fetch(junk)
  end

  test "bad arguments are refused before gh runs", %{dir: dir} do
    tar = tarball(dir, [{"top/plugins/notes/README.md", "x"}])
    run = runner(tar)

    assert {:error, :invalid_repo} =
             GhSource.fetch("no-slash", @sha, "plugins/notes", runner: run)

    assert {:error, :invalid_sha} = GhSource.fetch("a/b", "main", "plugins/notes", runner: run)
    assert {:error, :invalid_path} = GhSource.fetch("a/b", @sha, "../x", runner: run)
    assert {:error, :invalid_path} = GhSource.fetch("a/b", @sha, "/abs", runner: run)
    refute_received {:gh_args, _}
  end

  test "a runner failure is returned as is", %{dir: _dir} do
    failing = fn _args, _dest -> {:error, :gh_unavailable} end

    assert {:error, :gh_unavailable} =
             GhSource.fetch("a/b", @sha, "plugins/notes", runner: failing)
  end
end
