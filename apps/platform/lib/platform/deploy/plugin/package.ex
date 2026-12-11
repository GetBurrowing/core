defmodule Platform.Deploy.Plugin.Package do
  @moduledoc """
  Turns a plugin's fetched files into a publishable package for the plugin
  directory (`Platform.Plugins.Directory`): the checked file map, the
  author-chosen version and the digest.

  It applies core's existing plugin rules and writes none of its own:

    * the name: `Platform.Plugins.Files.check_name/1`;
    * every path: `Platform.Plugins.Files.check_path/1` (segments and the
      extension allow-list);
    * every file is UTF-8 text of at most `Files.max_file_bytes/0`, and the
      plugin at most `Files.max_plugin_bytes/0` in total (the limits, error
      atoms and messages of `Files.write/5`);
    * at least one `lib/**/*.ex`, the files the loader compiles;
    * `Platform.Plugins.Namespace.check/3`, the loader's parse-only namespace
      guard, over those files: every module sits under `Plugins.<CamelName>`;
    * a version: the extension module (the one declaring
      `@behaviour Platform.Extension`, or any module when none does) defines
      `def version, do: "<literal>"` (ADR 0065's `version/0`). It is read
      from the AST; a missing, ambiguous or non-literal version is
      `:missing_version`. A required, author-chosen version is what makes the
      directory's no-overwrite rule meaningful: changed code under an
      unbumped version is refused there as `:version_exists`.

  The digest is `Platform.Plugins.Peer.fingerprint_files/1`.

  ## No compile step

  Nothing here compiles or loads plugin code: compiling would define the
  plugin's modules inside the platform VM. Compile and contract checks are
  the loader's job when an install loads the plugin, which is outside the
  deploy strategy. `Namespace.check/3` only parses.
  """

  alias Platform.Plugins.{Files, Loader, Namespace, Peer}

  @type package :: %{
          name: String.t(),
          version: String.t(),
          files: %{String.t() => String.t()},
          digest: String.t(),
          byte_size: non_neg_integer()
        }

  @lib_source ~r{\Alib/(?:[^/.][^/]*/)*[^/.][^/]*\.ex\z}

  @doc """
  Builds the package for plugin `name` from `files`
  (`[{relative_path, content}]` or a map). `{:ok, package}` or
  `{:error, reason_atom, message}`.
  """
  @spec build(term(), [{String.t(), binary()}] | map()) ::
          {:ok, package()} | {:error, atom(), String.t()}
  def build(name, files) do
    files = if is_map(files), do: Enum.to_list(files), else: files

    with :ok <- Files.check_name(name),
         :ok <- check_present(files),
         :ok <- check_each(files),
         {:ok, total} <- check_total(files),
         {:ok, sources} <- lib_sources(files),
         :ok <- check_namespace(name, sources),
         {:ok, version} <- read_version(sources) do
      {:ok,
       %{
         name: name,
         version: version,
         files: Map.new(files),
         digest: Peer.fingerprint_files(files),
         byte_size: total
       }}
    end
  end

  defp check_present([_ | _] = files) do
    if Enum.all?(files, &match?({rel, content} when is_binary(rel) and is_binary(content), &1)),
      do: check_unique(files),
      else: {:error, :invalid_files, "files must be {path, content} pairs of strings"}
  end

  defp check_present(_), do: {:error, :no_files, "the plugin folder holds no files"}

  defp check_unique(files) do
    if length(Enum.uniq_by(files, &elem(&1, 0))) == length(files),
      do: :ok,
      else: {:error, :invalid_files, "a path appears twice"}
  end

  defp check_each(files) do
    Enum.reduce_while(files, :ok, fn {rel, content}, :ok ->
      with {:ok, _segments} <- Files.check_path(rel),
           :ok <- check_content(rel, content) do
        {:cont, :ok}
      else
        {:error, reason, message} -> {:halt, {:error, reason, "#{safe(rel)}: #{message}"}}
      end
    end)
  end

  defp check_content(_rel, content) do
    cond do
      byte_size(content) > Files.max_file_bytes() ->
        {:error, :too_large, "a file is at most #{Files.max_file_bytes()} bytes"}

      not String.valid?(content) ->
        {:error, :not_text, "content must be UTF-8 text"}

      true ->
        :ok
    end
  end

  defp check_total(files) do
    total = Enum.reduce(files, 0, fn {_rel, content}, acc -> acc + byte_size(content) end)

    if total > Files.max_plugin_bytes(),
      do: {:error, :too_large, "a plugin is at most #{Files.max_plugin_bytes()} bytes in total"},
      else: {:ok, total}
  end

  defp lib_sources(files) do
    case files |> Enum.filter(fn {rel, _} -> Regex.match?(@lib_source, rel) end) |> Enum.sort() do
      [] -> {:error, :no_source_files, "lib/ has no .ex files"}
      sources -> {:ok, sources}
    end
  end

  # Namespace.check/3 reads files from disk, so the sources are written to a
  # private scratch folder (their paths already passed check_path/1) and
  # parsed there. Nothing is compiled.
  defp check_namespace(name, sources) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "plugin-package-#{System.unique_integer([:positive])}-#{:erlang.phash2(make_ref())}"
      )

    try do
      paths =
        for {rel, content} <- sources do
          full = Path.join(dir, rel)
          File.mkdir_p!(Path.dirname(full))
          File.write!(full, content)
          full
        end

      case Namespace.check(paths, dir, Loader.namespace(name)) do
        :ok -> :ok
        {:error, "Module outside namespace", text, _} -> {:error, :outside_namespace, text}
        {:error, _reason, text, _} -> {:error, :syntax_error, text}
      end
    after
      File.rm_rf(dir)
    end
  end

  # ── version/0 ───────────────────────────────────────────────────────

  defp read_version(sources) do
    modules = Enum.flat_map(sources, fn {_rel, content} -> modules(content) end)

    candidates =
      case Enum.filter(modules, & &1.extension?) do
        [] -> modules
        extension_modules -> extension_modules
      end

    case Enum.flat_map(candidates, & &1.versions) do
      [] ->
        {:error, :missing_version,
         "the extension module must define `def version, do: \"<version>\"`"}

      [{:literal, version}] when version != "" ->
        {:ok, version}

      [_one] ->
        {:error, :missing_version,
         "version/0 must return a non-empty string literal, e.g. `def version, do: \"1.0.0\"`"}

      _many ->
        {:error, :missing_version, "version/0 is defined more than once"}
    end
  end

  # [%{extension?, versions: [{:literal, v} | :non_literal]}] per defmodule.
  # The namespace check already proved every file parses.
  defp modules(content) do
    {:ok, ast} = Code.string_to_quoted(content)

    {_ast, found} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [_name, [do: body]]} = node, acc ->
          {node, [describe_module(body) | acc]}

        node, acc ->
          {node, acc}
      end)

    found
  end

  # Only the module's own top-level body: nested modules are visited on
  # their own by the prewalk.
  defp describe_module(body) do
    exprs =
      case body do
        {:__block__, _, exprs} -> exprs
        expr -> [expr]
      end

    %{
      extension?: Enum.any?(exprs, &extension_behaviour?/1),
      versions: Enum.flat_map(exprs, &version_def/1)
    }
  end

  defp extension_behaviour?(
         {:@, _, [{:behaviour, _, [{:__aliases__, _, [:Platform, :Extension]}]}]}
       ),
       do: true

  defp extension_behaviour?(_), do: false

  defp version_def({:def, _, [{:version, _, args}, [do: body]]}) when args in [nil, []],
    do: [if(is_binary(body), do: {:literal, body}, else: :non_literal)]

  defp version_def({:def, _, [{:version, _, args} | _]}) when args in [nil, []],
    do: [:non_literal]

  defp version_def(_), do: []

  # A path that failed check_path/1 may hold anything; never echo bytes that
  # are not printable UTF-8.
  defp safe(rel) when is_binary(rel) do
    if String.valid?(rel) and String.printable?(rel), do: rel, else: inspect(rel)
  end
end
