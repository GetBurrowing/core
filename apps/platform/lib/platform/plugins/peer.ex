defmodule Platform.Plugins.Peer do
  @moduledoc """
  The peer side of a cluster load, unload or mark (ADR 0065). `peer_sync/4`
  and `local_mark_changed/2` run inside the loader process
  (`Platform.Plugins.Loader`), which calls them from `handle_call/3` inside
  the same guard as every load, so they cannot race a local load.
  `fingerprint/1` and `off_detail/2` are shared with the caller's side, see
  `Platform.Plugins.Cluster`.
  """

  require Logger

  alias Platform.Plugins.Loader
  alias Platform.Plugins.Registry

  @doc false
  # The peer's side of Loader.peer_mark_changed/3; runs inside the loader process.
  def local_mark_changed(name, by) do
    case Enum.find(Registry.statuses(), &(&1.name == name)) do
      nil -> :not_seen
      status -> Registry.put_status_local(name, Map.put(status, :last_changed_by, by))
    end
  end

  @doc false
  # The peer action itself; runs inside the loader process (see Loader.call_peer_sync/4).
  def peer_sync(nil, _name, _action, _fingerprint), do: {:skipped, :plugins_off}
  def peer_sync("", _name, _action, _fingerprint), do: {:skipped, :plugins_off}

  def peer_sync(dir, name, :load, caller_fingerprint) do
    plugin_dir = if Loader.valid_name?(name), do: Path.join(dir, name)
    mine = plugin_dir && File.dir?(plugin_dir) && fingerprint(plugin_dir)

    cond do
      # No files here (no folder, or an empty one): keep whatever this node
      # had, record nothing. A node-local folder is not a reason to go off.
      mine in [nil, false] ->
        {:skipped, :no_files}

      mine == Registry.fingerprint(name) and Registry.active_module(name) != nil ->
        {:unchanged, :same_fingerprint}

      true ->
        if caller_fingerprint && caller_fingerprint != mine,
          do: Logger.info("[Plugins] #{name}: this node's files differ from the caller's")

        case Loader.reload(dir, name) do
          {:ok, _module} -> {:on, (Registry.status(name) || %{})[:version]}
          {:error, reason, _text} -> {:off, off_detail(name, reason)}
        end
    end
  end

  def peer_sync(_dir, name, :unload, _fingerprint) do
    if Registry.active_module(name) do
      :ok = Loader.unload(name)
      {:off, %{reason: "Switched off", previous_version_kept: false, version: nil}}
    else
      {:unchanged, :not_on}
    end
  end

  @doc false
  # What a failed load or unload leaves on this node; also used by Cluster for
  # the node that answered.
  def off_detail(name, reason) do
    kept? = Registry.active_module(name) != nil

    %{
      reason: reason,
      previous_version_kept: kept?,
      version: if(kept?, do: (Registry.status(name) || %{})[:version])
    }
  end

  @doc """
  The fingerprint of a plugin folder: the lowercase hex SHA-256 over every
  regular file's path relative to the folder and its contents, in path
  order. `nil` when the folder holds no file. Symbolic links are skipped.
  """
  @spec fingerprint(String.t()) :: String.t() | nil
  def fingerprint(plugin_dir) when is_binary(plugin_dir) do
    files =
      plugin_dir
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&regular_file?/1)
      |> Enum.map(&{Path.relative_to(&1, plugin_dir), &1})
      |> Enum.sort()

    if files == [] do
      nil
    else
      files
      |> Enum.reduce(:crypto.hash_init(:sha256), fn {rel, full}, acc ->
        content = File.read!(full)

        acc
        |> :crypto.hash_update(<<byte_size(rel)::64, rel::binary>>)
        |> :crypto.hash_update(<<byte_size(content)::64, content::binary>>)
      end)
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)
    end
  end

  defp regular_file?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end
end
