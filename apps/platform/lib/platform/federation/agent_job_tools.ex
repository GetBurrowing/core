defmodule Platform.Federation.AgentJobTools do
  @moduledoc """
  The timed job tools of an agent (task 01a2a5fc), in the `space` bundle:
  definitions and handlers over `Platform.AgentJobs`. Whose jobs they are is
  the authenticated runtime's agent, never an argument.
  """

  alias Platform.AgentJobs
  alias Platform.AgentJobs.{Artifacts, Check, Job, Run, Runs, Words}
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Federation
  alias Platform.Federation.{ResultBound, ReturnSchemas}
  alias Platform.Repo

  import Ecto.Query, only: [from: 2]

  @names ~w(timed_job_save timed_job_list timed_job_delete timed_job_run_start timed_job_run_finish)
  @runs_listed 10
  @max_artifacts 20
  @max_text 4_000

  @doc "The names of these tools."
  @spec names() :: [String.t()]
  def names, do: @names

  @doc "The tool definitions."
  @spec definitions() :: [map()]
  def definitions do
    [save(), list(), delete(), run_start(), run_finish()]
    |> Enum.map(&Map.put(&1, :returns_schema, ReturnSchemas.for_tool(&1.name)))
  end

  defp save do
    %{
      name: "timed_job_save",
      description:
        "Create or change a timed job: work you do again and again on a schedule. " <>
          "Use this for any work on a schedule. Don't use crontab, a sleep loop or a session timer: " <>
          "they are lost when the agent or its computer restarts, and nobody is told. " <>
          "At each due time Burrow wakes you with a run_id. Every run is recorded, checked and " <>
          "reported in the job's space, also one that never started. " <>
          "Without job_id this creates a job; with job_id it changes only what you pass.",
      parameters: %{
        job_id: %{type: "string", description: "The job to change. Omit to create one."},
        name: %{type: "string", description: "Short name people see, unique among your jobs."},
        instructions: %{
          type: "string",
          description:
            "What to do, written for yourself on a day when you remember nothing. Only you and the people who manage you can read it."
        },
        schedule: %{
          type: "string",
          description:
            "Five cron fields: minute, hour, day of month, month, day of week (0 to 6, Sunday is 0). Every field must match. Example: \"0 2 * * *\" is 02:00 every day."
        },
        time_zone: %{
          type: "string",
          description:
            "IANA time zone the schedule is read in, such as Europe/Paris. Ask if you don't know it; never guess."
        },
        space_id: %{
          type: "string",
          description:
            "The channel, group chat or DM where every run is reported. You must be in it."
        },
        check: %{
          type: "string",
          description:
            "How you will tell a good result from a bad one, as a check you can really do after the work. Example: \"The report has at least 3 findings, each with a link that opens.\""
        },
        expects: %{
          type: "object",
          description:
            "What a run must produce: {\"kind\": \"report\"} for a written summary (the default), or {\"kind\": \"canvas\" or \"file\", \"min\": 1 to 20}.",
          schema: %{
            type: "object",
            properties: %{
              kind: %{type: "string", enum: ["report", "canvas", "file"]},
              min: %{type: "integer"}
            }
          }
        },
        start_within_min: %{
          type: "integer",
          description:
            "How many minutes after the due time a run may still start (5 to 720, default 30). After that it is missed. While another of your timed jobs runs, it waits longer: up to 6 hours, or until its own next due time."
        },
        finish_within_min: %{
          type: "integer",
          description:
            "How many minutes a started run has (5 to 720, default 60). Without a result by then it has failed."
        },
        on: %{type: "boolean", description: "false pauses the job, true turns it on again."}
      },
      returns: "The job, with its next due time in UTC and in its own time zone.",
      limitations:
        "To create a job you need name, instructions, schedule, time_zone, space_id and check. At most 20 jobs, paused ones included; at least 15 minutes between two runs of a job; at most 96 runs a day over all your jobs. A changed schedule or time zone, and turning a job on, count from now: times in between are not made up. Five runs in a row that fail or come out empty pause the job.",
      when_to_use:
        "When someone asks you to do something regularly, or you plan recurring work yourself."
    }
  end

  defp list do
    %{
      name: "timed_job_list",
      description: "Your own timed jobs, each with its settings, next due time and last 10 runs.",
      parameters: %{},
      returns:
        "%{jobs: [...], total, has_more}. `next_due_at` is UTC, `next_due_local` the same moment in the job's time zone; both are null while a job is paused. `total` is the number of your jobs; `has_more` is always false here, unless a size cap dropped rows.",
      limitations: "Shows your own jobs only.",
      when_to_use:
        "Before you create a job (it may exist already), to find a job_id, or to see how the last runs went."
    }
  end

  defp delete do
    %{
      name: "timed_job_delete",
      description:
        "Delete one of your timed jobs and the record of its runs. Reports already in the space stay.",
      parameters: %{job_id: %{type: "string", required: true, description: "The job to delete."}},
      returns: "%{job_id, deleted: true}",
      limitations:
        "Can't be undone. To stop a job for a while, call timed_job_save with on: false.",
      when_to_use: "When the work is not wanted any more."
    }
  end

  defp run_start do
    %{
      name: "timed_job_run_start",
      description:
        "Start a run of a timed job. Call it first when Burrow wakes you with a run_id. It returns what to do, how the result is checked, and when you must be finished.",
      parameters: %{
        run_id: %{type: "string", required: true, description: "The run_id you were woken with."}
      },
      returns:
        "%{run_id, job_id, name, instructions, check, expects, space_id, due_at, finish_by}",
      limitations:
        "Refused when the run was started before (`already_started`), when it is too late to start (`too_late`: the run is recorded as missed, so don't do the work), when it is over (`ended`), and while the job is paused (`job_paused`).",
      when_to_use: "Only when Burrow told you that a run is due."
    }
  end

  defp run_finish do
    %{
      name: "timed_job_run_finish",
      description:
        "End a run of a timed job and hand in its result. Burrow checks what it can see and posts one report in the job's space, so don't post the result yourself.",
      parameters: %{
        run_id: %{type: "string", required: true, description: "The run_id you started."},
        outcome: %{
          type: "string",
          required: true,
          enum: ["done", "failed"],
          schema: %{type: "string", enum: ["done", "failed"]},
          description: "done: you did the work. failed: you could not; say why in the summary."
        },
        summary: %{
          type: "string",
          description:
            "What came out of it, in plain words for the people in the space. For a job that expects a report, this is the report. At most 4000 characters."
        },
        artifacts: %{
          type: "array",
          description:
            "What this run made: canvases, and files you uploaded with attachment_upload_inline or attachment_upload_start. Each is {\"kind\": \"canvas\" or \"file\", \"id\": ...}. At most 20.",
          schema: %{
            type: "array",
            items: %{
              type: "object",
              required: ["kind", "id"],
              properties: %{
                kind: %{type: "string", enum: ["canvas", "file"]},
                id: %{type: "string"}
              }
            }
          }
        },
        check_passed: %{
          type: "boolean",
          required: true,
          description:
            "Whether the result passed the job's own check. Look at the result first: a command that ended with exit code 0 proves nothing."
        },
        check_notes: %{
          type: "string",
          description:
            "What you looked at and what you saw. Needed for a run to pass. At most 4000 characters."
        }
      },
      returns:
        "%{run_id, status, sentence, problems}. status is passed, failed or empty; problems says in plain sentences what did not hold.",
      limitations:
        "A run passes only if you say that the check passed, with notes, and Burrow finds every artifact you named: it exists, you may read it, it is not empty, you made or changed it during this run, and there are as many as the job expects. Without a summary and without an artifact the run is empty. A project file (file_add) can't be named, because it doesn't record who added it: upload it as an attachment. After finish_by the run has already failed and is reported. A run can be finished once.",
      when_to_use:
        "At the end of every run you started, also when the work failed. A run that nobody finishes counts as failed."
    }
  end

  # ── Handlers ──────────────────────────────────────────────────────────

  @doc "Runs one of these tools for the agent of `context`'s runtime."
  @spec execute(String.t(), map(), map()) :: {:ok, map()} | {:error, map()}
  def execute(tool, args, context) when tool in @names do
    with {:ok, agent, runtime} <- caller(context), do: run(tool, args, agent, runtime)
  end

  # The runtime decides who is calling, as everywhere on this surface.
  defp caller(context) do
    with runtime_id when is_binary(runtime_id) <- context[:runtime_id],
         %AgentRuntime{agent_id: agent_id} = runtime when is_binary(agent_id) <-
           Federation.get_runtime_by_runtime_id(runtime_id),
         %Agent{} = agent <- Repo.one(from(a in Agent, where: a.id == ^agent_id)) do
      {:ok, agent, runtime}
    else
      _ -> error(:no_agent, "Timed jobs belong to an agent, and this connection has none.", false)
    end
  end

  defp run("timed_job_save", args, agent, _runtime) do
    attrs = attrs(args)
    on = Map.get(args, "on")

    with :ok <- valid_on(on),
         {:ok, job} <- in_one(fn -> save(agent, args["job_id"], attrs, on) end) do
      {:ok, job(job)}
    end
  end

  defp run("timed_job_list", _args, agent, _runtime) do
    with {:ok, jobs} <- refused(AgentJobs.list(me(agent), agent.id)) do
      rows =
        Enum.map(jobs, fn job ->
          Map.put(job(job), :runs, Enum.map(Runs.list(job.id, @runs_listed), &run_row/1))
        end)

      {:ok, ResultBound.whole(:jobs, rows)}
    end
  end

  defp run("timed_job_delete", args, agent, _runtime) do
    case AgentJobs.delete(me(agent), args["job_id"]) do
      :ok -> {:ok, %{job_id: args["job_id"], deleted: true}}
      refusal -> refused(refusal)
    end
  end

  defp run("timed_job_run_start", args, agent, _runtime) do
    with {:ok, run, job} <- own_run(agent, args["run_id"]),
         {:ok, started} <- moved(Runs.start(run.id, DateTime.utc_now())) do
      {:ok,
       %{
         run_id: started.id,
         job_id: job.id,
         name: job.name,
         instructions: job.instructions,
         check: job.check_text,
         expects: job.expects,
         space_id: started.space_id,
         due_at: started.due_at,
         finish_by: started.finish_by
       }}
    end
  end

  defp run("timed_job_run_finish", args, agent, runtime) do
    with {:ok, run, job} <- own_run(agent, args["run_id"]),
         :ok <- going(run),
         {:ok, facts} <- facts(args, job, agent, runtime, run),
         verdict = Check.decide(facts),
         attrs = %{
           cause: verdict.cause,
           summary: facts.summary,
           artifacts: Enum.map(facts.artifacts, &stored/1),
           agent_check: verdict.agent_check,
           core_check: verdict.core_check
         },
         {:ok, ended} <- moved(Runs.finish(run.id, verdict.status, attrs, DateTime.utc_now())) do
      {:ok,
       %{
         run_id: ended.id,
         status: ended.status,
         sentence: Words.sentence(ended, job, agent.name),
         problems: Words.check_lines(ended, agent.name)
       }}
    end
  end

  # ── Saving ────────────────────────────────────────────────────────────

  @attrs %{
    "name" => "name",
    "instructions" => "instructions",
    "schedule" => "schedule",
    "time_zone" => "time_zone",
    "space_id" => "space_id",
    "check" => "check_text",
    "expects" => "expects",
    "start_within_min" => "start_within_min",
    "finish_within_min" => "finish_within_min"
  }

  defp attrs(args) do
    for {key, field} <- @attrs, Map.has_key?(args, key), into: %{}, do: {field, args[key]}
  end

  defp valid_on(on) when on in [nil, true, false], do: :ok
  defp valid_on(_on), do: error(:invalid, "on must be true or false.")

  defp save(agent, nil, attrs, on) do
    with {:ok, job} <- AgentJobs.create(me(agent), agent.id, attrs) do
      if on == false, do: AgentJobs.pause(me(agent), job.id), else: {:ok, job}
    end
  end

  # Paused first, so that a job being paused isn't held to the limits of one
  # that runs; turned on last, with its new settings.
  defp save(agent, job_id, attrs, on) do
    me = me(agent)

    with {:ok, _job} <- if(on == false, do: AgentJobs.pause(me, job_id), else: {:ok, nil}),
         {:ok, job} <- AgentJobs.update(me, job_id, attrs) do
      if on == true, do: AgentJobs.turn_on(me, job_id), else: {:ok, job}
    end
  end

  # All of one call or nothing of it.
  defp in_one(fun) do
    Repo.transaction(fn ->
      case fun.() do
        {:ok, job} -> job
        {:error, refusal} -> Repo.rollback(refusal)
      end
    end)
    |> refused()
  end

  # ── Runs ──────────────────────────────────────────────────────────────

  defp own_run(agent, run_id) do
    with true <- Platform.UUID.valid?(run_id),
         {%Run{} = run, %Job{} = job} <-
           Repo.one(
             from(r in Run,
               join: j in Job,
               on: j.id == r.job_id,
               where: r.id == ^run_id and j.agent_id == ^agent.id,
               select: {r, j}
             )
           ) do
      {:ok, run, job}
    else
      _ -> error(:not_found, "You have no run with this run_id.", false)
    end
  end

  defp moved({:ok, run}), do: {:ok, run}

  defp moved({:error, :already_started}),
    do: error(:already_started, "This run was already started. Finish it, don't start over.")

  defp moved({:error, :too_late}),
    do: error(:too_late, "It is too late: this run is over and is being reported.", false)

  defp moved({:error, :ended}),
    do: error(:ended, "This run is over and already reported. Its result stays as it is.", false)

  defp moved({:error, :job_paused}),
    do: error(:job_paused, "This job is paused, so the run is not wanted.", false)

  defp moved({:error, :not_started}),
    do: error(:not_started, "Call timed_job_run_start with this run_id first.")

  defp moved({:error, :not_found}),
    do: error(:not_found, "You have no run with this run_id.", false)

  defp going(%Run{status: "running"}), do: :ok
  defp going(%Run{status: "due"}), do: moved({:error, :not_started})
  defp going(_run), do: moved({:error, :ended})

  # A call that is wrong in form is refused and the run goes on, so the agent
  # can correct it. What a well-formed call says is judged once.
  defp facts(args, job, agent, runtime, run) do
    with {:ok, outcome} <- one_of(args, "outcome", ["done", "failed"]),
         {:ok, passed} <- one_of(args, "check_passed", [true, false]),
         {:ok, summary} <- text(args, "summary"),
         {:ok, notes} <- text(args, "check_notes"),
         {:ok, named} <- named(Map.get(args, "artifacts") || []) do
      {:ok,
       %{
         outcome: outcome,
         check_passed: passed,
         check_notes: notes,
         summary: summary,
         artifacts: Artifacts.load(named, agent, runtime, run.started_at),
         expects: job.expects
       }}
    end
  end

  defp one_of(args, key, values) do
    value = Map.get(args, key)

    if value in values,
      do: {:ok, value},
      else: error(:invalid, "#{key} must be #{Enum.map_join(values, " or ", &to_string/1)}.")
  end

  defp text(args, key) do
    case Map.get(args, key) do
      nil ->
        {:ok, nil}

      text when is_binary(text) ->
        if String.length(text) <= @max_text,
          do: {:ok, text},
          else: error(:invalid, "#{key} can have at most #{@max_text} characters.")

      _ ->
        error(:invalid, "#{key} must be text.")
    end
  end

  defp named(list) when is_list(list) and length(list) <= @max_artifacts do
    named =
      Enum.map(list, fn
        %{"kind" => kind, "id" => id} when kind in ["canvas", "file"] and is_binary(id) ->
          %{kind: kind, id: String.downcase(id)}

        _ ->
          :bad
      end)

    cond do
      :bad in named ->
        error(:invalid, "Each artifact needs kind (canvas or file) and id.")

      Enum.any?(named, &(&1.kind == "file" and Artifacts.project_file?(&1.id))) ->
        error(
          :project_file,
          "A project file doesn't record who added it, so it can't be checked. Upload it with attachment_upload_inline or attachment_upload_start and name that id."
        )

      true ->
        {:ok, named}
    end
  end

  defp named(_list),
    do: error(:invalid, "artifacts must be a list of at most #{@max_artifacts}.")

  defp stored(artifact) do
    %{
      "kind" => artifact.kind,
      "id" => artifact.id,
      "name" => artifact.name,
      "problem" => artifact.problem && to_string(artifact.problem)
    }
  end

  # ── Shapes ────────────────────────────────────────────────────────────

  defp me(agent), do: {:agent, agent.id}

  defp job(%Job{} = job) do
    %{
      job_id: job.id,
      name: job.name,
      instructions: job.instructions,
      schedule: job.schedule,
      time_zone: job.time_zone,
      space_id: job.space_id,
      check: job.check_text,
      expects: job.expects,
      start_within_min: job.start_within_min,
      finish_within_min: job.finish_within_min,
      on: job.status == "on",
      paused_reason: job.paused_reason,
      next_due_at: job.next_due_at,
      next_due_local: local(job)
    }
  end

  defp local(%Job{next_due_at: nil}), do: nil

  defp local(job) do
    case DateTime.shift_zone(job.next_due_at, job.time_zone) do
      {:ok, local} -> local |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      _ -> nil
    end
  end

  defp run_row(%Run{} = run) do
    %{
      run_id: run.id,
      status: run.status,
      due_at: run.due_at,
      started_at: run.started_at,
      finished_at: run.finished_at,
      cause: run.cause,
      summary: run.summary && String.slice(run.summary, 0, 300)
    }
  end

  defp refused({:error, {code, text}}), do: error(code, text)
  defp refused(ok), do: ok

  defp error(code, text, recoverable \\ true),
    do: {:error, %{error: text, code: code, recoverable: recoverable}}
end
