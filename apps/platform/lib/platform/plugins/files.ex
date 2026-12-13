defmodule Platform.Plugins.Files do
  @moduledoc """
  Reads and writes the files of one runtime plugin for the `plugins` tool
  bundle (`0065-runtime-plugins.md § 8. Authoring path and authority (stage 4)`). Core is the only writer of the plugins directory:
  agents reach it through these functions and nothing else.

  Every path is relative to the plugin folder `<plugins dir>/<name>/`:

    * `name` must match the loader's `^[a-z][a-z0-9_]{0,31}$`;
    * a path is one or more `/`-separated segments, none empty, `.` or
      `..`, none carrying a backslash or NUL, none starting with `~`, all
      UTF-8, and it may not start with `/`;
    * the file's extension is one of `#{Enum.join(~w(.ex .exs .js .mjs .css .svg .md .json), " ")}`;
    * no level between the plugin folder and the file, the plugin folder
      included, may be a symbolic link (every level is `lstat`ed, none is
      followed), and the file itself must be a regular file;
    * a file is at most #{256_000} bytes of UTF-8 text, and a plugin at most
      #{2_000_000} bytes in total.

  This module is the ONE path guard for plugin files: `check_segments/1`
  (the segment rules) and `regular_file/3` (the `lstat` walk) are also what
  `Platform.Plugins.Assets` calls for `/plugin-assets/...`, which adds only
  its own extension allow-list and the plugin-is-on check.

  These refusals keep a tool call inside the plugin folder. They are not a
  boundary around the plugin itself, which runs with core's full authority
  once it is loaded (`0065-runtime-plugins.md § 5. What a plugin can reach`).
  """

  alias Platform.Plugins.Loader

  @extensions ~w(.ex .exs .js .mjs .css .svg .md .json)
  @max_file_bytes 256_000
  @max_plugin_bytes 2_000_000

  @type error :: {:error, atom(), String.t()}

  @doc "The file extensions a plugin file may have."
  def extensions, do: @extensions

  @doc "The largest file, in bytes."
  def max_file_bytes, do: @max_file_bytes

  @doc "The largest plugin (every file together), in bytes."
  def max_plugin_bytes, do: @max_plugin_bytes

  @doc "Checks a plugin name. `:ok` or `{:error, :invalid_name, message}`."
  @spec check_name(term()) :: :ok | error()
  def check_name(name) do
    if Loader.valid_name?(name),
      do: :ok,
      else:
        {:error, :invalid_name,
         "plugin name must match ^[a-z][a-z0-9_]{0,31}$ (a lowercase letter, then lowercase letters, digits or _)"}
  end

  @doc "Splits and checks a relative path. `{:ok, segments}` or an error."
  @spec check_path(term()) :: {:ok, [String.t()]} | error()
  def check_path(path) when is_binary(path) do
    segments = String.split(path, "/")

    cond do
      path == "" ->
        invalid_path("path is empty")

      String.starts_with?(path, "/") ->
        invalid_path("path must be relative to the plugin folder")

      true ->
        with :ok <- check_segments(segments) do
          if Path.extname(path) in @extensions,
            do: {:ok, segments},
            else: invalid_path("file extension must be one of " <> Enum.join(@extensions, " "))
        end
    end
  end

  def check_path(_path), do: invalid_path("path must be a string")

  defp invalid_path(message), do: {:error, :invalid_path, message}

  @doc """
  Checks the segments of a path relative to a plugin folder, with no
  extension rule. `:ok`, or `{:error, :invalid_path, message}` when the list
  is empty or a segment is not a string, is empty, `.` or `..`, carries a
  `/`, a backslash or a NUL, starts with `~`, or is not UTF-8. Nothing is
  ever joined from a segment that could climb.
  """
  @spec check_segments(term()) :: :ok | error()
  def check_segments([_ | _] = segments) do
    cond do
      not Enum.all?(segments, &is_binary/1) ->
        invalid_path("path segments must be strings")

      not Enum.all?(segments, &String.valid?/1) ->
        invalid_path("path must be UTF-8")

      Enum.any?(segments, &String.contains?(&1, ["\\", <<0>>])) ->
        invalid_path("path may not contain a backslash or NUL")

      Enum.any?(segments, &(&1 in ["", ".", ".."] or String.contains?(&1, "/"))) ->
        invalid_path("path may not contain empty, `.` or `..` segments")

      Enum.any?(segments, &String.starts_with?(&1, "~")) ->
        invalid_path("path segments may not start with `~`")

      true ->
        :ok
    end
  end

  def check_segments(_segments), do: invalid_path("path is empty")

  @doc """
  The regular file at `segments` (already checked with `check_segments/1`)
  inside plugin `name`'s folder under `dir`: `{:ok, absolute_path, stat}`, or
  an error. Every level from the plugin folder down is `lstat`ed and none is
  followed, so a symbolic link anywhere on the way, the plugin folder
  included, is refused; the plugins directory itself may be a link (the
  install chose it).
  """
  @spec regular_file(String.t(), String.t(), [String.t()]) ::
          {:ok, String.t(), File.Stat.t()} | error()
  def regular_file(dir, name, segments) do
    with :ok <- check_no_links(dir, name, segments) do
      full = Path.join([dir, name | segments])

      case File.lstat(full) do
        {:ok, %File.Stat{type: :regular} = stat} ->
          {:ok, full, stat}

        _ ->
          {:error, :not_found, "#{Enum.join(segments, "/")} does not exist in plugin #{name}"}
      end
    end
  end

  @doc "Whether plugin `name` has a folder under `dir` (a real directory, not a link)."
  @spec exists?(String.t(), String.t()) :: boolean()
  def exists?(dir, name), do: lstat_type(Path.join(dir, name)) == :directory

  @doc "Reads one file. `{:ok, content}` or an error."
  @spec read(String.t(), String.t(), String.t()) :: {:ok, String.t()} | error()
  def read(dir, name, path) do
    with :ok <- check_name(name),
         {:ok, segments} <- check_path(path),
         {:ok, full} <- existing_file(dir, name, segments),
         {:ok, content} <- read_file(full) do
      if String.valid?(content),
        do: {:ok, content},
        else: {:error, :not_text, "#{path} is not UTF-8 text"}
    end
  end

  @doc """
  Creates or replaces one file, creating the plugin folder and any missing
  directory on the way. Returns `{:ok, %{bytes, plugin_bytes}}` or an error.

  `opts` is a test seam: `:mkdir_p` replaces `File.mkdir_p/1` for the
  plugins folder itself.
  """
  @spec write(String.t(), String.t(), String.t(), term(), keyword()) ::
          {:ok, map()} | error()
  def write(dir, name, path, content, opts \\ []) do
    mkdir_p = Keyword.get(opts, :mkdir_p, &File.mkdir_p/1)

    with :ok <- check_name(name),
         {:ok, segments} <- check_path(path),
         :ok <- check_content(content),
         :ok <- check_no_links(dir, name, segments),
         {:ok, plugin_bytes} <- check_plugin_size(dir, name, segments, byte_size(content)),
         :ok <- make_dirs(dir, name, Enum.drop(segments, -1), mkdir_p) do
      full = Path.join([dir, name | segments])
      tmp = Path.join(Path.dirname(full), ".write-#{System.unique_integer([:positive])}.tmp")

      case File.write(tmp, content) do
        :ok ->
          case File.rename(tmp, full) do
            :ok ->
              {:ok, %{bytes: byte_size(content), plugin_bytes: plugin_bytes}}

            {:error, reason} ->
              File.rm(tmp)
              {:error, :io, "could not write #{path}: #{:file.format_error(reason)}"}
          end

        {:error, reason} ->
          {:error, :io, "could not write #{path}: #{:file.format_error(reason)}"}
      end
    end
  end

  @doc "Deletes one file. `:ok` or an error."
  @spec delete(String.t(), String.t(), String.t()) :: :ok | error()
  def delete(dir, name, path) do
    with :ok <- check_name(name),
         {:ok, segments} <- check_path(path),
         {:ok, full} <- existing_file(dir, name, segments) do
      case File.rm(full) do
        :ok ->
          :ok

        {:error, reason} ->
          {:error, :io, "could not delete #{path}: #{:file.format_error(reason)}"}
      end
    end
  end

  @doc """
  Every regular file of plugin `name`, `[%{path, bytes}]` sorted by path.
  Symbolic links are skipped and never followed.
  """
  @spec list(String.t(), String.t()) :: [%{path: String.t(), bytes: non_neg_integer()}]
  def list(dir, name) do
    root = Path.join(dir, name)
    if lstat_type(root) == :directory, do: walk(root, "") |> Enum.sort_by(& &1.path), else: []
  end

  defp walk(root, rel) do
    case File.ls(Path.join(root, rel)) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          child = if rel == "", do: entry, else: rel <> "/" <> entry

          case File.lstat(Path.join(root, child)) do
            {:ok, %File.Stat{type: :directory}} -> walk(root, child)
            {:ok, %File.Stat{type: :regular, size: size}} -> [%{path: child, bytes: size}]
            _ -> []
          end
        end)

      _ ->
        []
    end
  end

  defp check_content(content) when is_binary(content) do
    cond do
      byte_size(content) > @max_file_bytes ->
        {:error, :too_large, "a file is at most #{@max_file_bytes} bytes"}

      not String.valid?(content) ->
        {:error, :not_text, "content must be UTF-8 text"}

      true ->
        :ok
    end
  end

  defp check_content(_content), do: {:error, :invalid_content, "content must be a string"}

  defp check_plugin_size(dir, name, segments, new_bytes) do
    target = Enum.join(segments, "/")
    others = dir |> list(name) |> Enum.reject(&(&1.path == target)) |> Enum.map(& &1.bytes)
    total = Enum.sum(others) + new_bytes

    if total > @max_plugin_bytes,
      do: {:error, :too_large, "a plugin is at most #{@max_plugin_bytes} bytes in total"},
      else: {:ok, total}
  end

  # Every level from the plugin folder down to the file: none may be a link;
  # the levels that exist must be directories, and the file (if it exists) a
  # regular file.
  defp check_no_links(dir, name, segments) do
    levels = levels(dir, name, segments)
    {dirs, [file]} = Enum.split(levels, -1)

    with :ok <- check_dirs(dirs) do
      case lstat_type(file) do
        nil -> :ok
        :regular -> :ok
        :symlink -> {:error, :invalid_path, "path goes through a symbolic link"}
        _ -> {:error, :invalid_path, "path is not a regular file"}
      end
    end
  end

  defp check_dirs(dirs) do
    Enum.reduce_while(dirs, :ok, fn level, :ok ->
      case lstat_type(level) do
        nil -> {:cont, :ok}
        :directory -> {:cont, :ok}
        :symlink -> {:halt, {:error, :invalid_path, "path goes through a symbolic link"}}
        _ -> {:halt, {:error, :invalid_path, "a parent of the path is not a directory"}}
      end
    end)
  end

  defp existing_file(dir, name, segments) do
    with {:ok, full, _stat} <- regular_file(dir, name, segments), do: {:ok, full}
  end

  # [<dir>/<name>, <dir>/<name>/a, <dir>/<name>/a/b, ..., <dir>/<name>/a/b/file]
  defp levels(dir, name, segments) do
    root = Path.join(dir, name)

    {paths, _} =
      Enum.map_reduce(segments, root, fn seg, acc ->
        {Path.join(acc, seg), Path.join(acc, seg)}
      end)

    [root | paths]
  end

  # The plugins directory itself is the install's: create it if the install
  # named one that does not exist yet. When that fails (a read-only volume,
  # a data folder the app may not write) say why, with the reason only and
  # never the path. Below it, one level at a time.
  defp make_dirs(dir, name, dir_segments, mkdir_p) do
    case mkdir_p.(dir) do
      :ok ->
        make_levels(dir, name, dir_segments)

      {:error, reason} ->
        {:error, :io, "could not create the plugins folder: #{:file.format_error(reason)}"}
    end
  end

  defp make_levels(dir, name, dir_segments) do
    Enum.reduce_while(levels(dir, name, dir_segments), :ok, fn level, :ok ->
      case File.mkdir(level) do
        :ok ->
          {:cont, :ok}

        {:error, :eexist} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, :io, "could not create a folder: #{:file.format_error(reason)}"}}
      end
    end)
  end

  defp read_file(full) do
    case File.read(full) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, :io, "could not read the file: #{:file.format_error(reason)}"}
    end
  end

  defp lstat_type(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: type}} -> type
      {:error, _} -> nil
    end
  end
end
