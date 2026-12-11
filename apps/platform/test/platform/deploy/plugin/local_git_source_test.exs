defmodule Platform.Deploy.Plugin.LocalGitSourceTest do
  @moduledoc """
  `Platform.Deploy.Plugin.LocalGitSource` (task 01a26674 stage 2) over a
  throwaway git repository: an archive at a sha holds that commit's files
  and nothing committed later.
  """

  use ExUnit.Case, async: true

  alias Platform.Deploy.Plugin.LocalGitSource

  setup do
    repo = Platform.TestTemp.mkdir!("local-git-source")
    on_exit(fn -> File.rm_rf!(repo) end)

    git!(repo, ["init", "-q"])
    write!(repo, "plugins/notes/lib/notes/extension.ex", "v1")
    write!(repo, "plugins/notes/README.md", "# Notes")
    write!(repo, "other/file.md", "not the plugin")
    first = commit!(repo, "first")

    write!(repo, "plugins/notes/lib/notes/extension.ex", "v2")
    write!(repo, "plugins/notes/later.md", "added later")
    second = commit!(repo, "second")

    %{repo: repo, first: first, second: second, repos: %{"example/plugins" => repo}}
  end

  defp git!(repo, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", repo, "-c", "user.email=test@example.com", "-c", "user.name=test" | args],
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  defp write!(repo, rel, content) do
    path = Path.join(repo, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp commit!(repo, message) do
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "-m", message])
    git!(repo, ["rev-parse", "HEAD"])
  end

  test "an archive at a sha excludes later commits", %{first: first, second: second, repos: repos} do
    assert {:ok, files} =
             LocalGitSource.fetch("example/plugins", first, "plugins/notes", repos: repos)

    assert files == [{"README.md", "# Notes"}, {"lib/notes/extension.ex", "v1"}]

    assert {:ok, later} =
             LocalGitSource.fetch("example/plugins", second, "plugins/notes/", repos: repos)

    assert later == [
             {"README.md", "# Notes"},
             {"later.md", "added later"},
             {"lib/notes/extension.ex", "v2"}
           ]
  end

  test "an unknown slug, a missing folder and an unknown sha are named errors", %{
    first: first,
    repos: repos
  } do
    assert {:error, :unknown_repo} =
             LocalGitSource.fetch("example/missing", first, "plugins/notes", repos: repos)

    assert {:error, :path_not_found} =
             LocalGitSource.fetch("example/plugins", first, "plugins/absent", repos: repos)

    assert {:error, :fetch_failed} =
             LocalGitSource.fetch(
               "example/plugins",
               String.duplicate("0", 40),
               "plugins/notes",
               repos: repos
             )
  end

  test "the slug map is read from app env when no option is given", %{first: first, repos: repos} do
    previous = Application.get_env(:platform, LocalGitSource)
    Application.put_env(:platform, LocalGitSource, repos: repos)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, LocalGitSource, previous),
        else: Application.delete_env(:platform, LocalGitSource)
    end)

    assert {:ok, [_ | _]} = LocalGitSource.fetch("example/plugins", first, "plugins/notes")
  end
end
