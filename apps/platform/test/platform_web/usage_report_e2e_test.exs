defmodule PlatformWeb.UsageReportE2ETest do
  @moduledoc """
  Task 01a2acfd stage 2: the stage's e2e_behavior cases, end to end through
  `POST /api/internal/usage-events` and a joined `RuntimeChannel` socket, one
  test per case. Keys and ids are invented. The concurrency case (barrier,
  outside the sandbox) lives in
  `test/platform/analytics/usage_report_concurrency_test.exs`.
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Platform.TenancyFixtures

  # Not imported: ConnCase's Phoenix.ConnTest and Plug.Conn export connect/2
  # and push/3 too, so the channel helpers are called by their full name.
  require Phoenix.ChannelTest

  alias Phoenix.ChannelTest, as: Channel

  alias Platform.Agents.Agent
  alias Platform.Analytics
  alias Platform.Analytics.{Pricing, UsageEvent}
  alias Platform.Federation
  alias Platform.Repo

  @model "claude-opus-5-5"
  @model_a "claude-opus-4-6"
  @model_b "claude-sonnet-4-6"

  setup do
    user = root_admin!()
    n = System.unique_integer([:positive])

    agent =
      %Agent{}
      |> Agent.changeset(%{slug: "e2e-agent-#{n}", name: "E2E agent #{n}", status: "active"})
      |> Repo.insert!()

    {:ok, runtime} = Federation.register_runtime(user.id, %{runtime_id: "e2e-rt-#{n}"})
    {:ok, activated, raw_token} = Federation.activate_runtime(runtime)
    {:ok, _linked} = Federation.link_agent(activated, agent)

    %{runtime: Federation.get_runtime(activated.id), token: raw_token, agent: agent}
  end

  defp post_report(conn, token, body) do
    conn
    |> put_req_header("authorization", "Bearer #{token}")
    |> put_req_header("content-type", "application/json")
    |> post(~p"/api/internal/usage-events", body)
  end

  defp joined_socket(ctx) do
    {:ok, socket} =
      Channel.connect(PlatformWeb.RuntimeSocket, %{
        "runtime_id" => ctx.runtime.runtime_id,
        "token" => ctx.token
      })

    topic = "runtime:#{ctx.runtime.runtime_id}"
    {:ok, _reply, socket} = Channel.subscribe_and_join(socket, topic, %{})
    socket
  end

  defp running_total(key, values, extra \\ %{}) do
    {counters, tokens} = Map.split(values, ["turns", "client_tool_calls", "wall_ms"])

    %{
      "model" => @model,
      "provider" => "anthropic",
      "session_key" => key,
      "running_total" => true,
      "task_id" => "task-e2e-0001",
      "metadata" => Map.merge(%{"harness" => "claude-code"}, counters)
    }
    |> Map.merge(tokens)
    |> Map.merge(extra)
  end

  defp rows(key) do
    Repo.all(
      from(e in UsageEvent,
        where: e.session_key == ^key,
        order_by: [asc: e.inserted_at, asc: e.id]
      )
    )
  end

  defp sum(rows, field), do: rows |> Enum.map(&Map.fetch!(&1, field)) |> Enum.sum()

  defp ago(amount, unit), do: DateTime.add(DateTime.utc_now(), -amount, unit)

  defp insert_row!(key, columns, metadata, inserted_at, model \\ @model) do
    %UsageEvent{
      model: model,
      provider: "anthropic",
      session_key: key,
      total_tokens: columns |> Map.values() |> Enum.sum(),
      metadata: metadata,
      inserted_at: inserted_at
    }
    |> struct(columns)
    |> Repo.insert!()
    |> Repo.reload!()
  end

  # e2e 01a2d19a-fc91-7002: interleaved HTTP totals, a helper key, dsh and pi
  # frames on the same key.
  test "e2e 1: interleaved main, helper, dsh and pi reports", %{conn: conn} = ctx do
    main = "sess-e2e-main"
    helper = "sess-e2e-main:sub-1"
    socket = joined_socket(ctx)

    frame = fn harness, cache_read ->
      Channel.push(socket, "usage_event", %{
        "model" => @model,
        "provider" => "anthropic",
        "session_key" => main,
        "cache_read_tokens" => cache_read,
        "metadata" => %{"harness" => harness}
      })

      :sys.get_state(socket.channel_pid)
    end

    http = fn key, cache_read, turns, wall ->
      values = %{"cache_read_tokens" => cache_read, "turns" => turns, "wall_ms" => wall}
      body = running_total(key, values)
      post_report(conn, ctx.token, body)
    end

    assert json_response(http.(main, 100, 1, 1_000), 201)
    assert json_response(http.(helper, 40, 1, 500), 201)
    assert json_response(http.(main, 250, 2, 2_000), 201)
    frame.("dsh", 7_000)
    assert json_response(http.(helper, 90, 2, 900), 201)
    assert %{"id" => nil, "stored" => false} = json_response(http.(main, 250, 2, 2_000), 200)
    frame.("openai_compatible", 5_000)
    assert %{"ids" => [_]} = json_response(http.(main, 400, 3, 3_000), 201)

    {http_rows, channel_rows} =
      main
      |> rows()
      |> Enum.split_with(&Map.has_key?(&1.metadata, "reported_total"))

    assert Enum.map(http_rows, & &1.cache_read_tokens) == [100, 150, 150]
    assert sum(http_rows, :cache_read_tokens) == 400
    assert http_rows |> Enum.map(& &1.metadata["turns"]) |> Enum.sum() == 3
    assert http_rows |> Enum.map(& &1.metadata["wall_ms"]) |> Enum.sum() == 3_000
    refute Enum.any?(http_rows, &Map.has_key?(&1.metadata, "running_total_restart"))

    assert Enum.map(http_rows, & &1.metadata["reported_total"]["cache_read_tokens"]) ==
             [100, 250, 400]

    assert Enum.map(channel_rows, & &1.cache_read_tokens) == [7_000, 5_000]
    assert sum(rows(helper), :cache_read_tokens) == 90

    # What DispatchMetrics sums for the task: the rows' turns, never a total.
    task_turns =
      (http_rows ++ rows(helper))
      |> Enum.filter(&(&1.task_id == "task-e2e-0001"))
      |> Enum.map(& &1.metadata["turns"])
      |> Enum.sum()

    assert task_turns == 5

    assert Analytics.usage_summary(%{}).total_cache_read_tokens == 490 + 12_000
  end

  # e2e 01a2d19a-fc91-7003: the 25 Dec refused value.
  test "e2e 2: the 25 Dec value as a total, a plain report and a frame", %{conn: conn} = ctx do
    key = "sess-e2e-big"

    insert_row!(
      key,
      %{cache_read_tokens: 1_000},
      %{"harness" => "claude-code", "reported_total" => %{"cache_read_tokens" => 2_900_000_000}},
      ago(1, :minute)
    )

    body = running_total(key, %{"cache_read_tokens" => 2_924_641_294})
    assert %{"id" => id, "ids" => [id]} = json_response(post_report(conn, ctx.token, body), 201)
    row = Repo.get!(UsageEvent, id)
    assert row.cache_read_tokens == 24_641_294
    assert row.metadata["reported_total"]["cache_read_tokens"] == 2_924_641_294

    plain = %{
      "model" => @model,
      "provider" => "anthropic",
      "session_key" => "sess-e2e-big-plain",
      "cache_read_tokens" => 2_924_641_294,
      "metadata" => %{"harness" => "other"}
    }

    assert %{"errors" => errors} = json_response(post_report(conn, ctx.token, plain), 422)
    assert Map.has_key?(errors, "cache_read_tokens")
    assert rows("sess-e2e-big-plain") == []

    socket = joined_socket(ctx)

    log =
      capture_log([level: :warning], fn ->
        Channel.push(socket, "usage_event", %{
          "model" => @model,
          "provider" => "anthropic",
          "session_key" => "sess-e2e-big-channel",
          "input_tokens" => 3_000_000_000
        })

        :sys.get_state(socket.channel_pid)
      end)

    assert Process.alive?(socket.channel_pid)
    assert log =~ "usage_event failed"
    assert log =~ "input_tokens"
    assert rows("sess-e2e-big-channel") == []
  end

  # e2e 01a2d19a-fc91-7005: restart, late, and a restart with unknown start.
  test "e2e 4: restart, late report, and unknown started_at", %{conn: conn} = ctx do
    key = "sess-e2e-restart"
    s1 = ago(2, :day) |> DateTime.to_iso8601()
    s2 = ago(1, :hour) |> DateTime.to_iso8601()

    base =
      insert_row!(
        key,
        %{cache_read_tokens: 1_000},
        %{
          "harness" => "claude-code",
          "reported_total" => %{"cache_read_tokens" => 500_000_000, "started_at" => s1}
        },
        ago(1, :minute)
      )

    post = fn values, extra -> post_report(conn, ctx.token, running_total(key, values, extra)) end

    log =
      capture_log([level: :warning], fn ->
        for millions <- [1, 2, 3] do
          values = %{"cache_read_tokens" => millions * 1_000_000}
          assert json_response(post.(values, %{"started_at" => s2}), 201)
        end
      end)

    assert log =~ "running total restarted"
    assert log =~ ~s(session_key="#{key}")

    late = post.(%{"cache_read_tokens" => 2_500_000}, %{"started_at" => s2})
    assert %{"id" => nil, "stored" => false} = json_response(late, 200)

    assert json_response(post.(%{"cache_read_tokens" => 100}, %{}), 201)

    since_s2 = Enum.reject(rows(key), &(&1.id == base.id))
    values = Enum.map(since_s2, & &1.cache_read_tokens)
    assert values == [1_000_000, 1_000_000, 1_000_000, 100]
    assert Enum.sum(values) == 3_000_100
    assert Enum.all?(rows(key), &(&1.cache_read_tokens >= 0 and &1.total_tokens >= 0))

    assert Enum.map(since_s2, & &1.metadata["running_total_restart"]) == [true, nil, nil, true]
  end

  # e2e 01a2d19a-fc91-7006: pre-fix rows with a 3-day gap, and a model
  # changeover in segments.
  test "e2e 5: pre-fix rows, catch-up, and a model changeover", %{conn: conn} = ctx do
    key = "sess-e2e-prefix"

    [newest | _] =
      [{291, 3 * 1_440}, {289, 3 * 1_440 + 5}, {281, 3 * 1_440 + 10}, {278, 3 * 1_440 + 15}]
      |> Enum.map(fn {millions, minutes} ->
        insert_row!(
          key,
          %{cache_read_tokens: millions * 1_000_000},
          %{"harness" => "claude-code"},
          ago(minutes, :minute)
        )
      end)

    unmarked =
      key
      |> running_total(%{"cache_read_tokens" => 295_000_000})
      |> Map.delete("running_total")

    assert %{"ids" => [first_id]} = json_response(post_report(conn, ctx.token, unmarked), 201)

    marked = running_total(key, %{"cache_read_tokens" => 297_000_000})
    assert %{"ids" => [second_id]} = json_response(post_report(conn, ctx.token, marked), 201)

    first = Repo.get!(UsageEvent, first_id)
    second = Repo.get!(UsageEvent, second_id)
    assert first.cache_read_tokens == 4_000_000
    assert first.metadata["catch_up"] == true
    assert first.metadata["covers_from"] == DateTime.to_iso8601(newest.inserted_at)
    assert second.cache_read_tokens == 2_000_000
    refute Map.has_key?(second.metadata, "catch_up")
    refute Map.has_key?(first.metadata, "running_total_restart")
    refute Map.has_key?(second.metadata, "running_total_restart")

    model_key = "sess-e2e-model"
    pre_fix = %{"harness" => "claude-code"}
    insert_row!(model_key, %{input_tokens: 1_000}, pre_fix, ago(5, :minute), @model_b)

    segments = [
      %{"model" => @model_a, "task_id" => "task-e2e-t1", "input_tokens" => 600},
      %{"model" => @model_b, "task_id" => "task-e2e-t1", "input_tokens" => 1_100},
      %{"model" => @model_a, "task_id" => "task-e2e-t2", "input_tokens" => 1_300}
    ]

    extra = %{"model" => @model_a, "segments" => segments}
    body = running_total(model_key, %{"input_tokens" => 1_300}, extra)

    assert %{"ids" => [b_id, a_id]} = json_response(post_report(conn, ctx.token, body), 201)
    b = Repo.get!(UsageEvent, b_id)
    a = Repo.get!(UsageEvent, a_id)
    assert {b.model, b.task_id, b.input_tokens} == {@model_b, "task-e2e-t1", 100}
    assert {a.model, a.task_id, a.input_tokens} == {@model_a, "task-e2e-t2", 200}
    assert b.cost_usd == price(@model_b, 100)
    assert a.cost_usd == price(@model_a, 200)
    assert b.metadata["reported_total"]["input_tokens"] == 1_300
    assert a.metadata["reported_total"]["input_tokens"] == 1_300
    assert length(rows(model_key)) == 3
  end

  defp price(model, input) do
    Pricing.calculate_cost(%{
      model: model,
      input_tokens: input,
      output_tokens: 0,
      cache_read_tokens: 0,
      cache_write_tokens: 0
    })
  end
end
