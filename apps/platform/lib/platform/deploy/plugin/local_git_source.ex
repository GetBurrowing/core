defmodule Platform.Deploy.Plugin.LocalGitSource do
  @moduledoc """
  A `Platform.Deploy.Plugin.Source` over local git repositories, for tests
  and the e2e rig ONLY; production never configures it.

  `git -C <local repo> archive --format=tar.gz --prefix=root/ <sha> -- <path>`
  writes the archive into a private directory under `System.tmp_dir!/0`,
  and `Platform.Deploy.Plugin.Tarball` reads the plugin folder out of it
  (the same refusals as `Platform.Deploy.Plugin.GhSource`). The slug to
  local path map is read from

      config :platform, Platform.Deploy.Plugin.LocalGitSource,
        repos: %{"owner/name" => "/path/to/checkout"}

  or the `:repos` option of `fetch/4`.
  """

  @behaviour Platform.Deploy.Plugin.Source

  alias Platform.Deploy.Plugin.{Source, Tarball}

  @impl true
  def fetch(repo_slug, sha, path), do: fetch(repo_slug, sha, path, [])

  @doc "`fetch/3` with a `:repos` map override."
  def fetch(repo_slug, sha, path, opts) do
    repos = repos(opts)

    with :ok <- Source.check_args(repo_slug, sha, path),
         {:ok, local} <- local_repo(repos, repo_slug) do
      Source.with_tmp_dir(fn dir ->
        tar_file = Path.join(dir, "source.tar.gz")
        clean = String.trim_trailing(path, "/")

        args =
          ["-C", local, "archive", "--format=tar.gz", "--prefix=root/", "-o", tar_file, sha] ++
            ["--", clean]

        case git(args) do
          {:error, _} = err -> err
          {_, 0} -> Tarball.plugin_files(tar_file, clean)
          {output, _} -> archive_error(output)
        end
      end)
    end
  end

  @impl true
  def branch_head(repo_slug, branch), do: branch_head(repo_slug, branch, [])

  @doc "`branch_head/2` with a `:repos` map override."
  def branch_head(repo_slug, branch, opts) do
    repos = repos(opts)

    with true <- Source.valid_branch?(branch) || {:error, :invalid_branch},
         {:ok, local} <- local_repo(repos, repo_slug) do
      case git(["-C", local, "rev-parse", "--verify", "--quiet", "refs/heads/#{branch}^{commit}"]) do
        {:error, _} = err -> err
        {sha, 0} -> {:ok, String.trim(sha)}
        {_, _} -> {:error, :ref_not_found}
      end
    end
  end

  defp repos(opts) do
    Keyword.get_lazy(opts, :repos, fn ->
      :platform |> Application.get_env(__MODULE__, []) |> Keyword.get(:repos, %{})
    end)
  end

  defp local_repo(repos, slug) do
    case Map.get(repos, slug) do
      local when is_binary(local) -> {:ok, local}
      _ -> {:error, :unknown_repo}
    end
  end

  defp git(args) do
    System.cmd("git", args, stderr_to_stdout: true)
  rescue
    e in ErlangError ->
      if e.original == :enoent, do: {:error, :git_unavailable}, else: {:error, :fetch_failed}
  end

  defp archive_error(output) do
    if output =~ "did not match any files",
      do: {:error, :path_not_found},
      else: {:error, :fetch_failed}
  end
end
