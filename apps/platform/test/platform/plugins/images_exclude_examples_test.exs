defmodule Platform.Plugins.ImagesExcludeExamplesTest do
  @moduledoc """
  Nothing under the repo's `examples/` directory may reach an image
  (`0065-runtime-plugins.md § 8a. The example plugin (stage 5)`). Example runtime plugins
  live there precisely so that the ordinary image does not carry them: an
  install gets one only by copying it into its own plugins directory.

  Every Dockerfile and Containerfile in the repo is read (found by walking
  the tree, not with `git ls-files`: CI's Test job checks out without a
  `.git`), skipping `deps/`, `_build/`, `node_modules/` and dot-directories,
  which hold third-party files. A `COPY` or `ADD` fails the test when one of
  its sources is the whole build context (`.`, `./`, `*`, `./*`) or starts
  with `examples`. A `COPY --from=...` copies from another stage or image,
  not from the build context, and is skipped.

  The checker itself is tested on a synthetic Dockerfile first, so a
  checker that accepts everything cannot pass this file.
  """
  use ExUnit.Case, async: true

  @repo_root Path.expand("../../../../..", __DIR__)
  @skip_dirs ~w(deps _build node_modules)

  @doc false
  # Every offending source in `text`, as `{line_number, instruction}`.
  def offences(text) do
    text
    |> logical_lines()
    |> Enum.flat_map(fn {line_no, line} ->
      case Regex.run(~r/^\s*(COPY|ADD)\s+(.+)$/i, line) do
        [_, _verb, args] ->
          if Enum.any?(sources(args), &context_or_examples?/1),
            do: [{line_no, line |> String.replace(~r/\s+/, " ") |> String.trim()}],
            else: []

        _ ->
          []
      end
    end)
  end

  # Joins `\`-continued lines; keeps the number of the first line.
  defp logical_lines(text) do
    {done, pending} =
      text
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.reduce({[], nil}, fn {line, no}, {acc, pending} ->
        {start, joined} =
          case pending do
            nil -> {no, line}
            {start, prefix} -> {start, prefix <> " " <> line}
          end

        if String.ends_with?(String.trim_trailing(joined), "\\") do
          {acc, {start, String.trim_trailing(joined) |> String.trim_trailing("\\")}}
        else
          {[{start, joined} | acc], nil}
        end
      end)

    done = if pending, do: [pending | done], else: done
    Enum.reverse(done)
  end

  defp sources(args) do
    args = String.trim(args)

    {flags, rest} =
      args
      |> String.split(~r/\s+/, trim: true)
      |> Enum.split_while(&String.starts_with?(&1, "--"))

    cond do
      Enum.any?(flags, &String.starts_with?(&1, "--from")) ->
        []

      String.starts_with?(Enum.join(rest, " "), "[") ->
        case Jason.decode(Enum.join(rest, " ")) do
          {:ok, [_ | _] = list} -> Enum.drop(list, -1)
          _ -> []
        end

      true ->
        Enum.drop(rest, -1)
    end
  end

  defp context_or_examples?(source) do
    source = String.trim(source, "\"")

    source in [".", "./", "*", "./*"] or
      Regex.match?(~r{\A(\./)?examples(/|\z)}, source)
  end

  defp dockerfiles(dir) do
    dir
    |> File.ls!()
    |> Enum.flat_map(fn entry ->
      path = Path.join(dir, entry)

      cond do
        String.starts_with?(entry, ".") or entry in @skip_dirs ->
          []

        File.dir?(path) and not symlink?(path) ->
          dockerfiles(path)

        dockerfile_name?(entry) ->
          [path]

        true ->
          []
      end
    end)
  end

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  defp dockerfile_name?(name) do
    Regex.match?(~r/\A(Dockerfile|Containerfile)(\..+)?\z/, name) or
      Regex.match?(~r/\.(Dockerfile|Containerfile)\z/i, name)
  end

  describe "the checker" do
    test "names a COPY or ADD of the build context or of examples, and nothing else" do
      text = """
      FROM base AS build
      COPY apps/platform/lib lib
      COPY --from=build /app/examples /srv/x
      COPY . /app
      ADD ./ /app
      COPY --chown=app:app examples/plugins /plugins
      COPY ./examples /x
      COPY ["examples/plugins", "/plugins"]
      COPY apps/platform/mix.exs \\
           examples \\
           /app/
      ADD * /app/
      COPY docs/examples-of-things /x
      COPY apps/examples_app /x
      RUN cp -r examples /x
      """

      assert offences(text) == [
               {4, "COPY . /app"},
               {5, "ADD ./ /app"},
               {6, "COPY --chown=app:app examples/plugins /plugins"},
               {7, "COPY ./examples /x"},
               {8, ~s(COPY ["examples/plugins", "/plugins"])},
               {9, "COPY apps/platform/mix.exs examples /app/"},
               {12, "ADD * /app/"}
             ]
    end
  end

  describe "the repo" do
    test "finds the image Dockerfiles (positive control for the walk)" do
      found = @repo_root |> dockerfiles() |> Enum.map(&Path.relative_to(&1, @repo_root))

      for expected <- ["apps/platform/Dockerfile", "apps/burrow_release/Dockerfile"] do
        assert expected in found, "expected to find #{expected}; found #{inspect(found)}"
      end
    end

    test "no Dockerfile or Containerfile copies the build context or examples/" do
      offending =
        for path <- dockerfiles(@repo_root),
            {line_no, line} <- offences(File.read!(path)) do
          "#{Path.relative_to(path, @repo_root)}:#{line_no}: #{line}"
        end

      assert offending == [],
             "these instructions would copy examples/ into an image:\n" <>
               Enum.join(offending, "\n")
    end
  end
end
