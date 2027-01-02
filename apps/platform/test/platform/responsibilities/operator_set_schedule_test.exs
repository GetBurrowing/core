defmodule Platform.Responsibilities.OperatorSetScheduleTest do
  @moduledoc """
  A stored schedule marked `"operator_set"` survives the re-registration of
  every boot (task 01a0e882 stage 2), here on the retired goal heartbeat: an
  install whose admin once chose its schedule keeps it for a rollback.
  """
  use Platform.DataCase, async: false

  alias Platform.Repo
  alias Platform.Responsibilities
  alias Platform.Responsibilities.Handlers.AgentsGoalHeartbeat
  alias Platform.Responsibilities.Responsibility

  # A throwaway provider for the unmarked CONTROL row.
  defmodule ControlProvider do
    @moduledoc false
    def register do
      [
        %{
          key: "cadencetest.control",
          feature: "cadencetest",
          trigger_kind: "cron",
          trigger_config: %{"expression" => "0 * * * *"},
          scope: "global",
          context_provided: [],
          output_contract: %{},
          default_prompt_template: "",
          cost_profile: "low_freq_capable"
        }
      ]
    end
  end

  setup do
    {:ok, [row]} = Responsibilities.register(AgentsGoalHeartbeat)
    assert row.trigger_config == %{"expression" => "0 * * * *"}
    %{row: row}
  end

  defp row!(key \\ "agents.goal_heartbeat"), do: Repo.get_by!(Responsibility, key: key)

  test "a marked schedule survives the boot upsert; an unmarked control row is replaced", ctx do
    {:ok, [control]} = Responsibilities.register(ControlProvider)

    {:ok, _} =
      Responsibilities.update_responsibility(control, %{
        trigger_config: %{"expression" => "0 5 * * *"}
      })

    marked = %{"expression" => "0 16 * * *", "operator_set" => true}

    # Drift a declared, non-marker field so the test also sees the rest of the
    # row still refreshing from source.
    {:ok, _} =
      Responsibilities.update_responsibility(ctx.row, %{
        trigger_config: marked,
        enabled: true,
        metadata: %{"drifted" => true}
      })

    assert {:ok, [_]} = Responsibilities.register(AgentsGoalHeartbeat)
    assert {:ok, [_]} = Responsibilities.register(ControlProvider)

    heartbeat = row!()
    assert heartbeat.trigger_config == marked
    assert heartbeat.enabled
    assert heartbeat.metadata["task"] == "01a0b491"
    refute Map.has_key?(heartbeat.metadata, "drifted")

    # CONTROL: no marker, so the declared value wins.
    assert row!("cadencetest.control").trigger_config == %{"expression" => "0 * * * *"}
  end

  test "a row an admin switched off stays off", ctx do
    {:ok, _} = Responsibilities.update_responsibility(ctx.row, %{enabled: false})
    assert {:ok, [_]} = Responsibilities.register(AgentsGoalHeartbeat)
    refute row!().enabled
  end

  test "the on_conflict set list names exactly @upsert_replace_fields" do
    {declared, set} = Responsibilities.upsert_replace_fields()
    assert declared == set
  end
end
