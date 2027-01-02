defmodule Platform.UsageRunningTotalFixtures do
  @moduledoc """
  One growing running-total session for the consumer tests of task 01a2acfd
  stage 4, fed through the real ingest (`Analytics.record_usage_report/2`,
  the HTTP path). Every id and session key is invented.

  The session has two task segments and two models:

    * report 1: `[t1/A]`
    * report 2: `[t1/A, t1/B]`
    * report 3: `[t1/A, t1/B, t2/A]`
    * report 4: report 3 again (nothing new, stores nothing)

  Each segment's values are cumulative over all models from the start of
  the transcript, so the last report's total is `last_total/0`, and
  `by_task/0` is that total split by task. A consumer that sums the raw
  reports instead would see `raw_sum/0`.

  Three difference rows are written: t1/A, t1/B and t2/A. So a consumer
  counting rows (DispatchMetrics `client_reports`) sees 2 for t1 and 1 for
  t2: it counts difference rows, not reports.
  """

  alias Platform.Analytics
  alias Platform.Analytics.UsageEvent
  alias Platform.Repo

  @model_a "claude-opus-4-6"
  @model_b "claude-sonnet-4-6"
  @tokens ~w(input_tokens output_tokens cache_read_tokens cache_write_tokens)
  @counters ~w(turns client_tool_calls wall_ms)

  # Cumulative values at the end of each segment.
  @seg1 %{
    "input_tokens" => 100,
    "output_tokens" => 10,
    "cache_read_tokens" => 1_000,
    "cache_write_tokens" => 5,
    "turns" => 1,
    "client_tool_calls" => 2,
    "wall_ms" => 1_000
  }
  @seg2 %{
    "input_tokens" => 250,
    "output_tokens" => 30,
    "cache_read_tokens" => 3_000,
    "cache_write_tokens" => 15,
    "turns" => 2,
    "client_tool_calls" => 4,
    "wall_ms" => 2_000
  }
  @seg3 %{
    "input_tokens" => 400,
    "output_tokens" => 50,
    "cache_read_tokens" => 6_000,
    "cache_write_tokens" => 20,
    "turns" => 4,
    "client_tool_calls" => 7,
    "wall_ms" => 4_000
  }

  def model_a, do: @model_a
  def model_b, do: @model_b

  @doc "The last reported total (report 3)."
  def last_total, do: @seg3

  @doc "The last total split by task: t1 ends at segment 2, t2 is the rest."
  def by_task do
    %{t1: @seg2, t2: Map.new(@seg3, fn {k, v} -> {k, v - @seg2[k]} end)}
  end

  @doc "What a consumer summing the four raw reports would see."
  def raw_sum do
    Map.new(@seg3, fn {k, _} -> {k, @seg1[k] + @seg2[k] + 2 * @seg3[k]} end)
  end

  @doc "The three difference rows, as `{task, model, values}`."
  def difference_rows do
    d2 = Map.new(@seg2, fn {k, v} -> {k, v - @seg1[k]} end)
    [{:t1, @model_a, @seg1}, {:t1, @model_b, d2}, {:t2, @model_a, by_task().t2}]
  end

  @doc """
  Posts the four reports for `agent_id` on tasks `t1`/`t2` with stages
  `s1`/`s2` and returns every row written (three). Started an hour ago, so
  no row is catch-up.
  """
  def feed_session!(agent_id, {t1, s1}, {t2, s2}, key \\ "sess-cons-0001") do
    started_at = DateTime.add(DateTime.utc_now(), -3_600, :second) |> DateTime.to_iso8601()
    s1_seg = segment(@seg1, t1, s1, @model_a)
    s2_seg = segment(@seg2, t1, s1, @model_b)
    s3_seg = segment(@seg3, t2, s2, @model_a)

    reports = [
      {[s1_seg], @seg1, t1, s1, @model_a},
      {[s1_seg, s2_seg], @seg2, t1, s1, @model_b},
      {[s1_seg, s2_seg, s3_seg], @seg3, t2, s2, @model_a},
      {[s1_seg, s2_seg, s3_seg], @seg3, t2, s2, @model_a}
    ]

    reports
    |> Enum.flat_map(fn {segments, top, task, stage, model} ->
      {counters, tokens} = Map.split(top, @counters)
      metadata = Map.merge(counters, %{"harness" => "claude-code", "stage_id" => stage})

      attrs =
        %{
          "agent_id" => agent_id,
          "model" => model,
          "provider" => "anthropic",
          "session_key" => key,
          "task_id" => task,
          "running_total" => true,
          "started_at" => started_at,
          "segments" => segments,
          "metadata" => metadata
        }
        |> Map.merge(tokens)

      {:ok, rows} = Analytics.record_usage_report(attrs, :http)
      rows
    end)
  end

  @doc """
  One row whose columns are tiny and whose `metadata.reported_total` is
  huge. No consumer may read the latter. Inserted directly, because the
  ingest discards a client-sent reported_total.
  """
  def huge_reported_total_row!(agent_id, task_id, stage_id) do
    huge = 9_000_000_000_000
    reported = Map.new(@tokens ++ @counters, &{&1, huge})

    %UsageEvent{
      agent_id: agent_id,
      task_id: task_id,
      model: @model_a,
      provider: "anthropic",
      session_key: "sess-cons-huge-0001",
      input_tokens: 3,
      output_tokens: 2,
      cache_read_tokens: 1,
      cache_write_tokens: 0,
      total_tokens: 6,
      metadata: %{
        "harness" => "claude-code",
        "stage_id" => stage_id,
        "turns" => 1,
        "client_tool_calls" => 1,
        "wall_ms" => 1,
        "reported_total" => Map.put(reported, "started_at", nil)
      }
    }
    |> Repo.insert!()
  end

  defp segment(values, task, stage, model) do
    values |> Map.put("task_id", task) |> Map.put("stage_id", stage) |> Map.put("model", model)
  end
end
