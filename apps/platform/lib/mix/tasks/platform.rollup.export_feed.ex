defmodule Mix.Tasks.Platform.Rollup.ExportFeed do
  @moduledoc """
  Write this install's rollup feed to a file, in the documented
  `burrow-rollup-feed` v1 format (ADR 0062, task 01a23287 stage 1;
  `docs/federation/rollup-feed-v1.md`).

      mix platform.rollup.export_feed --out PATH
      mix platform.rollup.export_feed --out PATH --since 2026-12-01T00:00:00Z

  Works on ANY install: no licence, no Burrow Cloud link and no network.
  The feed is the customer's own data in an open format; building a rollup
  on it without the vendor is allowed.

  `--since` is the lower cursor (exclusive, ISO 8601 with an offset);
  without it the whole history is exported. The task prints one line: the
  path, the number of item lines and a sha256 prefix of the file. It never
  prints feed content.
  """

  use Mix.Task

  alias Platform.Rollup.Feed

  @shortdoc "Write the rollup feed (burrow-rollup-feed v1) to a file"

  @requirements ["app.start"]

  @switches [out: :string, since: :string]

  @impl Mix.Task
  def run(args) do
    {parsed, _rest, invalid} = OptionParser.parse(args, strict: @switches)

    if invalid != [],
      do: Mix.raise("unknown options: #{inspect(Enum.map(invalid, &elem(&1, 0)))}")

    out = parsed[:out] || Mix.raise("--out PATH is required")
    since = parse_since(parsed[:since])

    feed = Feed.build(since)
    bytes = feed |> Feed.encode() |> IO.iodata_to_binary()

    File.mkdir_p!(Path.dirname(out))
    File.write!(out, bytes)

    sha = :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) |> binary_part(0, 12)

    Mix.shell().info("wrote #{out}: #{length(feed.items)} items, sha256 #{sha}")
  end

  defp parse_since(nil), do: nil

  defp parse_since(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> dt
      {:error, _} -> Mix.raise("--since must be ISO 8601 with an offset, got #{inspect(value)}")
    end
  end
end
