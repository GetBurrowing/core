defmodule Platform.AgentJobs.Dispatch do
  @moduledoc """
  Wakes the agent for a run that is due (task 01a2a5fc). The ticker calls
  `wake/2` on every tick while the run waits.

  The signal holds the run's id and nothing else of the job: core keeps an
  undelivered signal where admins can read it. `space_id` is in its `metadata`
  only, because a runtime takes a top-level one as the place where a pending
  permission question is answered.

  ## A removed agent stays out

  Whether the agent is still in the space is checked before every send, the
  repeated ones too. If it is not, or the space is archived or gone, the run
  ends as missed, which tells people, and the job pauses. The signal also says
  `invite: false`, so the dispatch path, which seats an agent in a space a
  signal names, does not do so for this one, whenever it is delivered. A signal
  that found the runtime offline is never replayed at all: its `trigger_kind`
  is `cron`, which `Platform.Federation.DeadLetterPolicy` drops.

  ## When it sends

  Not while the runtime is offline or the agent is signed out: a later tick
  sends once it is back, until `start_by`. At most three times: the first
  time, after the runtime reconnected since the last send, and once at half of
  the start window.

  Nor while another timed job of the agent runs: the agent does one after the
  other. When that one ends, the run gets a new start window and its sends
  start again (`Platform.AgentJobs.Runs.free_waiting/2`).

  ## The run id comes first

  A runtime drops a wake as a copy when it equals one of the last second or
  two, and it compares only the first 50 characters of the prompt. Two jobs of
  one agent due in the same minute differ in nothing else, so the whole run id
  has to be in those 50 characters: put no text before it. The start of the id
  is not enough, because ids made close together begin the same.
  """

  import Ecto.Query, only: [from: 2]

  alias Platform.AgentHost
  alias Platform.AgentJobs
  alias Platform.AgentJobs.{Job, Run, Runs}
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Chat.AgentResponder
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo

  @key "agent_jobs.run"
  @max_sends 3

  @doc "Sends `run` to its agent if it is time to."
  @spec wake(Run.t(), DateTime.t()) :: :sent | :waiting | :gave_up
  def wake(%Run{status: "due"} = run, %DateTime{} = now) do
    agent = Repo.one(from(a in Agent, where: a.id == ^run.agent_id))

    cond do
      is_nil(agent) ->
        :waiting

      not AgentJobs.space_open?(agent, run.space_id) ->
        Runs.give_up(run.id, "space_unavailable", now)
        :gave_up

      not Runs.agent_busy?(run) and send_now?(run, connected_at(agent), now) and
          Runs.sent(run, now) ->
        AgentResponder.respond(signal(agent, run))
        :sent

      true ->
        :waiting
    end
  end

  defp send_now?(_run, nil, _now), do: false
  defp send_now?(%Run{send_count: 0}, _connected_at, _now), do: true
  defp send_now?(%Run{send_count: n}, _connected_at, _now) when n >= @max_sends, do: false

  defp send_now?(run, connected_at, now) do
    window = Repo.one(from(j in Job, where: j.id == ^run.job_id, select: j.start_within_min))
    half = DateTime.add(run.start_by, -window * 30, :second)

    DateTime.compare(connected_at, run.sent_at) == :gt or
      (DateTime.compare(now, half) != :lt and DateTime.compare(run.sent_at, half) == :lt)
  end

  # Since when the agent can be reached, or nil when it can't take a turn.
  defp connected_at(%Agent{runtime_type: "external"} = agent) do
    with %AgentRuntime{runtime_id: id} when is_binary(id) <-
           Federation.get_runtime_for_agent(agent),
         %{connected_at: at} <- RuntimePresence.status(id),
         false <- match?(%{state: :needs_login}, AgentHost.status(agent)) do
      at
    else
      _ -> nil
    end
  end

  defp connected_at(_agent), do: nil

  defp signal(agent, run) do
    %{
      reason: :system_event,
      metadata: %{
        agent_id: agent.id,
        agent_slug: agent.slug,
        responsibility_key: @key,
        feature: "agent_jobs",
        trigger_kind: "cron",
        prompt: prompt(run.id),
        prompt_status: :rendered,
        space_id: run.space_id,
        invite: false
      }
    }
  end

  @doc "What the agent is told. It names the run and nothing of the job."
  @spec prompt(binary()) :: String.t()
  def prompt(run_id) do
    """
    run_id #{run_id}: a timed job of yours is due.

    1. Call timed_job_run_start with this run_id first. It returns what to do, how the result is checked, and when you must be finished. If it refuses, stop: the run is over.
    2. Do the work in this turn and check the result. If you were told of several runs, do them one after the other, in the order they came.
    3. Call timed_job_run_finish with this run_id, also when you could not do the work. Without it the run counts as failed.

    Don't post the result or a comment yourself. Burrow posts one report in the space.
    """
    |> String.trim()
  end
end
