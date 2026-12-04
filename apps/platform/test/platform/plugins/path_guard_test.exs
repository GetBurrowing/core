defmodule Platform.Plugins.PathGuardTest do
  @moduledoc """
  The ONE path guard for a plugin's files:
  `Platform.Plugins.Files.check_segments/1` and
  `Platform.Plugins.Files.regular_file/3`
  (`0065-runtime-plugins.md § 8. Authoring path and authority (stage 4)`). The authoring tools
  (`Files.read/3`, `write/4`, `delete/3`) and the asset route
  (`Platform.Plugins.Assets.resolve/2`) both go through it, so one table of
  traversal and symbolic-link cases is run here against the guard and then
  against BOTH callers, which must refuse exactly the same paths.

  POSITIVE CONTROL: the same folder serves a plain file through both
  callers, so every refusal below is a refusal and not a path that never
  resolves.

  NOT async: the asset route reads the node-wide plugins directory and the
  active plugin list.
  """
  use Platform.DataCase, async: false

  alias Platform.PluginFixtures
  alias Platform.Plugins.{Assets, Files}

  # Segment lists every caller must refuse before touching the disk.
  @bad_segments [
    [],
    [""],
    ["."],
    [".."],
    ["..", "plugin.js"],
    ["icons", "..", "..", "lib", "x.js"],
    ["a", "", "plugin.js"],
    ["..\\plugin.js"],
    ["\\plugin.js"],
    ["plug" <> <<0>> <> "in.js"],
    ["~", "plugin.js"],
    ["~root.js"],
    ["../plugin.js"],
    ["a/../plugin.js"],
    [<<0xFF, 0xFE>> <> ".js"],
    [:atom]
  ]

  # The segments as a tool path, keeping an allowed extension on the last
  # segment so only the segment rules can refuse it.
  defp as_path(segments) do
    path = Enum.join(segments, "/")
    if String.ends_with?(List.last(segments), ".js"), do: path, else: path <> "/x.js"
  end

  setup do
    root = PluginFixtures.load_counter!()
    %{root: root, plugin: Path.join(root, "counter")}
  end

  describe "check_segments/1" do
    test "accepts plain segments" do
      assert :ok = Files.check_segments(["plugin.js"])
      assert :ok = Files.check_segments(["icons", "counter.svg"])
      assert :ok = Files.check_segments(["lib", "a~b.ex"])
    end

    test "refuses every climbing, empty, home-relative, NUL, backslash or non-UTF-8 segment" do
      for segments <- @bad_segments do
        assert {:error, :invalid_path, _} = Files.check_segments(segments),
               "expected a refusal for #{inspect(segments)}"
      end
    end
  end

  describe "check_path/1 (the tools' entry)" do
    test "refuses the same segments when written as a path" do
      for segments <- @bad_segments, Enum.all?(segments, &is_binary/1), segments != [] do
        path = as_path(segments)

        assert {:error, :invalid_path, _} = Files.check_path(path),
               "expected a refusal for #{inspect(path)}"
      end

      assert {:error, :invalid_path, _} = Files.check_path("/etc/x.js")
      assert {:error, :invalid_path, _} = Files.check_path("")
      assert {:error, :invalid_path, _} = Files.check_path("run.sh")
      assert {:ok, ["assets", "plugin.js"]} = Files.check_path("assets/plugin.js")
    end
  end

  describe "regular_file/3 and both callers" do
    test "positive control: a plain file resolves through the guard and both callers", %{
      root: root
    } do
      assert {:ok, full, %File.Stat{type: :regular}} =
               Files.regular_file(root, "counter", ["assets", "plugin.js"])

      assert full == Path.join([root, "counter", "assets", "plugin.js"])
      assert {:ok, _} = Files.read(root, "counter", "assets/plugin.js")
      assert {:ok, %{path: ^full}} = Assets.resolve("counter", ["plugin.js"])
    end

    test "a symbolic link to a file outside is refused by the guard and both callers", %{
      root: root,
      plugin: plugin
    } do
      outside = Path.join(root, "outside.js")
      File.write!(outside, "secret\n")
      File.ln_s!(outside, Path.join(plugin, "assets/linked.js"))

      assert {:error, :invalid_path, _} =
               Files.regular_file(root, "counter", ["assets", "linked.js"])

      assert {:error, :invalid_path, _} = Files.read(root, "counter", "assets/linked.js")
      assert :error = Assets.resolve("counter", ["linked.js"])
    end

    test "a linked folder on the way is refused by the guard and both callers", %{
      root: root,
      plugin: plugin
    } do
      elsewhere = Path.join(root, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.write!(Path.join(elsewhere, "plugin.js"), "secret\n")
      File.rm_rf!(Path.join(plugin, "assets"))
      File.ln_s!(elsewhere, Path.join(plugin, "assets"))

      assert {:error, :invalid_path, _} =
               Files.regular_file(root, "counter", ["assets", "plugin.js"])

      assert {:error, :invalid_path, _} = Files.read(root, "counter", "assets/plugin.js")
      assert :error = Assets.resolve("counter", ["plugin.js"])
    end

    test "a plugin folder that is itself a link is refused", %{root: root, plugin: plugin} do
      File.ln_s!(plugin, Path.join(root, "alias"))

      assert {:error, :invalid_path, _} =
               Files.regular_file(root, "alias", ["assets", "plugin.js"])

      assert {:error, :invalid_path, _} = Files.read(root, "alias", "assets/plugin.js")
    end

    test "a directory where the file should be is not a file", %{root: root} do
      assert {:error, :invalid_path, "path is not a regular file"} =
               Files.regular_file(root, "counter", ["assets", "icons"])

      assert {:error, :not_found, _} =
               Files.regular_file(root, "counter", ["assets", "missing.js"])

      assert :error = Assets.resolve("counter", ["icons"])
    end

    test "both callers refuse every bad segment list", %{root: root} do
      for segments <- @bad_segments do
        assert :error = Assets.resolve("counter", segments), inspect(segments)

        if segments != [] and Enum.all?(segments, &is_binary/1) do
          assert {:error, :invalid_path, _} = Files.read(root, "counter", as_path(segments)),
                 inspect(segments)
        end
      end
    end
  end
end
