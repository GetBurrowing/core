defmodule Platform.CodeLoadingTest do
  @moduledoc "A release that loads its code when it is first used knows every word all the same."

  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Platform.CodeLoading

  # A small release: two modules of its own, one of them loaded first.
  setup do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "code_loading_#{n}")
    ebin = Path.join(root, "lib/platform-0.1.0/ebin")

    for dir <- [ebin, Path.join(root, "releases")], do: File.mkdir_p!(dir)

    on_exit(fn -> File.rm_rf!(root) end)

    source = fn name ->
      """
      defmodule #{name} do
        def constant, do: %{list: [:"word_in_a_list_#{n}"], tuple: {:"word_in_a_tuple_#{n}", 1}}
        def plain(x), do: x == :"word_in_code_#{n}"
      end
      """
    end

    modules =
      for name <- ["CodeLoadingFirst#{n}", "CodeLoadingLater#{n}"] do
        [{module, binary}] = Code.compile_string(source.(name))
        File.write!(Path.join(ebin, "#{module}.beam"), binary)
        :code.purge(module)
        :code.delete(module)
        module
      end

    [first, later] = modules

    names = Path.join(root, "first_modules.txt")
    File.write!(names, "# recorded\n#{first}\n")

    :code.add_pathz(String.to_charlist(ebin))
    on_exit(fn -> :code.del_path(String.to_charlist(ebin)) end)

    %{
      root: root,
      ebin: ebin,
      first: first,
      later: later,
      names: names,
      n: n,
      list: Path.join(root, "releases/code_loading.etf")
    }
  end

  defp loaded?(module), do: :erlang.module_loaded(module)

  # Mutant: reads the table of atoms only, or no nested values -> red.
  test "the list has the words in constant values too", %{
    root: root,
    list: list,
    n: n,
    names: names
  } do
    :ok = CodeLoading.write!(root, names)
    words = list |> File.read!() |> :erlang.binary_to_term() |> Map.fetch!(:words)
    for where <- ~w(list tuple), do: assert(:"word_in_a_#{where}_#{n}" in words)
    assert :"word_in_code_#{n}" in words
  end

  # Mutants: loads all of them, or none -> red.
  test "with its list a node loads the first modules only", %{
    root: root,
    first: first,
    later: later,
    names: names
  } do
    :ok = CodeLoading.write!(root, names)

    assert capture_log(fn -> root |> CodeLoading.prepare() |> CodeLoading.await() end) == ""
    assert loaded?(first)
    refute loaded?(later)
  end

  # Mutant: starts with the words it has -> red.
  test "without a list that fits everything is loaded first, and it says so", ctx do
    :ok = CodeLoading.write!(ctx.root, ctx.names)
    whole = File.read!(ctx.list)

    spoil = [
      {fn -> File.rm!(ctx.list) end, "no list of words"},
      {fn -> File.write!(ctx.list, binary_part(whole, 0, byte_size(whole) - 20)) end,
       "no list of words"},
      {fn ->
         File.write!(ctx.list, whole)
         File.write!(Path.join(ctx.ebin, "Elixir.Other#{ctx.n}.beam"), "not a module")
       end, "from another build"}
    ]

    for {spoil, why} <- spoil do
      for module <- [ctx.first, ctx.later],
          do:
            (
              :code.purge(module)
              :code.delete(module)
            )

      spoil.()
      log = capture_log(fn -> assert CodeLoading.prepare(ctx.root) == nil end)
      assert log =~ why
      assert log =~ "everything is loaded before the start"
      assert loaded?(ctx.later)
    end
  end

  # Mutants: a module that can't be loaded passes, or a missing list does -> red.
  test "the check before a release loads every module", ctx do
    :ok = CodeLoading.write!(ctx.root, ctx.names)
    assert CodeLoading.check!(ctx.root) == 2
    assert loaded?(ctx.later)

    # Same size, so that only loading it can tell.
    file = Path.join(ctx.ebin, "#{ctx.later}.beam")
    File.write!(file, :binary.copy(<<0>>, File.stat!(file).size))

    for module <- [ctx.first, ctx.later],
        do:
          (
            :code.purge(module)
            :code.delete(module)
          )

    capture_log(fn ->
      assert_raise RuntimeError, ~r/can't be loaded.*#{inspect(ctx.later)}/, fn ->
        CodeLoading.check!(ctx.root)
      end
    end)

    File.rm!(ctx.list)
    assert_raise RuntimeError, ~r/no list of words/, fn -> CodeLoading.check!(ctx.root) end
  end

  # Mutants: every module of the release, or everything loaded -> red.
  test "a recording has the release's modules that are loaded, and can be used", ctx do
    {:module, _} = Code.ensure_loaded(ctx.first)
    text = CodeLoading.recording(ctx.root)
    lines = String.split(text, "\n", trim: true)

    assert Enum.reject(lines, &String.starts_with?(&1, "#")) == [to_string(ctx.first)]

    # Every line ends, the last one too. Mutant: line breaks only between them -> red.
    assert String.ends_with?(text, "#{ctx.first}\n")

    File.write!(ctx.names, text)
    assert CodeLoading.write!(ctx.root, ctx.names) == :ok
  end

  # Mutant: another text in one of the files, or in the module -> red.
  test "both recordings begin with how to make them again", %{root: root} do
    how = root |> CodeLoading.recording() |> String.split("\n") |> Enum.take(4)
    assert Enum.all?(how, &String.starts_with?(&1, "#"))

    for file <- ["priv/first_modules.txt", "../burrow_release/first_modules.txt"],
        do: assert(file |> File.read!() |> String.split("\n") |> Enum.take(4) == how, file)
  end

  # Mutant: the list is empty, or a page is missing -> red.
  test "both recordings have the first pages, the sign-in and the agents' channel" do
    for file <- ["priv/first_modules.txt", "../burrow_release/first_modules.txt"],
        names = file |> File.read!() |> String.split("\n", trim: true),
        module <- [
          PlatformWeb.ChatLive,
          PlatformWeb.TasksLive,
          PlatformWeb.CalendarLive,
          PlatformWeb.SettingsLive,
          PlatformWeb.FilesLive,
          PlatformWeb.InboxLive,
          PlatformWeb.AuthController,
          PlatformWeb.SignInSetupController,
          PlatformWeb.RuntimeChannel,
          Platform.Federation.ToolSurface
        ] do
      assert length(names) > 1_000
      assert Code.ensure_loaded?(module)
      assert Atom.to_string(module) in names
    end
  end

  # Mutant: an old recording passes -> red.
  test "a recording that no longer fits stops the build", %{root: root, names: names, n: n} do
    gone = Enum.map_join(1..3, "\n", &"Elixir.Gone#{n}x#{&1}")
    File.write!(names, File.read!(names) <> gone)

    # The names are in the build's output. Mutant: gone without a word -> red.
    said =
      capture_io(fn ->
        assert_raise RuntimeError, ~r/only 1 of the 4 .* Record them again/, fn ->
          CodeLoading.write!(root, names)
        end
      end)

    assert said =~ "not in this release: Elixir.Gone#{n}x1, Elixir.Gone#{n}x2"

    File.write!(names, "# recorded\n")
    assert_raise RuntimeError, ~r/only 0 of the 0/, fn -> CodeLoading.write!(root, names) end
  end

  # Two recordings put together without a line break between them once made the first of
  # these lines; it only counted as one module that is gone. Each alone stops the build, also
  # where a tenth may be missing. Mutants: the form isn't looked at, no second "Elixir.",
  # spaces, or twice -> red.
  test "a damaged line stops the build", %{root: root, ebin: ebin, names: names} do
    for i <- 1..20, do: File.touch!(Path.join(ebin, "Elixir.Filler#{i}.beam"))
    fillers = Enum.map_join(1..20, &"Elixir.Filler#{&1}\n")

    for line <- [
          "Elixir.Finch.PoolMetricsElixir.ReqLLM.Providers.OpenAI.ResponsesAPI",
          "zlibElixir.Finch",
          "Elixir.Finch zlib",
          " zlib",
          "zlib\r",
          "Elixir.",
          "Elixir.Filler1"
        ] do
      File.write!(names, fillers <> line <> "\n")

      error = assert_raise RuntimeError, fn -> CodeLoading.write!(root, names) end
      assert error.message =~ "the recording is damaged"
      assert error.message =~ inspect(line)
    end
  end

  test "outside a release nothing happens" do
    assert CodeLoading.prepare(nil) == nil
    assert CodeLoading.await(nil) == :ok
  end

  # Read as text: neither a start of the app nor a release can be made here.
  # Mutants: later in the start, or an image or a project without its half -> red.
  test "the app, both projects and both images do their part" do
    [_, start] =
      String.split(File.read!("lib/platform/application.ex"), "def start(_type, _args) do")

    at = fn text -> start |> :binary.match(text) |> elem(0) end
    assert at.("CodeLoading.prepare()") < at.("Platform.Config.validate!()")
    assert at.("CodeLoading.await(") < at.("Supervisor.start_link(children, opts)")

    dockerfiles = Path.wildcard("../*/Dockerfile")
    assert length(dockerfiles) >= 2

    for path <- dockerfiles do
      assert [command] =
               for("CMD " <> command <- String.split(File.read!(path), "\n"), do: command)

      assert command =~ "RELEASE_MODE=interactive"

      assert File.read!(Path.join(Path.dirname(path), "mix.exs")) =~
               "steps: [:assemble, &list_code/1]"
    end
  end
end
