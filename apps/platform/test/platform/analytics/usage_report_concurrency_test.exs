defmodule Platform.Analytics.UsageReportConcurrencyTest do
  @moduledoc """
  Task 01a2acfd stage 2, T5: two copies of one running total posted at the
  same moment write exactly one difference row.

  `Platform.Analytics.UsageReport` reads the session's base and inserts the
  difference. Without the advisory lock two callers released together on
  independent connections (sandbox `:auto`, the pattern of
  `Platform.Chat.DmConcurrencyTest`) can both read the same base and both
  insert. Each repetition uses a fresh session key with a base row whose
  reported_total is 1_000 input tokens, releases the racers with a `:go`
  barrier, and counts the rows. A failure prints the repetition and the row
  count. Rows are committed, so `on_exit` deletes every row under this
  test's key prefix.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Analytics
  alias Platform.Analytics.UsageEvent
  alias Platform.Repo

  @moduletag timeout: 600_000

  @repetitions 50
  @racers 2

  setup do
    Sandbox.mode(Repo, :auto)
    prefix = "sess-rt-race-#{System.unique_integer([:positive])}-"

    on_exit(fn ->
      Sandbox.mode(Repo, :auto)
      like = prefix <> "%"
      Repo.delete_all(from(e in UsageEvent, where: like(e.session_key, ^like)))
      Sandbox.mode(Repo, :manual)
    end)

    {:ok, prefix: prefix}
  end

  defp base_row!(key, started_at) do
    Repo.insert!(%UsageEvent{
      model: "claude-opus-4-6",
      provider: "anthropic",
      session_key: key,
      input_tokens: 1_000,
      total_tokens: 1_000,
      metadata: %{
        "harness" => "claude-code",
        "reported_total" => %{"input_tokens" => 1_000, "started_at" => started_at}
      }
    })
  end

  defp report(key, started_at) do
    %{
      "model" => "claude-opus-4-6",
      "provider" => "anthropic",
      "session_key" => key,
      "running_total" => true,
      "started_at" => started_at,
      "input_tokens" => 1_500,
      "metadata" => %{"harness" => "claude-code"}
    }
  end

  test "the same total posted twice at once writes one row of 500", %{prefix: prefix} do
    started_at = DateTime.utc_now() |> DateTime.add(-1, :hour) |> DateTime.to_iso8601()

    results =
      for rep <- 1..@repetitions do
        key = prefix <> Integer.to_string(rep)
        base = base_row!(key, started_at)
        parent = self()

        racers =
          for _ <- 1..@racers do
            Task.async(fn ->
              send(parent, {:ready, self()})

              receive do
                :go -> Analytics.record_usage_report(report(key, started_at), :http)
              end
            end)
          end

        for _ <- racers, do: assert_receive({:ready, _pid}, 5_000)
        Enum.each(racers, &send(&1.pid, :go))
        answers = Task.await_many(racers, 30_000)

        written =
          Repo.all(from(e in UsageEvent, where: e.session_key == ^key and e.id != ^base.id))

        {rep, answers, Enum.map(written, & &1.input_tokens)}
      end

    bad = Enum.reject(results, fn {_rep, _answers, written} -> written == [500] end)

    message =
      Enum.map_join(bad, "\n", fn {rep, _a, written} ->
        "repetition=#{rep} rows=#{length(written)} values=#{inspect(written)}"
      end)

    assert bad == [], message

    # Every repetition: one post wrote the 500, the other found nothing new.
    for {_rep, answers, _written} <- results do
      counts = answers |> Enum.map(fn {:ok, rows} -> length(rows) end) |> Enum.sort()
      assert counts == [0, 1]
    end
  end
end
