defmodule Platform.Deploy.Plugin.GhSource do
  @moduledoc """
  The default `Platform.Deploy.Plugin.Source`: downloads the repository
  tarball at the commit with `gh api repos/<owner>/<name>/tarball/<sha>`
  into a private directory under `System.tmp_dir!/0`, then reads the plugin
  folder out of it with `Platform.Deploy.Plugin.Tarball`, which refuses
  absolute, `..`, symbolic-link and hard-link entries. Nothing is
  extracted to disk.

  `gh` carries its own credentials; no token is ever passed, built into a
  URL or logged, and neither the tarball nor any file content is logged.

  ## Missing binary

  `System.cmd("gh", ...)` raises `ErlangError` `:enoent` when the CLI is
  absent. That is caught and returned as `{:error, :gh_unavailable}`, the
  way `Platform.Tasks.BranchProvisioner.GhRunner` guards it.

  ## Test seam

  `fetch/4` takes `runner: fun`, called as `fun.(args, tar_file)` with the
  `gh` argument list; it writes the tarball to `tar_file` and returns `:ok`
  or `{:error, reason}`.
  """

  @behaviour Platform.Deploy.Plugin.Source

  require Logger

  alias Platform.Deploy.Plugin.{Source, Tarball}

  @impl true
  def fetch(repo_slug, sha, path), do: fetch(repo_slug, sha, path, [])

  @doc "`fetch/3` with a `:runner` override (tests)."
  def fetch(repo_slug, sha, path, opts) do
    runner = Keyword.get(opts, :runner, &run_gh/2)

    with :ok <- Source.check_args(repo_slug, sha, path) do
      Source.with_tmp_dir(fn dir ->
        tar_file = Path.join(dir, "source.tar.gz")

        case runner.(["api", "repos/#{repo_slug}/tarball/#{sha}"], tar_file) do
          :ok -> Tarball.plugin_files(tar_file, path)
          {:error, _} = err -> err
        end
      end)
    end
  end

  @impl true
  def branch_head(repo_slug, branch) do
    cond do
      Source.check_args(repo_slug, String.duplicate("0", 40), "x") != :ok ->
        {:error, :invalid_repo}

      not Source.valid_branch?(branch) ->
        {:error, :invalid_branch}

      true ->
        branch_runner().branch_head_sha(%{repo: repo_slug, branch: branch})
    end
  end

  # The branch provisioner's configured runner (`gh api .../git/ref/heads/<b>`
  # in production), so a branch head is read one way across core.
  defp branch_runner, do: Platform.Tasks.BranchProvisioner.runner()

  @doc false
  def run_gh(args, tar_file) do
    case System.find_executable("gh") do
      nil ->
        Logger.error(
          "[deploy.plugin] `gh` (GitHub CLI) not found on PATH; cannot fetch plugin source"
        )

        {:error, :gh_unavailable}

      gh ->
        try do
          {_, status} = System.cmd(gh, args, into: File.stream!(tar_file))

          if status == 0 do
            :ok
          else
            # Only the exit status: the output is the (partial) tarball or an
            # API error body, neither of which belongs in a log line.
            Logger.warning("[deploy.plugin] gh tarball download exited #{status}")
            {:error, :fetch_failed}
          end
        rescue
          e in ErlangError ->
            if e.original == :enoent, do: {:error, :gh_unavailable}, else: {:error, :fetch_failed}
        end
    end
  end
end
