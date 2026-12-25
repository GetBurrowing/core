defmodule Platform.CodeLoadingTest do
  @moduledoc "A release that loads its code when it is first used knows every word all the same."

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Platform.CodeLoading

  # A small release: two modules of its own, one of them loaded first.
  setup do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "code_loading_#{n}")
    ebin = Path.join(root, "lib/platform-0.1.0/ebin")

    for dir <- [ebin, Path.join(root, "releases"), Path.join(root, "lib/platform-0.1.0/priv")],
        do: File.mkdir_p!(dir)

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

    File.write!(
      Path.join(root, "lib/platform-0.1.0/priv/first_modules.txt"),
      "# recorded\n#{first}\nElixir.Gone#{n}\n"
    )

    :code.add_pathz(String.to_charlist(ebin))
    on_exit(fn -> :code.del_path(String.to_charlist(ebin)) end)

    %{
      root: root,
      ebin: ebin,
      first: first,
      later: later,
      n: n,
      list: Path.join(root, "releases/code_loading.etf")
    }
  end

  defp loaded?(module), do: :erlang.module_loaded(module)

  # Mutant: reads the table of atoms only, or no nested values -> red.
  test "the list has the words in constant values too", %{root: root, list: list, n: n} do
    :ok = CodeLoading.write!(root)
    words = list |> File.read!() |> :erlang.binary_to_term() |> Map.fetch!(:words)
    for where <- ~w(list tuple), do: assert(:"word_in_a_#{where}_#{n}" in words)
    assert :"word_in_code_#{n}" in words
  end

  # Mutants: loads all of them, or none -> red.
  test "with its list a node loads the first modules only", %{
    root: root,
    first: first,
    later: later
  } do
    :ok = CodeLoading.write!(root)

    assert capture_log(fn -> root |> CodeLoading.prepare() |> CodeLoading.await() end) == ""
    assert loaded?(first)
    refute loaded?(later)
  end

  # Mutant: starts with the words it has -> red.
  test "without a list that fits everything is loaded first, and it says so", ctx do
    :ok = CodeLoading.write!(ctx.root)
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
    :ok = CodeLoading.write!(ctx.root)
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

  # Mutant: the list is empty, or a page is missing -> red.
  test "the recorded list has the first pages, the sign-in and the agents' channel" do
    names = "priv/first_modules.txt" |> File.read!() |> String.split("\n", trim: true)
    assert length(names) > 1_000

    for module <- [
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
      assert Code.ensure_loaded?(module)
      assert Atom.to_string(module) in names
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
