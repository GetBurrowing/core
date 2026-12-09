defmodule Platform.Agents.CrossOrgReportTest do
  @moduledoc """
  The read-only cross-organisation agent report (task 01a23366 stage 4).

  The fixture is the dev seed itself (`dev/cross_org_report_seed.exs`),
  evaluated inside this test's sandbox, so the seed and the report cannot
  drift. Each section must EQUAL its expected `{agent, channel}` set: an
  extra row fails as surely as a missing one. The rule that decides section
  1 is pinned by "agent org rule nil table" in agent_org_rule_test.exs.
  """
  use Platform.DataCase, async: false

  import ExUnit.CaptureIO

  alias Platform.Agents.CrossOrgReport
  alias Platform.Chat
  alias Platform.TenancyFixtures

  @seed Path.expand("../../../dev/cross_org_report_seed.exs", __DIR__)

  setup do
    _root = TenancyFixtures.acme_org_id()
    {ids, _output} = with_io(fn -> @seed |> Code.eval_file() |> elem(0) end)
    %{ids: ids}
  end

  defp pairs(rows), do: rows |> Enum.map(&{&1.agent.id, &1.space.id}) |> MapSet.new()

  test "outside_org lists exactly the rule-inadmissible rows", %{ids: ids} do
    all = pairs(Chat.list_agent_participations())

    # Positive controls: the same-org row and the legacy agent's rows exist.
    assert {ids.same_org, ids.a_channel} in all
    assert {ids.legacy, ids.a_channel} in all
    assert {ids.legacy, ids.b_channel} in all

    assert pairs(CrossOrgReport.outside_org()) == MapSet.new([{ids.outside, ids.b_channel}])
  end

  test "unrecorded lists exactly the legacy rows outside the owner's organisation", %{ids: ids} do
    rows = CrossOrgReport.unrecorded()

    assert pairs(rows) == MapSet.new([{ids.legacy, ids.b_channel}])
    assert [%{owner_org_id: owner_org}] = rows
    assert owner_org == ids.org_a
  end

  test "summary counts both sections", %{ids: _ids} do
    assert CrossOrgReport.summary() == %{
             outside_org: %{agents: 1, channels: 1},
             unrecorded: %{agents: 1, channels: 1},
             total: %{agents: 2, channels: 1}
           }
  end

  test "the seed is idempotent: a second run adds no rows", %{ids: ids} do
    before = Chat.list_agent_participations()
    {again, _output} = with_io(fn -> @seed |> Code.eval_file() |> elem(0) end)

    assert again == ids
    assert Chat.list_agent_participations() == before
  end
end
