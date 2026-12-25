defmodule Platform.AgentHost.DeletedAgents do
  @moduledoc """
  The record that an agent was deleted, and the one way to delete an agent
  row (task 01a29e24 stage 1).

  ## Why a record

  Deleting an agent removes its `agents` row, and with it the only thing that
  told core the agent existed. The agent host may still be running it. A row
  here is positive proof that a person deleted this agent. "Not in `agents`"
  is not proof: a host can also run agents that belonged to another install.

  `deleted_agents` holds the agent's id and the time, nothing else: no foreign
  key, no org, no name. Core has no row-level security and one agent host
  serves the whole install, and agent ids are globally unique, so no org id is
  needed. Nothing lists the table to a person, an API, a tool or a log. Rows
  are never pruned, and agents deleted before the table existed are not in it.

  ## Order: commit, then stop

  `delete/2` runs one transaction and, once it has committed, asks the host to
  stop the agent (`Platform.AgentHost.Reconciler.request_stop/1`). A delete
  that fails, at any statement or at the commit itself, leaves the agent as it
  was and sends nothing: an agent that still exists is never stopped by it.

  The stop is one message, not a call, so a slow, busy or absent host does not
  hold the delete. If core dies between the commit and the stop, or the host
  is away, the stop is lost but the record is not: the check of the host's
  reports and the 30 s timer find the record and send the stop again
  (`Platform.AgentHost.Reconciler`).

  ## Which agents a retry may stop

  Only the ids `deleted_ids/1` answers: a record here AND no `agents` row. An
  id core never knew is not among them, so an agent of another install is left
  alone, and so is one whose row a restored database has again. A lookup that
  fails answers an error, never ids. Never derive the list from "no such
  agent" alone.

  ## Every path that deletes or retires an agent

  Deletes, and so go through `delete/2`:

    * the Control Center, `PlatformWeb.ControlCenter.AgentData.delete_agent/1`;
    * `Platform.ExternalAgents.delete_external_agent/1`. HTTP agents have no
      hosted process, so this records and sends nothing.

  Not deletes, and so record nothing:

    * account deletion: no agent row goes; the person's agents live on;
    * archiving or purging a space: agents are only participants there;
    * an organisation: nothing deletes one, and `agents.org_id` is
      `on_delete: :nilify_all`;
    * `Platform.Agents.Burrow.Starter.retire/1`: marks an agent that lives on;
    * archiving or pausing an agent, support agents included: can be undone;
    * giving an agent another runtime (`Platform.Federation`): it lives on;
    * agents managed by the workspace config: the Control Center refuses to
      delete them.

  SQL typed by hand records nothing, so nothing is stopped for it. A database
  trigger would record it, but would also record maintenance that deletes a
  row and puts it back, and that would be false proof.
  """

  use Ecto.Schema

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi
  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Repo

  # A lookup runs in the host's channel process, so it must not hold it long.
  @lookup_timeout_ms 2_000

  @primary_key {:agent_id, Ecto.UUID, autogenerate: false}

  schema "deleted_agents" do
    field(:deleted_at, :utc_datetime_usec)
  end

  @doc """
  Run `multi`, then record and delete `agent`, in one transaction; after the
  commit, ask the host to stop the agent if this install ran it.

  `multi` must already hold the `:revoke_runtimes` step
  (`Platform.Federation.revoke_runtimes_for_agent_multi/2`): its committed
  result says whether one of the agent's runtimes was install-managed. An
  agent with only external runtimes sends the host nothing.

  Returns `{:ok, changes}`, with the deleted row under `:agent`, or
  `{:error, reason}`. The reason is `:already_gone` when the row no longer
  exists, for example because another window deleted it first; nothing of
  `multi` is kept then.
  """
  @spec delete(Multi.t(), Agent.t()) :: {:ok, map()} | {:error, term()}
  def delete(%Multi{} = multi, %Agent{id: agent_id}) do
    multi
    |> Multi.run(:locked_agent, fn repo, _changes ->
      case repo.all(from(a in Agent, where: a.id == ^agent_id, lock: "FOR UPDATE")) do
        [agent] -> {:ok, agent}
        [] -> {:error, :already_gone}
      end
    end)
    |> Multi.insert(
      :deleted_agent,
      fn _changes -> %__MODULE__{agent_id: agent_id, deleted_at: DateTime.utc_now()} end,
      on_conflict: {:replace, [:deleted_at]},
      conflict_target: :agent_id
    )
    |> Multi.delete(:agent, fn %{locked_agent: agent} -> agent end)
    |> Repo.transaction()
    |> case do
      {:ok, %{revoke_runtimes: runtimes} = changes} ->
        if Enum.any?(runtimes, &AgentRuntime.install_managed?/1),
          do: Reconciler.request_stop(agent_id)

        {:ok, changes}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  @doc "True when the agent with this id was deleted. The id is a loaded agent's."
  @spec recorded?(binary()) :: boolean()
  def recorded?(agent_id) when is_binary(agent_id),
    do: Repo.exists?(from(d in __MODULE__, where: d.agent_id == ^agent_id))

  @doc """
  Which of `ids` are deleted agents: recorded here, and with no `agents` row.

  The ids are what an agent host reported, so malformed ones are dropped. A
  database error is `{:error, :unavailable}`, logged by its name only: the
  caller stops nothing and asks again later.
  """
  @spec deleted_ids([term()]) :: {:ok, [binary()]} | {:error, :unavailable}
  def deleted_ids(ids) when is_list(ids) do
    case Enum.filter(ids, &Platform.UUID.valid?/1) do
      [] -> {:ok, []}
      ids -> {:ok, lookup(ids)}
    end
  rescue
    error -> unavailable(inspect(error.__struct__))
  catch
    :exit, _reason -> unavailable("exit")
  end

  defp lookup(ids) do
    from(d in __MODULE__,
      left_join: a in Agent,
      on: a.id == d.agent_id,
      where: d.agent_id in ^ids and is_nil(a.id),
      select: d.agent_id
    )
    |> Repo.all(timeout: @lookup_timeout_ms)
  end

  defp unavailable(name) do
    Logger.warning("[AgentHost] could not look up deleted agents: #{name}")
    {:error, :unavailable}
  end
end
