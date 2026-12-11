defmodule Platform.Deploy.Plugin.Source do
  @moduledoc """
  Where the `plugin` deploy strategy reads a plugin's files from: the
  plugin folder `path` of repository `repo_slug` (`owner/name`) at commit
  `sha`.

  `fetch/3` returns every regular file under `path` as
  `{path_relative_to_the_plugin_folder, content}`, or `{:error, reason}`
  with an atom reason. Nothing is compiled or loaded.

  The implementation is `Application.get_env(:platform, :plugin_source)`,
  default `Platform.Deploy.Plugin.GhSource`. `Platform.Deploy.Plugin.LocalGitSource`
  exists for tests and the e2e rig only.
  """

  alias Platform.Plugins.Files

  @type files :: [{String.t(), binary()}]
  @type reason ::
          :invalid_repo
          | :invalid_sha
          | :invalid_path
          | :gh_unavailable
          | :git_unavailable
          | :unknown_repo
          | :fetch_failed
          | :not_a_tarball
          | :unsafe_entry
          | :link_entry
          | :unsupported_entry
          | :too_large
          | :path_not_found

  @callback fetch(repo_slug :: String.t(), sha :: String.t(), path :: String.t()) ::
              {:ok, files()} | {:error, reason()}

  @doc """
  The commit `branch` of `repo_slug` points at now: `{:ok, sha}` or
  `{:error, reason}`. The plugin publisher uses it to pin a publish with no
  recorded branch tip, and to refuse one whose branch has moved since the
  tip was recorded.
  """
  @callback branch_head(repo_slug :: String.t(), branch :: String.t()) ::
              {:ok, String.t()} | {:error, term()}

  @doc "The configured implementation."
  @spec impl() :: module()
  def impl, do: Application.get_env(:platform, :plugin_source, Platform.Deploy.Plugin.GhSource)

  @doc "Fetches through the configured implementation."
  @spec fetch(String.t(), String.t(), String.t()) :: {:ok, files()} | {:error, reason()}
  def fetch(repo_slug, sha, path), do: impl().fetch(repo_slug, sha, path)

  @doc "Reads a branch head through the configured implementation."
  @spec branch_head(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def branch_head(repo_slug, branch), do: impl().branch_head(repo_slug, branch)

  @branch_pattern ~r/\A[A-Za-z0-9][A-Za-z0-9._\/-]*\z/

  @doc "Whether `branch` is a plain branch name (no `..`, no leading `-` or `/`)."
  @spec valid_branch?(term()) :: boolean()
  def valid_branch?(branch) do
    is_binary(branch) and Regex.match?(@branch_pattern, branch) and
      not String.contains?(branch, "..") and not String.ends_with?(branch, "/")
  end

  @repo_pattern ~r/\A[A-Za-z0-9][A-Za-z0-9_.-]*\/[A-Za-z0-9_.-]+\z/
  @sha_pattern ~r/\A[0-9a-f]{40}\z/

  @doc """
  Checks the three arguments every implementation takes: `owner/name`, a
  full 40-hex commit sha, and a relative plugin folder path with no `.`,
  `..` or empty segment (`Platform.Plugins.Files.check_segments/1`).
  """
  @spec check_args(term(), term(), term()) :: :ok | {:error, reason()}
  def check_args(repo_slug, sha, path) do
    cond do
      not (is_binary(repo_slug) and Regex.match?(@repo_pattern, repo_slug)) ->
        {:error, :invalid_repo}

      not (is_binary(sha) and Regex.match?(@sha_pattern, sha)) ->
        {:error, :invalid_sha}

      not is_binary(path) or String.starts_with?(path, "/") ->
        {:error, :invalid_path}

      Files.check_segments(String.split(String.trim_trailing(path, "/"), "/")) != :ok ->
        {:error, :invalid_path}

      true ->
        :ok
    end
  end

  @doc false
  # A fresh private directory under System.tmp_dir!/0, removed after `fun`.
  def with_tmp_dir(fun) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "plugin-source-#{System.unique_integer([:positive])}-#{:erlang.phash2(make_ref())}"
      )

    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)

    try do
      fun.(dir)
    after
      File.rm_rf(dir)
    end
  end
end
