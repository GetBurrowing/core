defmodule Mix.Tasks.Platform.Rollup.ExportFeedTest do
  @moduledoc """
  Task 01a23287 stage 1: `mix platform.rollup.export_feed` writes a file
  whose every line parses, whose header keys match the format doc
  (`docs/federation/rollup-feed-v1.md`, read from the repo, not restated
  here), and which carries the fixture's channel canary (positive control)
  but none of its excluded canaries. It prints no feed content.

  `async: false`: the task drives `Mix.shell()`, which is global.
  """

  use Platform.DataCase, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Platform.Rollup.ExportFeed
  alias Platform.Rollup.{Feed, RollupFixtures}

  @doc_path Path.expand("../../../../../../docs/federation/rollup-feed-v1.md", __DIR__)

  setup do
    seed = RollupFixtures.seed_install!()
    dir = Platform.TestTemp.mkdir!("rollup-export")
    on_exit(fn -> File.rm_rf(dir) end)
    %{seed: seed, out: Path.join(dir, "feed.jsonl")}
  end

  defp documented_header_keys do
    line =
      @doc_path
      |> File.read!()
      |> String.split("\n")
      |> Enum.find(&String.starts_with?(&1, ~s({"format":"burrow-rollup-feed")))

    assert line, "no example header line in #{@doc_path}"
    line |> Jason.decode!() |> Map.keys() |> Enum.sort()
  end

  test "every line parses and the header keys match the doc", %{seed: seed, out: out} do
    output = capture_io(fn -> ExportFeed.run(["--out", out]) end)

    lines = out |> File.read!() |> String.split("\n", trim: true)
    [header | items] = Enum.map(lines, &Jason.decode!/1)

    assert Map.keys(header) |> Enum.sort() == documented_header_keys()
    assert documented_header_keys() == Enum.sort(Feed.header_keys())
    assert header["format"] == "burrow-rollup-feed"
    assert header["version"] == 1
    assert items != []

    body = File.read!(out)
    assert body =~ seed.carried.channel_message
    for {_name, canary} <- seed.excluded, do: refute(body =~ canary)

    assert output =~ "#{length(items)} items"
    refute output =~ seed.carried.channel_message
  end

  test "--since bounds the export", %{out: out} do
    since = DateTime.utc_now() |> DateTime.add(3600, :second) |> DateTime.to_iso8601()
    capture_io(fn -> ExportFeed.run(["--out", out, "--since", since]) end)

    [header | items] = out |> File.read!() |> String.split("\n", trim: true)
    assert Jason.decode!(header)["cursor_from"]
    assert items == []
  end

  test "--out is required and --since must be ISO 8601" do
    assert_raise Mix.Error, ~r/--out/, fn -> ExportFeed.run([]) end

    assert_raise Mix.Error, ~r/--since/, fn ->
      ExportFeed.run(["--out", "x.jsonl", "--since", "yesterday"])
    end
  end
end
