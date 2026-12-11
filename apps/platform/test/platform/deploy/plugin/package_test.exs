defmodule Platform.Deploy.Plugin.PackageTest do
  @moduledoc """
  `Platform.Deploy.Plugin.Package.build/2` (task 01a26674 stage 2): core's
  existing plugin rules applied to fetched files, a literal `version/0`
  read from the AST, the shared digest, and no compile step.

  Mutation probe: making `read_version/1` accept a plugin with no
  `version/0` (e.g. its `[]` clause returning `{:ok, "0.0.0"}`) fails
  "a plugin without version/0 is refused as missing_version".
  """

  use ExUnit.Case, async: true

  alias Platform.Deploy.Plugin.Package
  alias Platform.Plugins.{Files, Peer}

  @briefs_dir Path.expand("../../../../../../examples/plugins/briefs", __DIR__)

  defp briefs_files do
    @briefs_dir
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&{Path.relative_to(&1, @briefs_dir), File.read!(&1)})
  end

  defp extension(body) do
    """
    defmodule Plugins.Notes.Extension do
      @behaviour Platform.Extension
    #{body}
    end
    """
  end

  defp notes(body \\ ~s(  def version, do: "0.1.0")) do
    [{"lib/notes/extension.ex", extension(body)}, {"README.md", "# Notes\n"}]
  end

  test "the briefs example packages with its own version and the shared digest" do
    files = briefs_files()
    assert {:ok, package} = Package.build("briefs", files)

    assert package.name == "briefs"
    assert package.version == "1.0.0"
    assert package.files == Map.new(files)
    assert package.digest == Peer.fingerprint_files(files)
    assert package.digest == Peer.fingerprint(@briefs_dir)
    assert package.byte_size == files |> Enum.map(&byte_size(elem(&1, 1))) |> Enum.sum()
  end

  test "a minimal plugin packages; a do-block version is read too" do
    assert {:ok, %{version: "0.1.0"}} = Package.build("notes", notes())

    body = """
      def version do
        "2.0.0-rc.1"
      end
    """

    assert {:ok, %{version: "2.0.0-rc.1"}} = Package.build("notes", notes(body))
  end

  test "a bad name is refused" do
    assert {:error, :invalid_name, _} = Package.build("Notes", notes())
    assert {:error, :invalid_name, _} = Package.build("../notes", notes())
  end

  test "a disallowed extension or path is refused" do
    assert {:error, :invalid_path, message} =
             Package.build("notes", [{"run.sh", "echo hi\n"} | notes()])

    assert message =~ "run.sh"
    assert {:error, :invalid_path, _} = Package.build("notes", [{"../x.md", "x"} | notes()])
    assert {:error, :invalid_path, _} = Package.build("notes", [{"/abs.md", "x"} | notes()])
  end

  test "an oversize file or plugin is refused, and so is non-UTF-8 content" do
    big = String.duplicate("a", Files.max_file_bytes() + 1)
    assert {:error, :too_large, _} = Package.build("notes", [{"big.md", big} | notes()])

    chunk = String.duplicate("a", Files.max_file_bytes())
    count = div(Files.max_plugin_bytes(), Files.max_file_bytes()) + 1
    many = for i <- 1..count, do: {"docs/#{i}.md", chunk}
    assert {:error, :too_large, msg} = Package.build("notes", many ++ notes())
    assert msg =~ "in total"

    assert {:error, :not_text, _} = Package.build("notes", [{"x.md", <<0xFF, 0xFE>>} | notes()])
  end

  test "a module outside the plugin's namespace is refused" do
    files = [{"lib/notes/helper.ex", "defmodule Notes.Helper do\nend\n"} | notes()]
    assert {:error, :outside_namespace, text} = Package.build("notes", files)
    assert text =~ "Notes.Helper"
    refute text =~ System.tmp_dir!()
  end

  test "a source that does not parse is refused" do
    files = [{"lib/notes/broken.ex", "defmodule Plugins.Notes.Broken do\n"} | notes()]
    assert {:error, :syntax_error, _} = Package.build("notes", files)
  end

  test "no lib/**/*.ex is refused" do
    assert {:error, :no_source_files, _} = Package.build("notes", [{"README.md", "# x\n"}])
    assert {:error, :no_files, _} = Package.build("notes", [])
  end

  test "a plugin without version/0 is refused as missing_version" do
    assert {:error, :missing_version, _} = Package.build("notes", notes("  def other, do: 1"))
  end

  test "a non-literal version/0 is refused as missing_version" do
    body = """
      @version "0.1.0"
      def version, do: @version
    """

    assert {:error, :missing_version, _} = Package.build("notes", notes(body))

    assert {:error, :missing_version, _} =
             Package.build("notes", notes(~s|  def version, do: "0." <> "1"|))

    assert {:error, :missing_version, _} =
             Package.build("notes", notes(~s|  def version, do: ""|))
  end

  test "version/0 on the extension module wins over a helper's" do
    helper = """
    defmodule Plugins.Notes.Schema do
      def version, do: "schema-7"
    end
    """

    files = [{"lib/notes/schema.ex", helper} | notes()]
    assert {:ok, %{version: "0.1.0"}} = Package.build("notes", files)
  end

  test "nothing is compiled: no module of the plugin is defined in the VM" do
    name = "pkgprobe#{System.unique_integer([:positive])}"
    mod = Module.concat(["Plugins", Macro.camelize(name), "Extension"])

    source = """
    defmodule #{inspect(mod)} do
      @behaviour Platform.Extension
      def version, do: "0.1.0"
    end
    """

    assert {:ok, _} = Package.build(name, [{"lib/x.ex", source}])
    refute Code.ensure_loaded?(mod)
  end
end
