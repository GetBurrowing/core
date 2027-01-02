defmodule Platform.Analytics.UsageReportTest do
  @moduledoc """
  Task 01a2acfd stage 2: a running total stores only what is new against the
  session's last REPORTED total (`Platform.Analytics.UsageReport`). Every id
  and session key here is invented.
  """

  use Platform.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Platform.Analytics
  alias Platform.Analytics.{Pricing, UsageEvent, UsageReport}
  alias Platform.Repo

  @model_a "claude-opus-4-6"
  @model_b "claude-sonnet-4-6"
  @counters ["turns", "client_tool_calls", "wall_ms"]
  @tokens ["input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens"]

  # A marked running-total report. `values` mixes token fields and the three
  # metadata counters; `extra` is merged last (e.g. "started_at", "segments").
  defp report(key, values, extra \\ %{}) do
    {counters, tokens} = Map.split(values, @counters)

    %{
      "model" => @model_a,
      "provider" => "anthropic",
      "session_key" => key,
      "running_total" => true,
      "metadata" => Map.merge(%{"harness" => "claude-code"}, counters)
    }
    |> Map.merge(tokens)
    |> Map.merge(extra)
  end

  defp post(attrs), do: Analytics.record_usage_report(attrs, :http)

  defp ago(amount, unit), do: DateTime.add(DateTime.utc_now(), -amount, unit)

  defp iso(datetime), do: DateTime.to_iso8601(datetime)

  defp reported(values, started_at \\ nil) do
    (@tokens ++ @counters)
    |> Map.new(&{&1, 0})
    |> Map.merge(values)
    |> Map.put("started_at", started_at && iso(started_at))
  end

  # A row written after this fix: its own columns hold a small difference,
  # its metadata the report's full total.
  defp base_row!(key, reported, inserted_at \\ DateTime.utc_now()) do
    Repo.insert!(%UsageEvent{
      model: @model_a,
      provider: "anthropic",
      session_key: key,
      cache_read_tokens: 10,
      total_tokens: 10,
      metadata: %{"harness" => "claude-code", "reported_total" => reported},
      inserted_at: inserted_at
    })
    |> Repo.reload!()
  end

  # A row written by the hook before this fix: itself a running total.
  defp pre_fix_row!(key, columns, inserted_at, model \\ @model_a) do
    total = columns |> Map.values() |> Enum.sum()

    %UsageEvent{
      model: model,
      provider: "anthropic",
      session_key: key,
      total_tokens: total,
      metadata: %{"harness" => "claude-code"},
      inserted_at: inserted_at
    }
    |> struct(columns)
    |> Repo.insert!()
    |> Repo.reload!()
  end

  defp rows(key) do
    Repo.all(
      from(e in UsageEvent,
        where: e.session_key == ^key,
        order_by: [asc: e.inserted_at, asc: e.id]
      )
    )
  end

  defp new_rows(key, %UsageEvent{id: id}), do: Enum.reject(rows(key), &(&1.id == id))

  defp sum(rows, field), do: rows |> Enum.map(&Map.fetch!(&1, field)) |> Enum.sum()

  defp meta_sum(rows, key), do: rows |> Enum.map(&(&1.metadata[key] || 0)) |> Enum.sum()

  defp seg(model, input), do: %{"model" => model, "input_tokens" => input}

  defp price(model, input) do
    Pricing.calculate_cost(%{
      model: model,
      input_tokens: input,
      output_tokens: 0,
      cache_read_tokens: 0,
      cache_write_tokens: 0
    })
  end

  describe "T1 growing marked totals" do
    test "write one row each, summing to the last total, counters differenced too" do
      key = "sess-rt-t1-0001"
      started = ago(1, :hour)

      totals = [
        {278_000_000, 1, 2, 1_000},
        {281_000_000, 2, 4, 2_000},
        {289_000_000, 3, 6, 3_000},
        {291_000_000, 4, 9, 4_500}
      ]

      for {cache_read, turns, calls, wall} <- totals do
        values = %{
          "input_tokens" => turns * 10,
          "output_tokens" => turns * 5,
          "cache_read_tokens" => cache_read,
          "turns" => turns,
          "client_tool_calls" => calls,
          "wall_ms" => wall
        }

        assert {:ok, [_row]} = post(report(key, values, %{"started_at" => iso(started)}))
      end

      stored = rows(key)
      assert length(stored) == 4
      assert sum(stored, :cache_read_tokens) == 291_000_000
      assert sum(stored, :input_tokens) == 40
      assert sum(stored, :output_tokens) == 20
      diffs = Enum.map(stored, & &1.cache_read_tokens)
      assert diffs == [278_000_000, 3_000_000, 8_000_000, 2_000_000]
      assert meta_sum(stored, "turns") == 4
      assert meta_sum(stored, "client_tool_calls") == 9
      assert meta_sum(stored, "wall_ms") == 4_500
      assert Enum.map(stored, & &1.metadata["turns"]) == [1, 1, 1, 1]

      # Each row carries its report's FULL total, not its own difference.
      carried = Enum.map(stored, & &1.metadata["reported_total"]["cache_read_tokens"])
      assert carried == Enum.map(totals, &elem(&1, 0))

      last = List.last(stored).metadata["reported_total"]
      assert last["turns"] == 4
      assert last["client_tool_calls"] == 9
      assert last["wall_ms"] == 4_500
      assert last["input_tokens"] == 40
      assert last["started_at"] == iso(started)
    end
  end

  describe "T4a pre-fix rows" do
    test "the newest pre-fix row is the base, never their sum" do
      key = "sess-rt-t4a-0001"

      [278, 281, 289, 291]
      |> Enum.with_index()
      |> Enum.each(fn {millions, i} ->
        pre_fix_row!(key, %{cache_read_tokens: millions * 1_000_000}, ago(10 - i, :minute))
      end)

      unmarked =
        key
        |> report(%{"cache_read_tokens" => 295_000_000})
        |> Map.delete("running_total")

      assert {:ok, [row]} = post(unmarked)
      assert row.cache_read_tokens == 4_000_000
      refute Map.has_key?(row.metadata, "running_total_restart")
      refute Map.has_key?(row.metadata, "catch_up")
      assert row.metadata["reported_total"]["cache_read_tokens"] == 295_000_000
      assert length(rows(key)) == 5
    end
  end

  describe "T4b restart" do
    test "a smaller total with a new started_at is written whole, once marked" do
      key = "sess-rt-t4b-0001"
      s1 = ago(2, :day)
      s2 = ago(1, :hour)
      base = base_row!(key, reported(%{"cache_read_tokens" => 500_000_000}, s1))

      log =
        capture_log([level: :warning], fn ->
          for millions <- [1, 2, 3] do
            values = %{"cache_read_tokens" => millions * 1_000_000}
            assert {:ok, [_]} = post(report(key, values, %{"started_at" => iso(s2)}))
          end
        end)

      written = new_rows(key, base)
      assert Enum.map(written, & &1.cache_read_tokens) == [1_000_000, 1_000_000, 1_000_000]
      assert Enum.map(written, & &1.metadata["running_total_restart"]) == [true, nil, nil]
      assert log =~ "running total restarted"
      assert log =~ ~s(session_key="#{key}")
      assert log =~ "base_total_tokens=500000000"
      assert log =~ "reported_total_tokens=1000000"
      assert Enum.all?(written, &(&1.cache_read_tokens >= 0))
    end
  end

  describe "T4c catch-up over a big gap" do
    test "a 3-day-old pre-fix row: one catch-up row of the difference" do
      key = "sess-rt-t4c-0001"

      columns = %{
        input_tokens: 600_000_000,
        output_tokens: 500_000_000,
        cache_read_tokens: 1_000_000_000
      }

      old = pre_fix_row!(key, columns, ago(3, :day))

      values = %{
        "input_tokens" => 600_000_000,
        "output_tokens" => 500_000_000,
        "cache_read_tokens" => 2_560_000_000
      }

      assert {:ok, [row]} = post(report(key, values))
      assert row.cache_read_tokens == 1_560_000_000
      assert row.total_tokens == 1_560_000_000
      assert row.metadata["catch_up"] == true
      assert row.metadata["covers_from"] == iso(old.inserted_at)
    end
  end

  describe "T4d late report" do
    setup do
      level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: level) end)
    end

    test "a smaller total with the same started_at writes nothing" do
      key = "sess-rt-t4d-0001"
      s1 = ago(1, :hour)
      base_row!(key, reported(%{"input_tokens" => 2_000}, s1))

      log =
        capture_log([level: :info], fn ->
          late = report(key, %{"input_tokens" => 1_500}, %{"started_at" => iso(s1)})
          assert {:ok, []} = post(late)
        end)

      assert length(rows(key)) == 1
      assert log =~ "late running total ignored"
      refute log =~ "running total restarted"
    end
  end

  describe "T4e first-ever oversized report" do
    test "with a 3-day-old started_at it is split into catch-up rows that fit" do
      key = "sess-rt-t4e-0001"
      started = ago(3, :day)
      values = %{"cache_read_tokens" => 5_000_000_000}

      assert {:ok, written} = post(report(key, values, %{"started_at" => iso(started)}))
      assert length(written) == 3
      assert sum(written, :cache_read_tokens) == 5_000_000_000
      assert Enum.all?(written, &(&1.total_tokens <= 2_147_483_647))
      assert Enum.all?(written, &(&1.metadata["catch_up"] == true))
      assert Enum.all?(written, &(&1.metadata["covers_from"] == iso(started)))
      carried = Enum.map(written, & &1.metadata["reported_total"]["cache_read_tokens"])
      assert carried == [5_000_000_000, 5_000_000_000, 5_000_000_000]
    end

    test "with no started_at it is split and marked covers_from_unknown" do
      key = "sess-rt-t4e-0002"

      assert {:ok, written} = post(report(key, %{"cache_read_tokens" => 3_000_000_000}))
      assert length(written) == 2
      assert sum(written, :cache_read_tokens) == 3_000_000_000
      assert Enum.all?(written, &(&1.metadata["covers_from_unknown"] == true))
      assert Enum.all?(written, &(&1.metadata["catch_up"] == true))
    end

    # Architect's correction (1 Jan 2027): the 422 half uses a RECENT base
    # row, so the difference is not catch-up and must not be split.
    test "a non-catch-up difference that does not fit is refused naming the field" do
      key = "sess-rt-t4e-0003"
      base_row!(key, reported(%{"cache_read_tokens" => 1_000}), ago(1, :hour))

      log =
        capture_log([level: :warning], fn ->
          values = %{"cache_read_tokens" => 3_000_001_000}
          assert {:error, changeset} = post(report(key, values))
          assert Keyword.has_key?(changeset.errors, :cache_read_tokens)
        end)

      assert log =~ "running total refused"
      assert log =~ ~s(session_key="#{key}")
      assert length(rows(key)) == 1
    end
  end

  describe "T6 helper keys" do
    test "a helper key and its main key are differenced independently" do
      main = "sess-rt-0001"
      helper = "sess-rt-0001:sub-1"

      for {key, input} <- [{main, 1_000}, {helper, 400}, {main, 1_500}, {helper, 600}] do
        assert {:ok, [_]} = post(report(key, %{"input_tokens" => input}))
      end

      assert Enum.map(rows(main), & &1.input_tokens) == [1_000, 500]
      assert Enum.map(rows(helper), & &1.input_tokens) == [400, 200]
    end
  end

  describe "T9 client-sent reported_total" do
    test "is discarded from a plain HTTP report" do
      key = "sess-rt-t9-0001"

      attrs = %{
        "model" => @model_a,
        "provider" => "anthropic",
        "session_key" => key,
        "input_tokens" => 10,
        "metadata" => %{
          "harness" => "other",
          "reported_total" => %{"input_tokens" => 10_000},
          "catch_up" => true
        }
      }

      assert {:ok, [row]} = post(attrs)
      refute Map.has_key?(row.metadata, "reported_total")
      refute Map.has_key?(row.metadata, "catch_up")
      assert row.metadata["harness"] == "other"
    end

    test "is replaced by the server's on a running total" do
      key = "sess-rt-t9-0002"
      attrs = report(key, %{"input_tokens" => 10})
      attrs = put_in(attrs, ["metadata", "reported_total"], %{"input_tokens" => 999_999})

      assert {:ok, [row]} = post(attrs)
      assert row.metadata["reported_total"]["input_tokens"] == 10
    end
  end

  describe "T10 model changeover" do
    test "one base per key, model is a segment label, each row priced by its model" do
      key = "sess-rt-t10-0001"
      pre_fix_row!(key, %{input_tokens: 1_000}, ago(10, :minute), @model_b)

      segments = [
        %{"model" => @model_a, "task_id" => "task-t10", "input_tokens" => 600},
        %{"model" => @model_b, "task_id" => "task-t10", "input_tokens" => 1_100},
        %{"model" => @model_a, "task_id" => "task-t10", "input_tokens" => 1_300}
      ]

      attrs = report(key, %{"input_tokens" => 1_300}, %{"segments" => segments})

      assert {:ok, [b, a]} = post(attrs)
      assert {b.model, b.input_tokens} == {@model_b, 100}
      assert {a.model, a.input_tokens} == {@model_a, 200}
      assert b.cost_usd == price(@model_b, 100)
      assert a.cost_usd == price(@model_a, 200)
      assert b.metadata["reported_total"]["input_tokens"] == 1_300
      assert a.metadata["reported_total"]["input_tokens"] == 1_300
    end
  end

  describe "T11 plain HTTP reports" do
    test "another harness, no harness, or running_total false are stored as sent" do
      key = "sess-rt-t11-0001"

      plain = %{
        "model" => @model_a,
        "provider" => "anthropic",
        "session_key" => key,
        "input_tokens" => 700
      }

      other = Map.put(plain, "metadata", %{"harness" => "other"})
      marked_false = report(key, %{"input_tokens" => 700}, %{"running_total" => false})

      for attrs <- [plain, plain, other, other, marked_false, marked_false] do
        assert {:ok, [row]} = post(attrs)
        assert row.input_tokens == 700
        refute Map.has_key?(row.metadata, "reported_total")
      end

      assert length(rows(key)) == 6
    end
  end

  describe "T12 segments" do
    test "each segment above the base writes its own difference" do
      key = "sess-rt-t12-0001"
      base_row!(key, reported(%{"input_tokens" => 100}))
      segments = [seg(@model_a, 150), seg(@model_b, 180)]

      assert {:ok, [a, b]} =
               post(report(key, %{"input_tokens" => 180}, %{"segments" => segments}))

      assert {a.model, a.input_tokens} == {@model_a, 50}
      assert {b.model, b.input_tokens} == {@model_b, 30}
    end

    test "a segment at or below the base writes nothing" do
      key = "sess-rt-t12-0002"
      base_row!(key, reported(%{"input_tokens" => 160}))
      segments = [seg(@model_a, 150), seg(@model_b, 180)]

      assert {:ok, [b]} = post(report(key, %{"input_tokens" => 180}, %{"segments" => segments}))
      assert {b.model, b.input_tokens} == {@model_b, 20}
    end

    test "a decreasing list, a last entry off the top level, or over 100 entries is refused" do
      key = "sess-rt-t12-0003"

      bad = [
        {[seg(@model_a, 150), seg(@model_b, 140)], 140},
        {[seg(@model_a, 150), seg(@model_b, 180)], 200},
        {Enum.map(1..101, &seg(@model_a, &1)), 101}
      ]

      for {segments, top} <- bad do
        attrs = report(key, %{"input_tokens" => top}, %{"segments" => segments})
        assert {:error, changeset} = post(attrs)
        assert Keyword.has_key?(changeset.errors, :segments)
      end

      assert rows(key) == []
    end

    test "stage and task come from each segment" do
      key = "sess-rt-t12-0004"
      stage_id = Ecto.UUID.generate()

      segments = [
        seg(@model_a, 5) |> Map.merge(%{"task_id" => "task-one", "stage_id" => stage_id}),
        seg(@model_a, 9) |> Map.merge(%{"task_id" => nil, "stage_id" => nil})
      ]

      attrs = report(key, %{"input_tokens" => 9}, %{"segments" => segments})
      assert {:ok, [one, two]} = post(attrs)
      assert {one.task_id, one.metadata["stage_id"]} == {"task-one", stage_id}
      assert {two.task_id, two.metadata["stage_id"]} == {nil, nil}
    end
  end

  describe "T13 catch-up mark" do
    test "a 3-day-old base row marks the new rows" do
      key = "sess-rt-t13-0001"
      base = base_row!(key, reported(%{"input_tokens" => 100}), ago(3, :day))

      assert {:ok, [row]} = post(report(key, %{"input_tokens" => 150}))
      assert row.metadata["catch_up"] == true
      assert row.metadata["covers_from"] == iso(base.inserted_at)
    end

    test "a 1-hour-old base row does not" do
      key = "sess-rt-t13-0002"
      base_row!(key, reported(%{"input_tokens" => 100}), ago(1, :hour))

      assert {:ok, [row]} = post(report(key, %{"input_tokens" => 150}))
      refute Map.has_key?(row.metadata, "catch_up")
      refute Map.has_key?(row.metadata, "covers_from")
    end
  end

  describe "rule 10: cost of the base query" do
    # Prints the plan into the CI log; the architect accepts a seq scan.
    test "EXPLAIN ANALYZE of the base query" do
      now = DateTime.utc_now()

      filler =
        for i <- 1..5_000 do
          %{
            id: Platform.Types.UUIDv7.generate(),
            model: @model_a,
            provider: "anthropic",
            session_key: "sess-rt-explain-#{rem(i, 250)}",
            input_tokens: i,
            total_tokens: i,
            metadata: %{"harness" => "claude-code"},
            inserted_at: DateTime.add(now, -i, :second)
          }
        end

      filler
      |> Enum.chunk_every(1_000)
      |> Enum.each(&Repo.insert_all(UsageEvent, &1))

      Repo.query!("ANALYZE agent_usage_events")

      {sql, params} =
        Ecto.Adapters.SQL.to_sql(:all, Repo, UsageReport.base_query("sess-rt-explain-7"))

      %{rows: plan} = Repo.query!("EXPLAIN ANALYZE " <> sql, params)
      lines = Enum.map(plan, fn [line] -> line end)

      header = "\n[usage_report EXPLAIN ANALYZE, 5000 rows, 250 keys]\n"
      IO.puts(header <> Enum.join(lines, "\n"))

      assert Enum.any?(lines, &(&1 =~ "Execution Time"))
    end
  end
end
