defmodule Platform.Plugins.Assets do
  @moduledoc """
  The files a runtime plugin serves to the browser
  (`0065-runtime-plugins.md § 6. Pages, assets, the rail entry and admin status (stage 3)`).

  A plugin may ship an `assets/` folder beside its `lib/`. Core serves files
  from it at `/plugin-assets/<plugin>/<path>` (`PlatformWeb.PluginAssetController`)
  and nowhere else. `resolve/2` is the one place that decides whether a
  request maps to a file, and it refuses:

    * a plugin that is not ON right now (`Platform.Plugins.Registry.active_module/1`),
      or an invalid plugin name;
    * a path segment that is empty, `.`, `..`, or carries a backslash, a NUL
      or a leading `~`; nothing is ever joined from a segment that could climb;
    * any extension other than `.js`, `.mjs`, `.css` and `.svg`;
    * a symbolic link ANYWHERE between the plugin folder and the file,
      including `assets/` itself, so a link cannot point the route outside
      the plugin's own folder;
    * anything that is not a regular file.

  The plugins directory itself may be a link: the install chose it.

  This is about what the route SERVES, not about what a plugin can do. A
  runtime plugin runs with core's full authority
  (`0065-runtime-plugins.md § 5. What a plugin can reach`); the refusals
  stop a request path from reading outside a plugin's assets, nothing more.
  """

  alias Platform.Plugins.{Config, Loader, Registry}

  @content_types %{
    ".js" => "text/javascript",
    ".mjs" => "text/javascript",
    ".css" => "text/css",
    ".svg" => "image/svg+xml"
  }

  # What a rail item's `icon_path` may contain: it is interpolated into a
  # CSS `url(...)`, so no quote, paren, space or backslash can reach it.
  @icon_path ~r{\A[A-Za-z0-9_\-]+(/[A-Za-z0-9_\-]+)*\.svg\z}

  @doc "The extensions the asset route serves, with their content types."
  @spec content_types() :: %{String.t() => String.t()}
  def content_types, do: @content_types

  @doc """
  The file behind `/plugin-assets/<name>/<segments>` for a plugin that is on:
  `{:ok, %{path: absolute_path, content_type: type, stat: %File.Stat{}}}`,
  else `:error`. See the moduledoc for every refusal.
  """
  @spec resolve(String.t(), [String.t()]) :: {:ok, map()} | :error
  def resolve(name, segments) when is_binary(name) and is_list(segments) do
    with dir when is_binary(dir) <- Config.plugins_dir(),
         true <- Loader.valid_name?(name),
         module when not is_nil(module) <- Registry.active_module(name),
         true <- segments != [] and Enum.all?(segments, &safe_segment?/1),
         {:ok, type} <- Map.fetch(@content_types, Path.extname(List.last(segments))),
         {:ok, path, stat} <- walk(Path.join(dir, name), ["assets" | segments]) do
      {:ok, %{path: path, content_type: type, stat: stat}}
    else
      _ -> :error
    end
  end

  def resolve(_name, _segments), do: :error

  @doc "Whether plugin `name` (on) ships `assets/<file>`."
  @spec exists?(String.t(), String.t()) :: boolean()
  def exists?(name, file) when is_binary(file),
    do: match?({:ok, _}, resolve(name, String.split(file, "/")))

  @doc """
  The URL of plugin `name`'s asset `file`, cache-busted with the plugin's
  last load time so a reload never serves stale code from a browser cache.
  """
  @spec url(String.t(), String.t()) :: String.t()
  def url(name, file), do: "/plugin-assets/#{name}/#{file}?v=#{stamp(name)}"

  @doc "Plugin `name`'s last successful load as unix seconds, or 0."
  @spec stamp(String.t()) :: non_neg_integer()
  def stamp(name) do
    case Registry.status(name) do
      %{loaded_at: %DateTime{} = at} -> DateTime.to_unix(at)
      _ -> 0
    end
  end

  @doc """
  The icon URL for a rail item's `icon_path` when it names an `.svg` the
  plugin (on) ships under `assets/`, else nil.
  """
  @spec icon_url(String.t(), term()) :: String.t() | nil
  def icon_url(name, icon_path) when is_binary(icon_path) do
    if Regex.match?(@icon_path, icon_path) and exists?(name, icon_path),
      do: url(name, icon_path)
  end

  def icon_url(_name, _icon_path), do: nil

  @doc "A strong ETag for a file from its modification time and size."
  @spec etag(File.Stat.t()) :: String.t()
  def etag(%File.Stat{mtime: mtime, size: size}) do
    hash =
      :crypto.hash(:sha256, :erlang.term_to_binary({mtime, size}))
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 22)

    ~s("#{hash}")
  end

  defp safe_segment?(segment) when is_binary(segment) do
    segment not in ["", ".", ".."] and not String.contains?(segment, ["\\", <<0>>, "/"]) and
      not String.starts_with?(segment, "~") and String.valid?(segment)
  end

  defp safe_segment?(_), do: false

  # Walks from the plugin folder down to the file one segment at a time with
  # lstat, so a symbolic link at any level is refused rather than followed.
  defp walk(base, segments) do
    case File.lstat(base) do
      {:ok, %File.Stat{type: :directory}} -> walk_down(base, segments)
      _ -> :error
    end
  end

  defp walk_down(path, [last]) do
    path = Path.join(path, last)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular} = stat} -> {:ok, path, stat}
      _ -> :error
    end
  end

  defp walk_down(path, [segment | rest]) do
    path = Path.join(path, segment)

    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory}} -> walk_down(path, rest)
      _ -> :error
    end
  end
end
