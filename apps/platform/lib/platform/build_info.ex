defmodule Platform.BuildInfo do
  @moduledoc """
  Reports the git commit the running release was built from (task 01a089d5).

  The commit travels INSIDE the artifact as `priv/build_commit`, written by
  `apps/platform/Dockerfile` from the `GIT_SHA` build arg before `mix release`
  snapshots `priv/`. It is deliberately not a runtime env var: an env var can
  be overridden by the container's EnvironmentFile and shows up in
  `podman inspect .Config.Env` alongside the secrets. No `git` subprocess and
  no `mix.exs` version is consulted.

  `commit/0` never raises and never returns an empty string; anything short
  of a readable, non-blank file yields `"unknown"`.

  `agent_host_tree/0` (task 01a27828 stage 4) is the agent-host content
  identity this release was built beside: the git tree id of
  `services/agent-host`, written by the same Dockerfile to
  `priv/agent_host_tree` from the `AGENT_HOST_TREE` build arg. Same rules.
  """

  @unknown "unknown"

  @doc """
  The build commit. `Application.get_env(:platform, :build_commit)` wins when
  set (test injection seam); otherwise `priv/build_commit` inside the app dir
  is read via `commit_from_file/1`.
  """
  @spec commit() :: String.t()
  def commit do
    case Application.get_env(:platform, :build_commit) do
      nil -> remembered("priv/build_commit")
      value -> value
    end
  end

  @doc """
  The agent-host tree id the release expects its agent host to run.
  `Application.get_env(:platform, :agent_host_tree)` wins when set (test
  injection seam); otherwise `priv/agent_host_tree` inside the app dir is read
  via `commit_from_file/1`, so a missing, empty or blank file is `"unknown"`.
  """
  @spec agent_host_tree() :: String.t()
  def agent_host_tree do
    case Application.get_env(:platform, :agent_host_tree) do
      nil -> remembered("priv/agent_host_tree")
      value -> value
    end
  end

  # Read once: `/health` asks on every request. Both the path and the file could make it
  # wait for the drive, the path for the process that loads code (task 01a2ad41).
  defp remembered(file) do
    key = {__MODULE__, file}

    with nil <- :persistent_term.get(key, nil) do
      value = commit_from_file(Application.app_dir(:platform, file))
      :persistent_term.put(key, value)
      value
    end
  end

  @doc """
  Reads a build-commit file. A missing or unreadable path, an empty file, or a
  whitespace-only file all yield `"unknown"`; surrounding whitespace (e.g. a
  trailing newline) is trimmed.
  """
  @spec commit_from_file(Path.t()) :: String.t()
  def commit_from_file(path) do
    case File.read(path) do
      {:ok, contents} ->
        case String.trim(contents) do
          "" -> @unknown
          sha -> sha
        end

      {:error, _} ->
        @unknown
    end
  end
end
