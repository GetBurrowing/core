defmodule PlatformWeb.ControlCenter.TimedJobs do
  @moduledoc """
  "Timed jobs" on an agent's page (task 01a2a5fc stage 3): every job with its
  space, schedule and time zone, next and last run, and pausing, turning on
  and deleting it. Creating and changing one is done by asking the agent.

  Only for people who manage the agent. `Platform.AgentJobs` decides that, for
  the list and again for every event, with the person as they are at that
  moment, so nothing here has a check of its own to keep in step. Everybody
  else gets an empty element.

  A component of its own, so that its events are its own too.
  """
  use PlatformWeb, :live_component

  alias Platform.{Accounts, AgentJobs, Chat}
  alias Platform.Access.Scope
  alias Platform.AgentJobs.{Runs, Schedule, Words}

  @impl true
  def update(%{agent: agent, user_id: user_id}, socket) do
    # Another agent: an answer to a click on the last one is not for this one.
    same? = match?(%{agent: %{id: id}} when id == agent.id, socket.assigns)

    {:ok,
     socket
     |> assign(agent: agent, user_id: user_id)
     |> assign(refused: if(same?, do: socket.assigns.refused))
     |> load()}
  end

  @impl true
  def handle_event("pause", %{"id" => id}, socket) do
    AgentJobs.pause(scope(socket), id)
    {:noreply, socket |> assign(refused: nil) |> load()}
  end

  def handle_event("turn_on", %{"id" => id}, socket) do
    refused =
      case AgentJobs.turn_on(scope(socket), id) do
        {:ok, _job} -> nil
        {:error, {code, _text}} -> {id, Words.not_turned_on(code, socket.assigns.agent.name)}
      end

    {:noreply, socket |> assign(refused: refused) |> load()}
  end

  def handle_event("delete", %{"id" => id}, socket) do
    AgentJobs.delete(scope(socket), id)
    {:noreply, socket |> assign(refused: nil) |> load()}
  end

  defp scope(socket) do
    case Accounts.get_user(socket.assigns.user_id) do
      nil -> %Scope{}
      user -> Scope.for_user(user)
    end
  end

  defp load(socket) do
    agent = socket.assigns.agent

    case AgentJobs.list(scope(socket), agent.id) do
      {:ok, jobs} -> assign(socket, jobs: rows(jobs, agent, socket.assigns.refused))
      {:error, _refusal} -> assign(socket, jobs: nil)
    end
  end

  defp rows(jobs, agent, refused) do
    last = Runs.last_ended(Enum.map(jobs, & &1.id))

    for job <- jobs do
      valid? = match?({:ok, _schedule}, Schedule.parse(job.schedule, job.time_zone))
      run = last[job.id]

      %{
        id: job.id,
        name: job.name,
        on?: job.status == "on",
        space: space_name(job.space_id, agent),
        schedule: job.schedule,
        time_zone: job.time_zone,
        can_turn_on?: valid?,
        next: job.next_due_at && Words.date_time(job.next_due_at, job),
        last: run && {Words.label(run.status), Words.date_time(run.due_at, job)},
        note: note(job, agent, valid?, refused)
      }
    end
  end

  # What stops the job now, not what stopped it once: the agent may be back in
  # the space, or have set a new schedule.
  defp note(%{id: id}, _agent, _valid?, {id, text}) when is_binary(text), do: text
  defp note(_job, agent, false, _refused), do: Words.stopped("bad_schedule", agent.name)

  defp note(%{paused_reason: "space_unavailable"} = job, agent, true, _refused) do
    if not AgentJobs.space_open?(agent, job.space_id),
      do: Words.stopped("space_unavailable", agent.name)
  end

  defp note(%{paused_reason: "five_failures"}, agent, true, _refused),
    do: Words.stopped("five_failures", agent.name)

  defp note(%{status: "on", held_since: %DateTime{}}, agent, true, _refused),
    do: Words.stopped("agent_paused", agent.name)

  defp note(_job, _agent, true, _refused), do: nil

  # A DM or a group chat has no name of its own: it is called after the others
  # in it, as the agent sees them.
  defp space_name(nil, _agent), do: nil

  defp space_name(space_id, agent) do
    case Chat.get_space(space_id) do
      nil -> nil
      space -> Chat.display_name_for_space(space, Chat.list_participants(space.id), agent.id)
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="agent-timed-jobs" class={is_nil(@jobs) && "hidden"}>
      <section :if={@jobs} class="rounded-3xl border border-edge bg-base-100 p-5 shadow-sm">
        <h2 class="text-lg font-semibold text-base-content">{Words.ui(:timed_jobs)}</h2>

        <p :if={@jobs == []} class="mt-4 text-sm text-subtle">{Words.no_jobs(@agent.name)}</p>

        <ul :if={@jobs != []} class="mt-4 space-y-2">
          <li
            :for={job <- @jobs}
            id={"timed-job-#{job.id}"}
            class="rounded-2xl border border-edge px-4 py-3 text-sm text-base-content"
          >
            <div class="flex items-start justify-between gap-4">
              <div class="min-w-0">
                <p class="font-semibold wrap-anywhere">{job.name}</p>
                <p :if={job.space} class="text-subtle wrap-anywhere">{job.space}</p>
              </div>
              <span
                data-role="timed-job-state"
                class={[
                  "badge shrink-0",
                  if(job.on?, do: "badge-success", else: "badge-ghost border-subtle")
                ]}
              >
                {if job.on?, do: Words.ui(:on), else: Words.ui(:paused)}
              </span>
            </div>

            <p class="mt-2 font-mono text-xs wrap-anywhere">{job.schedule} {job.time_zone}</p>

            <dl class="mt-2 grid gap-x-4 gap-y-1 grid-cols-[max-content_minmax(0,1fr)]">
              <dt :if={job.next} class="text-subtle">{Words.ui(:next_run)}</dt>
              <dd :if={job.next} class="font-mono" data-role="timed-job-next">{job.next}</dd>
              <dt :if={job.last} class="text-subtle">{Words.ui(:last_run)}</dt>
              <dd :if={job.last} data-role="timed-job-last">
                {elem(job.last, 0)} · <span class="font-mono">{elem(job.last, 1)}</span>
              </dd>
            </dl>

            <p :if={job.note} data-role="timed-job-note" role="status" class="mt-2">{job.note}</p>

            <div class="mt-3 flex flex-wrap gap-2">
              <button
                :if={job.on?}
                type="button"
                phx-click="pause"
                phx-value-id={job.id}
                phx-target={@myself}
                aria-label={"#{Words.ui(:pause)} #{job.name}"}
                class="btn btn-sm btn-outline min-h-11 sm:min-h-8"
              >
                {Words.ui(:pause)}
              </button>
              <button
                :if={not job.on?}
                type="button"
                disabled={not job.can_turn_on?}
                phx-click="turn_on"
                phx-value-id={job.id}
                phx-target={@myself}
                aria-label={"#{Words.ui(:turn_on)} #{job.name}"}
                class="btn btn-sm btn-outline min-h-11 sm:min-h-8"
              >
                {Words.ui(:turn_on)}
              </button>
              <button
                type="button"
                phx-click="delete"
                phx-value-id={job.id}
                phx-target={@myself}
                data-confirm={Words.ui(:delete_question)}
                aria-label={"#{Words.ui(:delete)} #{job.name}"}
                class="btn btn-sm btn-ghost min-h-11 text-error sm:min-h-8"
              >
                {Words.ui(:delete)}
              </button>
            </div>
          </li>
        </ul>
      </section>
    </div>
    """
  end
end
