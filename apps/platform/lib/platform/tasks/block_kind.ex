defmodule Platform.Tasks.BlockKind do
  @moduledoc """
  How the plan engine tells one kind of `blocked` task from another
  (task 01a19f54).

  A task's `status` says only that it is blocked. WHY is recorded in two
  places, and every engine rule that acts on a blocked task reads them
  through this module so the rules cannot drift apart:

    * a SAFETY-NET block is `status == "blocked"` with
      `metadata["blocked_cause"]["kind"] == "execution.safety_net_fired"`.
      The stage safety net writes it through `Tasks.stamp_blocked_reason/3`;
      the cause also carries `stage_id`, `runtime_id`, `prior_status`, `at`,
      and is deleted on every exit from `blocked`;
    * a `needs_human` HOLD is an `execution_leases` row: status `blocked`,
      stage-scoped, metadata `needs_human` true
      (`RuntimeSupervision.needs_human_hold?/1`). The safety net's own chat
      post says `needs_human` in MESSAGE metadata only and creates no lease,
      so a safety-net block alone is not a hold;
    * a block raised by a person or an agent through `task_update`, or a
      dependency block, is `blocked` with NO `blocked_cause`;
    * other router causes (`execution.no_ack_timeout`,
      `execution.dispatch_dead_lettered`) are not safety-net blocks.

  Read-only. Nothing here writes.
  """

  alias Platform.Orchestration.RuntimeSupervision
  alias Platform.Tasks.Task

  @safety_net_kind "execution.safety_net_fired"

  @doc "The `blocked_cause` kind the stage safety net writes."
  @spec safety_net_kind() :: String.t()
  def safety_net_kind, do: @safety_net_kind

  @doc """
  The cause map of a task that is blocked BY THE SAFETY NET.

  `:not_blocked` for any other status, `:no_cause` for a block with no
  recorded cause, `:other_cause` for a block some other rule caused.
  """
  @spec safety_net_cause(Task.t()) ::
          {:ok, map()} | {:error, :not_blocked | :no_cause | :other_cause}
  def safety_net_cause(%Task{
        status: "blocked",
        metadata: %{"blocked_cause" => %{"kind" => @safety_net_kind} = cause}
      }),
      do: {:ok, cause}

  def safety_net_cause(%Task{status: "blocked", metadata: %{"blocked_cause" => %{}}}),
    do: {:error, :other_cause}

  def safety_net_cause(%Task{status: "blocked"}), do: {:error, :no_cause}
  def safety_net_cause(%Task{}), do: {:error, :not_blocked}

  @doc "Is `task` blocked by the safety net (and by nothing else on record)?"
  @spec safety_net_block?(Task.t()) :: boolean()
  def safety_net_block?(%Task{} = task), do: match?({:ok, _cause}, safety_net_cause(task))

  @doc """
  Is a `needs_human` hold open on `(task_id, stage_id)`? Such a hold keeps
  the task blocked whatever else is true; only a person, the filing runtime's
  own `execution.unblocked`, or the stage moving on ends it.
  """
  @spec needs_human_hold?(String.t(), String.t()) :: boolean()
  def needs_human_hold?(task_id, stage_id) when is_binary(task_id) and is_binary(stage_id) do
    task_id
    |> RuntimeSupervision.current_lease_for_stage(stage_id)
    |> RuntimeSupervision.needs_human_hold?()
  end
end
