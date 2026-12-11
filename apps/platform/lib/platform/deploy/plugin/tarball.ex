defmodule Platform.Deploy.Plugin.Tarball do
  @moduledoc """
  Reads one plugin folder out of a gzipped tar archive whose entries all
  sit under a single top-level directory (a GitHub tarball, or
  `git archive --prefix=<dir>/`). Shared by `Platform.Deploy.Plugin.GhSource`
  and `Platform.Deploy.Plugin.LocalGitSource`.

  The archive is never extracted to disk. Its table is read first and the
  whole archive is refused when:

    * any entry is absolute or has a `..` segment (`:unsafe_entry`);
    * an entry under the plugin folder is a symbolic or hard link
      (`:link_entry`) or anything else that is not a regular file or a
      directory (`:unsupported_entry`);
    * the regular files under the plugin folder total more than
      `Platform.Plugins.Files.max_plugin_bytes/0` (`:too_large`).

  Only then are the selected regular files read into memory. No file
  content is ever logged.
  """

  alias Platform.Plugins.Files

  @doc """
  The regular files under `path` in the archive at `tar_file`, as
  `{path_relative_to_the_plugin_folder, content}` sorted by path.
  """
  @spec plugin_files(String.t(), String.t()) ::
          {:ok, [{String.t(), binary()}]} | {:error, atom()}
  def plugin_files(tar_file, path) do
    prefix = String.trim_trailing(path, "/") <> "/"

    with {:ok, table} <- table(tar_file),
         {:ok, selected} <- select(table, prefix),
         {:ok, contents} <- read(tar_file, selected) do
      files =
        for {raw, rel} <- selected do
          {rel, Map.fetch!(contents, raw)}
        end

      {:ok, Enum.sort(files)}
    end
  end

  defp table(tar_file) do
    case :erl_tar.table(String.to_charlist(tar_file), [:compressed, :verbose]) do
      {:ok, entries} -> {:ok, entries}
      {:error, _} -> {:error, :not_a_tarball}
    end
  end

  # [{raw_name_in_archive, rel}] of the regular files under the plugin folder.
  defp select(entries, prefix) do
    Enum.reduce_while(entries, {:ok, [], 0}, fn entry, {:ok, acc, total} ->
      {raw, name, type, size} = entry_fields(entry)

      cond do
        unsafe?(name) ->
          {:halt, {:error, :unsafe_entry}}

        true ->
          case in_plugin(name, prefix) do
            nil ->
              {:cont, {:ok, acc, total}}

            rel ->
              case type do
                :regular ->
                  total = total + size

                  if total > Files.max_plugin_bytes(),
                    do: {:halt, {:error, :too_large}},
                    else: {:cont, {:ok, [{raw, rel} | acc], total}}

                :directory ->
                  {:cont, {:ok, acc, total}}

                type when type in [:symlink, :link, :hard_link] ->
                  {:halt, {:error, :link_entry}}

                _other ->
                  {:halt, {:error, :unsupported_entry}}
              end
          end
      end
    end)
    |> case do
      {:ok, [], _} -> {:error, :path_not_found}
      {:ok, selected, _} -> {:ok, Enum.reverse(selected)}
      {:error, _} = err -> err
    end
  end

  defp entry_fields({name, type, size, _mtime, _mode, _uid, _gid}),
    do: {name, to_string_name(name), type, size}

  defp entry_fields(name), do: {name, to_string_name(name), :unknown, 0}

  # erl_tar hands names back as the archive's bytes in a charlist; a name
  # that is not valid UTF-8 is refused later by the path check.
  defp to_string_name(name) when is_binary(name), do: name

  defp to_string_name(name) when is_list(name) do
    :erlang.list_to_binary(name)
  rescue
    ArgumentError -> List.to_string(name)
  end

  defp unsafe?(name) do
    String.starts_with?(name, "/") or ".." in String.split(name, "/")
  end

  # The archive's single top-level directory is dropped; what is left must
  # start with the plugin folder's path.
  defp in_plugin(name, prefix) do
    case String.split(name, "/", parts: 2) do
      [_top, rest] ->
        if String.starts_with?(rest, prefix) do
          case String.replace_prefix(rest, prefix, "") do
            "" -> nil
            rel -> String.trim_trailing(rel, "/")
          end
        end

      _ ->
        nil
    end
  end

  defp read(tar_file, selected) do
    names = Enum.map(selected, fn {raw, _rel} -> raw end)

    case :erl_tar.extract(String.to_charlist(tar_file), [:compressed, :memory, {:files, names}]) do
      {:ok, pairs} ->
        {:ok, Map.new(pairs)}

      {:error, _} ->
        {:error, :not_a_tarball}
    end
  end
end
