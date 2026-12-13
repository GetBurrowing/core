defmodule Platform.Plugins.Namespace do
  @moduledoc """
  The namespace guard of the runtime plugin loader
  (`0065-runtime-plugins.md § 4. Namespace guard`): before anything
  compiles, every file of a plugin is parsed with `Code.string_to_quoted/2`
  and every `defmodule` / `defprotocol` (and `defimpl`, by its `for:`
  target) is resolved. A module outside `Plugins.<CamelName>`, or one whose
  name cannot be resolved without running code, refuses the whole plugin.

  It is a guard against mistakes, not a security boundary: code that runs
  at compile time can still define any module, and a plugin runs with
  core's full authority (`0065-runtime-plugins.md § 5. What a plugin can reach`).
  Split out of `Platform.Plugins.Loader`, which calls `check/3`.
  """

  @doc """
  Parses every file and refuses the plugin when one defines a module
  outside `namespace`: `:ok`, or the loader's failure tuple
  `{:error, reason, text, :none}` ("Module outside namespace", or "Failed to
  compile" for a file that does not parse). Paths in `text` are relative to
  `plugin_dir`.
  """
  @spec check([String.t()], String.t(), module()) :: :ok | {:error, String.t(), String.t(), :none}
  def check(files, plugin_dir, namespace) do
    Enum.reduce_while(files, :ok, fn file, :ok ->
      rel = Path.relative_to(file, plugin_dir)

      with {:ok, source} <- File.read(file),
           {:ok, ast} <- parse(source, rel) do
        case outside_namespace(ast, namespace) do
          [] ->
            {:cont, :ok}

          found ->
            text =
              Enum.map_join(found, "\n", fn {line, mod} ->
                "#{rel}:#{line}: #{mod} is outside #{inspect(namespace)}"
              end)

            {:halt, {:error, "Module outside namespace", text, :none}}
        end
      else
        {:error, {:syntax, text}} ->
          {:halt, {:error, "Failed to compile", text, :none}}

        {:error, reason} ->
          {:halt, {:error, "Failed to compile", "#{rel}: cannot read: #{inspect(reason)}", :none}}
      end
    end)
  end

  # A file that does not parse is reported as one summary line
  # (`<file>:<line>: syntax error: <message>`, the line the admin page's
  # head shows first) followed by the compiler's own diagnostic: the
  # position, the message and the source snippet with its markers, as
  # `mix compile` prints it. The file is named relative to the plugin
  # folder (`rel`), so the text never carries the volume path.
  defp parse(source, rel) do
    case Code.string_to_quoted(source, file: rel, columns: true) do
      {:ok, ast} ->
        {:ok, ast}

      {:error, {meta, message, token}} ->
        line = if is_list(meta), do: Keyword.get(meta, :line, 0), else: meta
        summary = "#{rel}:#{line}: #{format_parse_error(message, token)}"
        {:error, {:syntax, Enum.join([summary | diagnostic(source, rel)], "\n")}}
    end
  end

  defp diagnostic(source, rel) do
    Code.string_to_quoted!(source, file: rel, columns: true)
    []
  rescue
    error -> [String.trim_trailing(Exception.message(error))]
  end

  defp format_parse_error({prefix, suffix}, token), do: "syntax error: #{prefix}#{token}#{suffix}"
  defp format_parse_error(message, token), do: "syntax error: #{message}#{token}"

  @doc """
  Every module `ast` defines outside `namespace`, as `[{line, name}]`.
  Resolves nesting, `alias` (including `as:` and multi-alias) and
  `__MODULE__`; a module whose name cannot be resolved without running code
  is reported too. `defprotocol` counts as a definition; `defimpl` counts as
  one when its `for:` target is outside the namespace.
  """
  @spec outside_namespace(Macro.t(), module()) :: [{non_neg_integer(), String.t()}]
  def outside_namespace(ast, namespace) do
    {_aliases, found} = scan(ast, nil, %{}, namespace, [])
    Enum.reverse(found)
  end

  defp scan({:__block__, _, exprs}, parent, aliases, ns, acc) do
    Enum.reduce(exprs, {aliases, acc}, fn expr, {aliases, acc} ->
      scan(expr, parent, aliases, ns, acc)
    end)
  end

  defp scan({kind, meta, [name_ast | rest]}, parent, aliases, ns, acc)
       when kind in [:defmodule, :defprotocol] do
    case resolve(name_ast, parent, aliases) do
      {:ok, mod} ->
        acc = if inside?(mod, ns), do: acc, else: [{meta[:line] || 0, inspect(mod)} | acc]
        nested_aliases = nested_alias(name_ast, parent, mod, aliases)
        {_inner, acc} = scan(rest, mod, nested_aliases, ns, acc)
        {nested_aliases, acc}

      :error ->
        {aliases, [{meta[:line] || 0, Macro.to_string(name_ast)} | acc]}
    end
  end

  defp scan({:defimpl, meta, [proto_ast | rest]} = node, parent, aliases, ns, acc) do
    opts = Enum.find(rest, [], &Keyword.keyword?/1)

    target =
      case Keyword.fetch(opts, :for) do
        {:ok, for_ast} -> resolve_ref(for_ast, parent, aliases)
        :error -> if parent, do: {:ok, parent}, else: :error
      end

    acc =
      case target do
        {:ok, mod} ->
          if inside?(mod, ns),
            do: acc,
            else: [{meta[:line] || 0, defimpl_name(proto_ast, mod)} | acc]

        :error ->
          [{meta[:line] || 0, Macro.to_string(node) |> String.slice(0, 80)} | acc]
      end

    {aliases, acc}
  end

  defp scan({:alias, _, [target | opts]}, parent, aliases, _ns, acc) do
    {add_alias(target, List.first(opts) || [], parent, aliases), acc}
  end

  defp scan({_, _, args}, parent, aliases, ns, acc) when is_list(args) do
    {_inner, acc} = scan(args, parent, aliases, ns, acc)
    {aliases, acc}
  end

  defp scan(list, parent, aliases, ns, acc) when is_list(list) do
    acc =
      Enum.reduce(list, acc, fn item, acc ->
        {_aliases, acc} = scan(item, parent, aliases, ns, acc)
        acc
      end)

    {aliases, acc}
  end

  defp scan({left, right}, parent, aliases, ns, acc) do
    {_a, acc} = scan(left, parent, aliases, ns, acc)
    {_a, acc} = scan(right, parent, aliases, ns, acc)
    {aliases, acc}
  end

  defp scan(_other, _parent, aliases, _ns, acc), do: {aliases, acc}

  defp defimpl_name(proto_ast, mod) do
    proto = Macro.to_string(proto_ast)
    "defimpl #{proto}, for: #{inspect(mod)}"
  end

  # `alias A.B` / `alias A.B, as: C` / `alias A.{B, C}`.
  defp add_alias({{:., _, [base, :{}]}, _, names}, _opts, parent, aliases) do
    case resolve_ref(base, parent, aliases) do
      {:ok, base_mod} ->
        Enum.reduce(names, aliases, fn
          {:__aliases__, _, parts}, acc when is_list(parts) ->
            Map.put(acc, List.last(parts), Module.concat([base_mod | parts]))

          _, acc ->
            acc
        end)

      :error ->
        aliases
    end
  end

  defp add_alias(target, opts, parent, aliases) do
    with {:ok, mod} <- resolve_ref(target, parent, aliases) do
      case Keyword.keyword?(opts) && Keyword.get(opts, :as) do
        {:__aliases__, _, [as]} -> Map.put(aliases, as, mod)
        _ -> Map.put(aliases, mod |> Module.split() |> List.last() |> String.to_atom(), mod)
      end
    else
      _ -> aliases
    end
  rescue
    _ -> aliases
  end

  # A nested `defmodule Foo` inside `Parent` also aliases `Foo` to `Parent.Foo`.
  defp nested_alias({:__aliases__, _, [h | _]}, parent, _mod, aliases)
       when not is_nil(parent) and is_atom(h) and h != :"Elixir" do
    if Map.has_key?(aliases, h),
      do: aliases,
      else: Map.put(aliases, h, Module.concat([parent, h]))
  end

  defp nested_alias(_name_ast, _parent, _mod, aliases), do: aliases

  # A `defmodule` NAME: nested under the enclosing module unless its first
  # segment is an alias in scope.
  defp resolve({:__aliases__, _, [h | rest]}, parent, aliases)
       when is_atom(h) and h != :"Elixir" do
    cond do
      Map.has_key?(aliases, h) -> {:ok, Module.concat([Map.fetch!(aliases, h) | rest])}
      parent -> {:ok, Module.concat([parent, h | rest])}
      true -> {:ok, Module.concat([h | rest])}
    end
  end

  defp resolve(other, parent, aliases), do: resolve_def(other, parent, aliases)

  # A module REFERENCE (an `alias` target, a `defimpl ... for:`) is not
  # nested under the enclosing module the way a `defmodule` name is.
  defp resolve_ref({:__aliases__, _, [h | rest]}, _parent, aliases)
       when is_atom(h) and h != :"Elixir" do
    {:ok, Module.concat([Map.get(aliases, h, h) | rest])}
  end

  defp resolve_ref(ast, parent, aliases), do: resolve_def(ast, parent, aliases)

  defp resolve_def({:__aliases__, _, [:"Elixir" | rest]}, _parent, _aliases) when rest != [],
    do: {:ok, Module.concat(rest)}

  defp resolve_def({:__aliases__, _, [{:__MODULE__, _, _} | rest]}, parent, _aliases)
       when not is_nil(parent),
       do: {:ok, Module.concat([parent | rest])}

  defp resolve_def({:__MODULE__, _, _}, parent, _aliases) when not is_nil(parent),
    do: {:ok, parent}

  defp resolve_def(atom, _parent, _aliases) when is_atom(atom) and not is_nil(atom),
    do: {:ok, atom}

  defp resolve_def(_other, _parent, _aliases), do: :error

  defp inside?(mod, ns) do
    mod == ns or String.starts_with?(Atom.to_string(mod), Atom.to_string(ns) <> ".")
  end
end
