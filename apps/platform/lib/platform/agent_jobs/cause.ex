defmodule Platform.AgentJobs.Cause do
  @moduledoc """
  Why a run of a timed job was not started, or ended without a result: read
  when it ends, and only from what core knows at that moment (task 01a2a5fc).

    * `agent_was_paused`: the agent is paused, archived, or paused by the
      spending guard;
    * `agent_signed_out`, `agent_stopped`: what the agent host reports;
    * `agent_offline`: no connection to the agent's runtime;
    * `model_unavailable`, `model_no_answer`: how the agent's last model call
      in the run's own time ended (`Platform.AgentJobs.Runs.model_call/3`):
      refused, for example for want of credits, or without an answer from the
      AI service;
    * `not_known`: everything else. The usage limit of an owner's own
      subscription is one of these: core can't see it.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Platform.AgentHost
  alias Platform.AgentJobs.Run
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Hosting.AgentGuard
  alias Platform.Repo

  @doc "Never raises: a run ends whether or not its cause can be read."
  @spec of(Run.t()) :: String.t()
  def of(%Run{} = run) do
    case Repo.one(from(a in Agent, where: a.id == ^run.agent_id)) do
      %Agent{} = agent -> read(agent, run)
      nil -> "not_known"
    end
  rescue
    error ->
      Logger.warning("[AgentJobs] cause of run #{run.id}: " <> Exception.message(error))
      "not_known"
  catch
    :exit, _reason -> "not_known"
  end

  defp read(agent, run) do
    runtime = Federation.get_runtime_for_agent(agent)
    host = AgentHost.status(agent)

    cond do
      agent.status != "active" or AgentGuard.paused?(agent) -> "agent_was_paused"
      match?(%{state: :needs_login}, host) -> "agent_signed_out"
      match?(%{state: state} when state in [:stopped, :crashed], host) -> "agent_stopped"
      told_to_stop?(runtime) -> "agent_stopped"
      not online?(runtime) -> "agent_offline"
      match?(%{"model" => "refused"}, run.core_check) -> "model_unavailable"
      match?(%{"model" => "no_answer"}, run.core_check) -> "model_no_answer"
      true -> "not_known"
    end
  end

  defp told_to_stop?(%AgentRuntime{managed_by: "install", desired_state: "stopped"}), do: true
  defp told_to_stop?(_runtime), do: false

  defp online?(%AgentRuntime{runtime_id: id}) when is_binary(id), do: RuntimePresence.online?(id)
  defp online?(_runtime), do: false
end
