defmodule Platform.CodeLoading do
  @moduledoc """
  A release loads its code when it is first used (task 01a2ad41). Loading all of it before
  the start took four of the six seconds an install was offline at a release, and with two
  processors six.

  Two things worked only because everything was loaded, and `prepare/1` sees to both:

    * `String.to_existing_atom/1` fails for a word that only comes with a module nobody has
      used yet. So a list of every word in the release's code is made when the release is
      built, and all of them are created before anything else.
    * The first visit to a page would wait for the page's code. So the modules named in
      `first_modules.txt` are loaded while the app starts. The list is a recording (its
      first lines say how to make it again), one for each image: core's in this app's `priv/`, the one with the
      modules in `apps/burrow_release/`. A module missing there costs some milliseconds
      once, and one that is gone is skipped.

  A third thing nobody can see to in general: `function_exported?/3` says no for a module
  that isn't loaded. Load it first; `Platform.Regression.FunctionExportedLoadsFirstTest`
  watches over that.

  Without a list, or with one from another build, the node says so and loads everything
  before it starts.

  The image starts this way through `RELEASE_MODE=interactive` in its command. Without it,
  as in `bin/platform eval` or in a start line of one's own, a release loads everything
  first and this module does nothing. CI loads every module of every image before the image
  gets a tag (`check!/1`, called by `deployment/release/boot_check.py`).
  """

  require Logger

  @list "releases/code_loading.etf"

  # The first lines of `first_modules.txt`. The first command is needed because a node
  # that already loads the recorded modules would record them again, used or not.
  @recording """
  # Loaded while the app starts (Platform.CodeLoading). To record it again, in a container of the image (core's for apps/platform/priv/first_modules.txt, the one with the modules for apps/burrow_release/first_modules.txt):
  # 1. echo Elixir.Platform.Application > /tmp/one && /app/bin/platform eval 'Platform.CodeLoading.write!("/app", "/tmp/one")'
  # 2. Restart the container. In a browser, sign in (over https) and visit chat, the task list, the pipeline, calendar, booking, settings, files, inbox, control and admin. Let an agent call a tool and write a message.
  # 3. /app/bin/platform rpc 'IO.write(Platform.CodeLoading.recording())' > /tmp/first_modules.txt
  """

  # ── When the release is built ──

  @doc """
  Writes the list for the release at `root`, with the modules named in the file `first` to
  be loaded first. A step of `mix release`. Raises for a line that can't be one module's
  name, and for one that is there twice: the file is damaged. A name that isn't in the
  release may be a module removed since. Those are printed, and when they are more than a
  tenth it raises, because then the recording is too old to be of use.
  """
  @spec write!(String.t(), String.t()) :: :ok
  def write!(root, first) do
    files = beams(root)
    modules = files |> Enum.map(&module/1) |> Enum.uniq()
    first = first_modules(File.read!(first), modules)

    words =
      files |> Enum.flat_map(fn {file, _} -> words(Path.join(root, file)) end) |> Enum.uniq()

    list = %{files: digest(files), words: words, modules: modules, first: first}
    File.write!(Path.join(root, @list), :erlang.term_to_binary(list))
  end

  defp first_modules(text, modules) do
    known = Map.new(modules, &{Atom.to_string(&1), &1})

    lines =
      for line <- String.split(text, "\n", trim: true),
          not String.starts_with?(line, "#"),
          do: line

    {there, others} = Enum.split_with(lines, &is_map_key(known, &1))
    {gone, damaged} = Enum.split_with(others, &one_name?/1)

    case damaged ++ Enum.uniq(lines -- Enum.uniq(lines)) do
      [] -> :ok
      bad -> raise "code loading: the recording is damaged, not one module once: #{inspect(bad)}"
    end

    if gone != [],
      do: IO.puts("code loading: recorded, but not in this release: #{Enum.join(gone, ", ")}")

    if lines == [] or length(there) < 0.9 * length(lines) do
      raise "code loading: only #{length(there)} of the #{length(lines)} modules recorded " <>
              "to be loaded first are in this release. Record them again."
    end

    Enum.map(there, &Map.fetch!(known, &1))
  end

  # Two names stuck together have a second "Elixir." or a dot where none can be. Two names
  # without either look like one, and count as gone.
  defp one_name?("Elixir." <> name),
    do: name =~ ~r/\A[A-Z]\w*(\.[A-Z]\w*)*\z/ and not String.contains?(name, "Elixir.")

  defp one_name?(name), do: name =~ ~r/\A[A-Za-z][\w@-]*\z/

  @doc """
  The text of a `first_modules.txt`: the modules of the release at `root` that this node
  has loaded by now, below how to record them.
  """
  @spec recording(String.t()) :: String.t()
  def recording(root \\ System.fetch_env!("RELEASE_ROOT")) do
    here = root |> beams() |> MapSet.new(&module/1)
    loaded = for {module, _} <- :code.all_loaded(), module in here, do: "#{module}\n"

    IO.iodata_to_binary([@recording | Enum.sort(loaded)])
  end

  @doc false
  # The words in a module's code: its table of atoms, and those inside its constant values.
  def words(file) do
    file = String.to_charlist(file)
    {:ok, {_, [atoms: atoms]}} = :beam_lib.chunks(file, [:atoms])

    {:ok, {_, [{_, literals}]}} =
      :beam_lib.chunks(file, [~c"LitT"], [:allow_missing_chunks])

    Enum.map(atoms, fn {_, atom} -> atom end) ++ literals(literals)
  end

  defp literals(:missing_chunk), do: []

  defp literals(<<size::32, rest::binary>>) do
    <<_count::32, values::binary>> = if size == 0, do: rest, else: :zlib.uncompress(rest)

    for <<n::32, value::binary-size(n) <- values>>,
        atom <- atoms(:erlang.binary_to_term(value)),
        do: atom
  end

  defp atoms(atom) when is_atom(atom), do: [atom]
  defp atoms([head | tail]), do: atoms(head) ++ atoms(tail)
  defp atoms(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> atoms()
  defp atoms(map) when is_map(map), do: map |> :maps.to_list() |> atoms()

  defp atoms(fun) when is_function(fun),
    do: for({key, atom} <- :erlang.fun_info(fun), key in [:module, :name], do: atom)

  defp atoms(_other), do: []

  @doc """
  Loads every module of the release at `root` and says how many. Raises when the list
  doesn't fit or a module can't be loaded. Then the release must not go out.
  """
  @spec check!(String.t()) :: pos_integer()
  def check!(root \\ System.fetch_env!("RELEASE_ROOT")) do
    with {:ok, list} <- read(root), [] <- load(list.modules) do
      length(list.modules)
    else
      {:error, why} -> raise "code loading: #{why}"
      missing -> raise "code loading: can't be loaded: #{inspect(missing, limit: 20)}"
    end
  end

  # ── When the node starts ──

  @doc """
  The first thing in the app's start: creates the words, and begins to load the first
  modules. The answer is for `await/1`, before the endpoint starts.
  """
  @spec prepare(String.t() | nil) :: Task.t() | nil
  def prepare(root \\ System.get_env("RELEASE_ROOT")) do
    if root != nil and :code.get_mode() == :interactive do
      case read(root) do
        {:ok, list} ->
          Task.async(fn -> load(list.first) end)

        {:error, why} ->
          Logger.error("[CodeLoading] #{why}, so everything is loaded before the start")
          root |> beams() |> Enum.map(&module/1) |> Enum.uniq() |> load()
          nil
      end
    end
  end

  @spec await(Task.t() | nil) :: :ok
  def await(nil), do: :ok

  def await(task) do
    _ = Task.await(task, :infinity)
    :ok
  end

  # Reading the list creates its words.
  defp read(root) do
    list = root |> Path.join(@list) |> File.read!() |> :erlang.binary_to_term()

    if list.files == digest(beams(root)),
      do: {:ok, list},
      else: {:error, "the list of words is from another build"}
  rescue
    error -> {:error, "no list of words that can be read (#{inspect(error.__struct__)})"}
  end

  defp load(modules) do
    case :code.ensure_modules_loaded(modules) do
      :ok ->
        []

      {:error, missing} ->
        Logger.error("[CodeLoading] can't be loaded: #{inspect(missing, limit: 20)}")
        missing
    end
  end

  # What the list is made from: every module file with its size.
  defp beams(root) do
    dirs =
      Enum.flat_map(
        ["lib/*/ebin", "releases/*/consolidated"],
        &Path.wildcard(Path.join(root, &1))
      )

    Enum.sort(
      for dir <- dirs, file <- File.ls!(dir), String.ends_with?(file, ".beam") do
        path = Path.join(dir, file)
        {Path.relative_to(path, root), File.stat!(path).size}
      end
    )
  end

  defp module({file, _size}), do: file |> Path.basename(".beam") |> String.to_atom()
  defp digest(files), do: :crypto.hash(:sha256, :erlang.term_to_binary(files))
end
