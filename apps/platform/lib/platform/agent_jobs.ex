defmodule Platform.AgentJobs do
  @moduledoc """
  Timed jobs of agents (task 01a2a5fc): work an agent does on a schedule,
  kept in the database, so it survives a restart of the agent, of its
  computer and of core, and every due time leaves a record.

  This is not `Platform.Responsibilities` (declared in code, next times held
  in memory) and not `Platform.Plugins.Jobs` (code that runs inside core).

    * `Platform.AgentJobs.Schedule`: when a job is due.
    * `Platform.AgentJobs.Runs`: one row per due time, and its way to an end.
    * `Platform.AgentJobs.Ticker`: looks every 30 seconds.
    * `Platform.AgentJobs.Dispatch`: wakes the agent for a due run.
    * `Platform.AgentJobs.Check`: whether a run passed.
    * `Platform.AgentJobs.Report`: posts one report per run.
    * `Platform.Federation.AgentJobTools`: the agent's tools.

  A job belongs to the AGENT, not to its runtime. Another harness, machine or
  login leaves it as it is. Deleting the agent deletes its jobs and their
  runs; reports already posted stay as messages.

  ## Who may

  `{:agent, agent_id}` for the agent's own jobs, or the `%Scope{}` of a
  person who passes `Platform.Access.Agents.manage?/2` (the agent's owner, or
  an admin). Nobody else, and a job somebody may not see answers
  `:not_found`, like one that doesn't exist.

  ## Limits

  20 jobs per agent, paused ones included; 15 minutes between two runs of
  a job; 96 runs in any 24 hours over all jobs of an agent that are on,
  counted from their real times over the next 7 days. Every refusal is
  `{:error, {code, sentence}}` and the sentence names the limit.

  ## What a job can cost

  There is no spending rule here. `Platform.Hosting.AgentGuard` pauses an
  agent above 5 credits in 10 minutes or 60 model calls in a minute, and only
  an admin resumes it; the monthly limit at the gateway is the outer bound.
  A job can't run every minute, and one that keeps failing pauses after five
  started runs, so it costs at most five runs. Without these two limits a job
  could wake its agent 1,440 times a day with only the guard to hold it: up to
  720 credits a day for an agent that stays just under it.
  """

  import Ecto.Query

  alias Platform.Access
  alias Platform.Access.Scope
  alias Platform.Accounts.User
  alias Platform.AgentJobs.{Job, Run, Runs, Schedule}
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.{Participant, Space}
  alias Platform.Repo

  @max_jobs 20
  @min_gap 15
  @max_runs_per_day 96
  @days_counted 7
  @day_s 24 * 60 * 60

  @type actor :: {:agent, binary()} | Scope.t()
  @type refusal :: {:error, {atom(), String.t()}}

  @doc "The jobs of agent `agent_id`, by name."
  @spec list(actor(), binary()) :: {:ok, [Job.t()]} | refusal()
  def list(actor, agent_id) do
    with {:ok, agent} <- agent_for(actor, agent_id) do
      {:ok,
       Repo.all(
         from(j in Job,
           where: j.agent_id == ^agent.id,
           order_by: [asc: fragment("lower(?)", j.name), asc: j.id]
         )
       )}
    end
  end

  @doc "One job."
  @spec get(actor(), binary()) :: {:ok, Job.t()} | refusal()
  def get(actor, job_id) do
    with true <- Platform.UUID.valid?(job_id),
         %Job{} = job <- Repo.one(from(j in Job, where: j.id == ^job_id)),
         {:ok, _agent} <- agent_for(actor, job.agent_id) do
      {:ok, job}
    else
      _ -> not_found()
    end
  end

  @doc "The newest runs of a job, at most `limit`."
  @spec runs(actor(), binary(), pos_integer()) :: {:ok, [Run.t()]} | refusal()
  def runs(actor, job_id, limit \\ 10) do
    with {:ok, job} <- get(actor, job_id), do: {:ok, Runs.list(job.id, limit)}
  end

  @doc """
  Creates a job for agent `agent_id`, turned on. `attrs`: see
  `Platform.AgentJobs.Job.changeset/2`. Option `:now`.
  """
  @spec create(actor(), binary(), map(), keyword()) :: {:ok, Job.t()} | refusal()
  def create(actor, agent_id, attrs, opts \\ []) do
    now = now(opts)

    with {:ok, agent} <- agent_for(actor, agent_id) do
      locked(agent.id, fn ->
        changeset = Job.changeset(%Job{agent_id: agent.id}, attrs)

        with {:ok, job} <- valid(changeset),
             :ok <- room_for_job(agent.id),
             :ok <- space_ok(agent, job.space_id),
             {:ok, next} <- schedule_ok(job, now) do
          changeset
          |> Ecto.Changeset.put_change(:next_due_at, next)
          |> Repo.insert(mode: :savepoint)
          |> saved()
        end
      end)
    end
  end

  @doc """
  Changes a job. A changed schedule or time zone counts from now: times in
  between are not made up.
  """
  @spec update(actor(), binary(), map(), keyword()) :: {:ok, Job.t()} | refusal()
  def update(actor, job_id, attrs, opts \\ []) do
    now = now(opts)

    change_job(actor, job_id, fn agent, job ->
      changeset = Job.changeset(job, attrs)
      changed? = &Map.has_key?(changeset.changes, &1)

      with {:ok, wanted} <- valid(changeset),
           :ok <- if(changed?.(:space_id), do: space_ok(agent, wanted.space_id), else: :ok),
           {:ok, next} <-
             if(changed?.(:schedule) or changed?.(:time_zone),
               do: schedule_ok(wanted, now),
               else: {:ok, job.next_due_at}
             ) do
        next = if job.status == "on", do: next
        if changed?.(:space_id), do: Runs.move_open(job.id, wanted.space_id)

        changeset
        |> Ecto.Changeset.put_change(:next_due_at, next)
        |> Repo.update(mode: :savepoint)
        |> saved()
      end
    end)
  end

  @doc """
  Pauses a job. Missed runs whose report was waiting stay in its history and
  are not reported any more. A run that is already going may still finish.
  """
  @spec pause(actor(), binary(), keyword()) :: {:ok, Job.t()} | refusal()
  def pause(actor, job_id, opts \\ []) do
    now = now(opts)

    change_job(actor, job_id, fn _agent, job ->
      if job.status == "on", do: Runs.pause(job, "requested", now)
      {:ok, reload(job)}
    end)
  end

  @doc "Turns a paused job on. Its next due time counts from now."
  @spec turn_on(actor(), binary(), keyword()) :: {:ok, Job.t()} | refusal()
  def turn_on(actor, job_id, opts \\ []) do
    now = now(opts)

    change_job(actor, job_id, fn agent, job ->
      with "paused" <- job.status,
           wanted = %{job | status: "on"},
           :ok <- space_ok(agent, job.space_id),
           {:ok, next} <- schedule_ok(wanted, now) do
        job
        |> Ecto.Changeset.change(status: "on", paused_reason: nil, next_due_at: next)
        |> Repo.update()
        |> saved()
      else
        "on" -> {:ok, job}
        refusal -> refusal
      end
    end)
  end

  @doc "Deletes a job and its runs. Reports already posted stay."
  @spec delete(actor(), binary(), keyword()) :: :ok | refusal()
  def delete(actor, job_id, opts \\ []) do
    now = now(opts)

    change_job(actor, job_id, fn _agent, job ->
      going =
        Repo.one(from(r in Run, where: r.job_id == ^job.id and r.status == "running", limit: 1))

      Repo.delete_all(from(j in Job, where: j.id == ^job.id))
      # The runs that waited for it need not wait any longer.
      if going, do: Runs.free_waiting(going, now)
      :ok
    end)
  end

  # ── Who ───────────────────────────────────────────────────────────────

  defp agent_for(actor, agent_id) do
    with true <- Platform.UUID.valid?(agent_id),
         %Agent{} = agent <- Repo.one(from(a in Agent, where: a.id == ^agent_id)),
         true <- allowed?(actor, agent) do
      {:ok, agent}
    else
      _ -> not_found()
    end
  end

  defp allowed?({:agent, agent_id}, %Agent{id: id}), do: agent_id == id

  # Only a person's Scope: a runtime's carries its owner's permissions, and
  # would let one agent change another of the same owner.
  defp allowed?(%Scope{actor: %User{}} = scope, %Agent{} = agent),
    do: Access.Agents.manage?(scope, agent)

  defp allowed?(_actor, _agent), do: false

  defp not_found, do: {:error, {:not_found, "There is no such timed job or agent."}}

  # ── Space ─────────────────────────────────────────────────────────────

  @doc "Whether `agent` can still work and write in `space_id`."
  @spec space_open?(Agent.t(), binary() | nil) :: boolean()
  def space_open?(%Agent{} = agent, space_id), do: space_ok(agent, space_id) == :ok

  defp space_ok(agent, space_id) do
    space = if space_id, do: Chat.get_space(space_id)

    cond do
      not match?(%Space{}, space) or not reachable?(agent, space) ->
        {:error, {:space_not_found, "The agent can't reach that space."}}

      space.kind not in ["channel", "dm", "group"] ->
        {:error,
         {:space_kind,
          "A timed job reports in a channel, a group chat or a DM, not in this space."}}

      space.archived_at != nil or space.deletion_scheduled_at != nil ->
        {:error, {:space_archived, "That space is archived."}}

      not writer?(agent, space) ->
        {:error, {:not_in_space, "The agent is not in that space, or may not write there."}}

      true ->
        :ok
    end
  end

  # A DM or a group chat has no org; who is in it is what decides there.
  defp reachable?(_agent, %Space{kind: kind, org_id: nil}) when kind in ["dm", "group"], do: true
  defp reachable?(agent, space), do: Chat.agent_org_admissible?(agent.org_id, space.org_id)

  defp writer?(agent, space) do
    case Chat.get_agent_participant(space.id, agent.id) do
      %Participant{role: role} -> role != "observer"
      _ -> false
    end
  end

  # ── Limits ────────────────────────────────────────────────────────────

  defp room_for_job(agent_id) do
    if Repo.aggregate(from(j in Job, where: j.agent_id == ^agent_id), :count) < @max_jobs,
      do: :ok,
      else:
        {:error,
         {:too_many_jobs,
          "An agent can have at most #{@max_jobs} timed jobs, paused ones included."}}
  end

  # The next due time of `job`, if its schedule is within the limits.
  defp schedule_ok(job, now) do
    with {:ok, schedule} <- parse(job),
         :ok <- far_enough_apart(schedule),
         {:ok, next} <- next_after(schedule, now),
         :ok <- few_enough_a_day(job, schedule, now) do
      {:ok, next}
    end
  end

  defp parse(job) do
    case Schedule.parse(job.schedule, job.time_zone) do
      {:ok, schedule} ->
        {:ok, schedule}

      {:error, :unknown_time_zone} ->
        {:error,
         {:unknown_time_zone,
          "#{inspect(job.time_zone)} is not a known time zone. Use an IANA name such as Europe/Paris."}}

      {:error, :bad_schedule} ->
        {:error,
         {:bad_schedule,
          "The schedule must have five fields: minute, hour, day of month, month, day of week (0 to 6, Sunday is 0)."}}
    end
  end

  defp next_after(schedule, now) do
    case Schedule.next_after(schedule, now) do
      {:ok, next} -> {:ok, next}
      {:error, :never} -> {:error, {:never_due, "This schedule has no time in the next 4 years."}}
    end
  end

  # Integers sort before atoms, so `:infinity` passes.
  defp far_enough_apart(schedule) do
    if Schedule.shortest_gap_minutes(schedule) >= @min_gap,
      do: :ok,
      else:
        {:error,
         {:too_often, "There must be at least #{@min_gap} minutes between two runs of a job."}}
  end

  # Any 24 hours of the next 7 days. A paused job doesn't run, so it counts
  # when it is turned on.
  defp few_enough_a_day(%Job{status: "paused"}, _schedule, _now), do: :ok

  defp few_enough_a_day(job, schedule, now) do
    until = DateTime.add(now, @days_counted * @day_s, :second)

    others =
      for other <- other_jobs_on(job),
          {:ok, parsed} <- [Schedule.parse(other.schedule, other.time_zone)],
          do: parsed

    times =
      [schedule | others]
      |> Enum.flat_map(&Schedule.times(&1, now, until))
      |> Enum.map(&DateTime.to_unix/1)
      |> Enum.sort()

    crowded? =
      times
      |> Enum.zip(Enum.drop(times, @max_runs_per_day))
      |> Enum.any?(fn {first, over} -> over - first < @day_s end)

    if crowded?,
      do:
        {:error,
         {:too_many_runs,
          "An agent can have at most #{@max_runs_per_day} runs a day over all its timed jobs."}},
      else: :ok
  end

  defp other_jobs_on(job) do
    query = from(j in Job, where: j.agent_id == ^job.agent_id and j.status == "on")
    query = if job.id, do: from(j in query, where: j.id != ^job.id), else: query
    Repo.all(query)
  end

  # ── Saving ────────────────────────────────────────────────────────────

  defp change_job(actor, job_id, fun) do
    with {:ok, job} <- get(actor, job_id) do
      locked(job.agent_id, fn ->
        with %Job{} = job <- Repo.one(from(j in Job, where: j.id == ^job_id, lock: "FOR UPDATE")),
             {:ok, agent} <- agent_for(actor, job.agent_id) do
          fun.(agent, job)
        else
          _ -> not_found()
        end
      end)
    end
  end

  # One change of an agent's jobs at a time, so two saves can't both fit under
  # a limit. The agent row first, then the job row, as deleting an agent does.
  defp locked(agent_id, fun) do
    {:ok, result} =
      Repo.transaction(fn ->
        Repo.one(
          from(a in Agent, where: a.id == ^agent_id, lock: "FOR NO KEY UPDATE", select: a.id)
        )
        |> case do
          nil -> not_found()
          _ -> fun.()
        end
      end)

    result
  end

  defp valid(changeset) do
    case Ecto.Changeset.apply_action(changeset, :save) do
      {:ok, job} -> {:ok, job}
      {:error, changeset} -> invalid(changeset)
    end
  end

  defp saved({:ok, job}), do: {:ok, job}
  defp saved({:error, changeset}), do: invalid(changeset)

  defp invalid(changeset) do
    text =
      changeset
      |> Ecto.Changeset.traverse_errors(fn {message, opts} ->
        Enum.reduce(opts, message, fn {key, value}, text ->
          if is_binary(value) or is_number(value),
            do: String.replace(text, "%{#{key}}", to_string(value)),
            else: text
        end)
      end)
      |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)

    {:error, {:invalid, text}}
  end

  defp reload(job), do: Repo.one!(from(j in Job, where: j.id == ^job.id))

  defp now(opts), do: Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
end
