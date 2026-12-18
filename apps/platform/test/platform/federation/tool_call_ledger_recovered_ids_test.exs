defmodule Platform.Federation.ToolCallLedgerRecoveredIdsTest do
  @moduledoc """
  `ToolCallLedger.recovered_ids/2`: a failed ledger row is recovered by a
  later `ok` row of the same agent, task (nil matches nil) and tool alias
  family inside the window, and by nothing else.
  """
  use Platform.DataCase, async: true

  alias Platform.Federation.ToolCallLedger
  alias Platform.Federation.ToolCallRecord
  alias Platform.Repo

  @t0 ~U[2026-12-01 12:00:00.000000Z]

  defp row(attrs) do
    attrs = Map.new(attrs)

    Repo.insert!(%ToolCallRecord{
      id: Map.get(attrs, :id, Platform.Types.UUIDv7.generate()),
      runtime_id: "rt-recovered",
      agent_id: Map.fetch!(attrs, :agent_id),
      tool: Map.get(attrs, :tool, "stage_list"),
      status: Map.fetch!(attrs, :status),
      task_id: Map.get(attrs, :task_id),
      attribution: if(Map.get(attrs, :task_id), do: "explicit_arg", else: "unattributed"),
      inserted_at: Map.get(attrs, :at, @t0)
    })
  end

  defp failed(agent_id, attrs \\ []),
    do: row([agent_id: agent_id, status: "error"] ++ attrs).id

  defp ok(agent_id, seconds_after, attrs \\ []),
    do: row([agent_id: agent_id, status: "ok", at: DateTime.add(@t0, seconds_after)] ++ attrs)

  defp recovered?(id, minutes \\ 10),
    do: MapSet.member?(ToolCallLedger.recovered_ids([id], minutes), id)

  setup do
    %{agent: Ecto.UUID.generate(), task: Ecto.UUID.generate()}
  end

  test "an ok row of the same agent, task and tool inside the window recovers", %{
    agent: agent,
    task: task
  } do
    id = failed(agent, task_id: task)
    ok(agent, 60, task_id: task)
    assert recovered?(id)
  end

  test "nil task matches nil task, never a task", %{agent: agent, task: task} do
    a = failed(agent)
    ok(agent, 60)
    assert recovered?(a)

    b = failed(agent, tool: "task_get")
    ok(agent, 60, tool: "task_get", task_id: task)
    refute recovered?(b)
  end

  test "a different task, agent, tool or status does not recover", %{agent: agent, task: task} do
    other_task = failed(agent, task_id: task)
    ok(agent, 60, task_id: Ecto.UUID.generate())
    refute recovered?(other_task)

    other_agent = failed(agent, task_id: task, tool: "plan_get")
    ok(Ecto.UUID.generate(), 60, task_id: task, tool: "plan_get")
    refute recovered?(other_agent)

    other_tool = failed(agent, task_id: task, tool: "space_get_context")
    ok(agent, 60, task_id: task, tool: "space_list")
    refute recovered?(other_tool)

    not_ok = failed(agent, task_id: task, tool: "canvas_get")

    row(
      agent_id: agent,
      status: "error",
      task_id: task,
      tool: "canvas_get",
      at: DateTime.add(@t0, 60)
    )

    refute recovered?(not_ok)
  end

  test "the window is (failed, failed + minutes]", %{agent: agent} do
    at_edge = failed(agent, tool: "a_tool")
    ok(agent, 600, tool: "a_tool")
    assert recovered?(at_edge)

    past_edge = failed(agent, tool: "b_tool")
    ok(agent, 601, tool: "b_tool")
    refute recovered?(past_edge)
    assert recovered?(past_edge, 11)

    same_instant = failed(agent, tool: "c_tool")
    ok(agent, 0, tool: "c_tool")
    refute recovered?(same_instant)

    before = failed(agent, tool: "d_tool")
    ok(agent, -60, tool: "d_tool")
    refute recovered?(before)
  end

  test "the tool alias family matches either way round", %{agent: agent} do
    legacy_failed = failed(agent, tool: "suite_run")
    ok(agent, 60, tool: "burrow_run")
    assert recovered?(legacy_failed)

    canonical_failed = failed(agent, tool: "canvas_create")
    ok(agent, 60, tool: "canvas.create")
    assert recovered?(canonical_failed)
  end

  test "unknown, nil and malformed ids are never recovered, in one call", %{agent: agent} do
    id = failed(agent)
    ok(agent, 60)

    assert ToolCallLedger.recovered_ids([id, Ecto.UUID.generate(), nil, "nope", id], 10) ==
             MapSet.new([id])

    assert ToolCallLedger.recovered_ids([], 10) == MapSet.new()
  end

  test "a failed row with no agent is never recovered" do
    id = row(agent_id: nil, status: "error").id
    row(agent_id: nil, status: "ok", at: DateTime.add(@t0, 60))
    refute recovered?(id)
  end
end
