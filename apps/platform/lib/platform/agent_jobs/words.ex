defmodule Platform.AgentJobs.Words do
  @moduledoc """
  Every sentence people read about a timed job's run (task 01a2a5fc). The
  wording is agreed; the report in the space, the run details and the agent's
  page take it from here.

  Times are in the job's zone and dates always name it. A zone that is no
  longer known is shown as UTC, so that a report about exactly that can still
  be written.
  """

  alias Platform.AgentJobs.{Job, Run}

  @labels %{
    "passed" => "Passed",
    "failed" => "Failed",
    "empty" => "Empty",
    "missed" => "Missed"
  }

  # The words of the report's details and of the agent's page.
  @ui %{
    view_details: "View run details",
    due: "Due",
    started: "Started",
    finished: "Finished",
    output: "Output",
    check: "Check",
    not_recorded: "Not recorded",
    timed_jobs: "Timed jobs",
    on: "On",
    paused: "Paused",
    next_run: "Next run",
    last_run: "Last run",
    pause: "Pause",
    turn_on: "Turn on",
    delete: "Delete",
    delete_question: "Delete this timed job? Its reports stay in the space."
  }

  @invalid_schedule ~w(unknown_time_zone bad_schedule)
  @problem_lines 3

  @doc "A word or sentence of the details or of the agent's page, by key."
  @spec ui(atom()) :: String.t()
  def ui(key), do: Map.fetch!(@ui, key)

  @doc "The agent's page without a timed job."
  @spec no_jobs(String.t()) :: String.t()
  def no_jobs(name),
    do: "No timed jobs. Ask #{name} in a chat to do something on a schedule."

  @doc "The outcomes that have a label."
  @spec labelled?(term()) :: boolean()
  def labelled?(status), do: is_map_key(@labels, status)

  @doc "The outcome in one word."
  @spec label(String.t()) :: String.t()
  def label(status), do: Map.fetch!(@labels, status)

  @doc "`Ada · Due 24 Dec, 02:00 UTC · Run did not start`"
  @spec due_line(Run.t(), Job.t(), String.t()) :: String.t()
  def due_line(run, job, name),
    do: "#{name} · #{@ui.due} #{date_time(run.due_at, job)} · #{sentence(run, job, name)}"

  @doc "What happened."
  @spec sentence(Run.t(), Job.t(), String.t()) :: String.t()
  def sentence(%Run{status: "passed"} = run, job, _name),
    do: "Finished at #{time(run.finished_at, job)}"

  def sentence(%Run{status: "empty"}, _job, _name), do: "Run finished without a result"
  def sentence(%Run{status: "missed"}, _job, _name), do: "Run did not start"

  def sentence(%Run{status: "failed", cause: "no_result"} = run, job, _name),
    do: "Run started but did not finish by #{time(run.finish_by, job)}"

  def sentence(%Run{status: "failed", cause: "agent_failed"}, _job, name),
    do: "#{name} could not finish the work"

  def sentence(%Run{status: "failed"}, _job, _name), do: "The check did not pass"

  @doc """
  `Reason: …`, or nil. A run that pauses its job for good, and one whose
  sentence already says why, have none. It stands before everything the agent
  wrote.
  """
  @spec reason(Run.t(), String.t()) :: String.t() | nil
  def reason(%Run{status: "missed", cause: cause}, _name)
      when cause in ["space_unavailable" | @invalid_schedule],
      do: nil

  def reason(%Run{status: "missed", cause: cause}, name), do: "Reason: #{why(cause, name)}"

  def reason(%Run{status: "failed", cause: "no_result"} = run, name),
    do: "Reason: #{why(run.core_check["reason"], name)}"

  def reason(%Run{status: "empty", artifacts: artifacts}, _name),
    do: "Reason: #{nothing_in(artifacts || [])}"

  def reason(_run, _name), do: nil

  # A run is empty in two ways: it named nothing and wrote nothing, or
  # everything it named is empty (`Platform.AgentJobs.Check`).
  defp nothing_in([]), do: "There was no text, file or canvas."

  defp nothing_in(artifacts) do
    kinds = Enum.frequencies_by(artifacts, & &1["kind"])

    things =
      for {kind, n} when n != nil <- [{"file", kinds["file"]}, {"canvas", kinds["canvas"]}],
          do: "the " <> things(kind, n)

    are = if length(artifacts) == 1, do: "is", else: "are"
    "the " <> rest = Enum.join(things, " and ")
    "The #{rest} #{are} empty."
  end

  defp why("agent_offline", name), do: "#{name} was offline."
  defp why("agent_signed_out", name), do: "#{name} was not signed in."
  defp why("agent_stopped", name), do: "#{name} was stopped."
  defp why("agent_paused", name), do: "#{name} was paused."
  defp why("agent_was_paused", name), do: "#{name} was paused."
  defp why("model_unavailable", name), do: "#{name}'s AI model was not available."
  defp why("model_no_answer", _name), do: "The AI service didn't answer."
  defp why("agent_busy", name), do: "#{name} was still busy with another timed job."
  defp why("core_down", _name), do: "Burrow was not running."
  defp why("previous_run_going", _name), do: "The run before it was still going."
  defp why(_cause, _name), do: "Not known."

  @doc "The lines that apply on top: started late, earlier misses, a pause."
  @spec extra_lines(Run.t(), Job.t(), String.t()) :: [String.t()]
  def extra_lines(run, job, name) do
    Enum.reject([late(run, job), earlier(run), stops(run, name)], &is_nil/1)
  end

  defp late(%Run{late: true, started_at: %DateTime{} = at}, job),
    do: "Started late, at #{time(at, job)}."

  defp late(_run, _job), do: nil

  defp earlier(%Run{missed_before: 0}), do: nil

  defp earlier(%Run{missed_before: n, status: status}) do
    also = if status == "missed", do: "also ", else: ""

    if n == 1,
      do: "1 earlier run was #{also}missed.",
      else: "#{n} earlier runs were #{also}missed."
  end

  defp stops(%Run{core_check: %{"paused_job" => "five_failures"}}, name),
    do: stopped("five_failures", name)

  defp stops(%Run{status: "missed", cause: cause}, name), do: stopped(cause, name)
  defp stops(_run, _name), do: nil

  @doc """
  Why a job doesn't run, by the cause of its last run or its `paused_reason`.
  Nil for a pause that somebody asked for.
  """
  @spec stopped(String.t() | nil, String.t()) :: String.t() | nil
  def stopped("five_failures", _name),
    do: "This job is paused after 5 runs in a row without a passed result."

  def stopped("agent_paused", name), do: "This job waits until #{name} is active again."

  def stopped("space_unavailable", name),
    do: "This job is paused because #{name} can no longer post in its space."

  def stopped(cause, name) when cause in @invalid_schedule,
    do:
      "This job is paused because its schedule or time zone is no longer valid. " <>
        "Ask #{name} to set it up again."

  def stopped(_cause, _name), do: nil

  @doc """
  Why `Platform.AgentJobs.turn_on/3` refused, for a person. Nil when the job is
  gone or no longer theirs to change.
  """
  @spec not_turned_on(atom(), String.t()) :: String.t() | nil
  def not_turned_on(:too_many_runs, name),
    do:
      "This job can't be turned on: #{name} would have more than 96 runs a day. " <>
        "Pause another timed job first."

  def not_turned_on(code, name)
      when code in [:space_not_found, :space_kind, :space_archived, :not_in_space],
      do: stopped("space_unavailable", name)

  def not_turned_on(:not_found, _name), do: nil
  def not_turned_on(_schedule, name), do: stopped("bad_schedule", name)

  @doc """
  What the check said when it did not pass: the agent's own notes when it said
  no, then what core found, one line per problem and at most three.
  """
  @spec check_lines(Run.t(), String.t()) :: [String.t()]
  def check_lines(%Run{status: "failed", cause: "check"} = run, name) do
    agent = run.agent_check || %{}

    said =
      case agent do
        %{"passed" => false, "notes" => notes} when is_binary(notes) -> [notes]
        %{"passed" => true, "notes" => nil} -> ["#{name} did not say what was checked."]
        _ -> []
      end

    found = Enum.map((run.core_check || %{})["problems"] || [], &problem(&1, name))
    Enum.take(said ++ found, @problem_lines)
  end

  def check_lines(_run, _name), do: []

  defp problem(%{"problem" => "before_start", "name" => thing}, _name),
    do: "#{thing} was made before this run."

  defp problem(%{"problem" => "not_by_agent", "name" => thing}, name),
    do: "#{thing} was not made by #{name}."

  defp problem(%{"problem" => "not_found", "name" => thing}, _name),
    do: "#{thing} was not found."

  defp problem(%{"problem" => "empty", "name" => thing}, _name), do: "#{thing} is empty."

  defp problem(%{"problem" => "too_few", "kind" => kind} = problem, _name) do
    %{"expected" => expected, "found" => found} = problem

    made =
      case found do
        0 -> if expected == 1, do: "none was made", else: "none were made"
        1 -> "only 1 was made"
        n -> "only #{n} were made"
      end

    "Expected #{expected} #{things(kind, expected)}, but #{made}."
  end

  defp things("canvas", 1), do: "canvas"
  defp things("canvas", _n), do: "canvases"
  defp things("file", 1), do: "file"
  defp things("file", _n), do: "files"

  @doc "`24 Dec, 02:00 CET`, in the job's zone."
  @spec date_time(DateTime.t(), Job.t()) :: String.t()
  def date_time(at, job) do
    local = local(at, job)
    "#{Calendar.strftime(local, "%-d %b, %H:%M")} #{zone(local)}"
  end

  defp time(at, job), do: at |> local(job) |> Calendar.strftime("%H:%M")

  defp local(at, job) do
    case DateTime.shift_zone(at, job.time_zone) do
      {:ok, local} -> local
      _ -> DateTime.shift_zone!(at, "Etc/UTC")
    end
  end

  # Some zones have no letters, only "-03".
  defp zone(%DateTime{zone_abbr: <<sign, _::binary>> = abbr}) when sign in ~c"+-",
    do: "UTC" <> abbr

  defp zone(%DateTime{zone_abbr: abbr}), do: abbr
end
