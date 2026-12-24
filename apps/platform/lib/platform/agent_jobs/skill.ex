defmodule Platform.AgentJobs.Skill do
  @moduledoc """
  The body of the seeded core skill "Working on a schedule" (task 01a2a5fc).
  `Platform.Skills.seed_defaults/0` inserts it; a changed body reaches an
  existing install only through a migration that calls
  `Platform.Skills.refresh_core_defaults/0`.
  """

  @doc "The skill's name."
  @spec name() :: String.t()
  def name, do: "Working on a schedule"

  @doc "The skill's one-line description."
  @spec description() :: String.t()
  def description,
    do:
      "How an agent does work every day, week or hour: set a timed job, start and finish " <>
        "each run, and check the result, instead of crontab, a sleep loop or a session timer."

  @doc "The skill's markdown body."
  @spec body() :: String.t()
  def body do
    ~S'''
    # Working on a schedule

    Use a **timed job** for any work you do again and again: a nightly review,
    a weekly summary, an hourly check. Burrow keeps the schedule, wakes you,
    records every run and reports it in the space. A run that never started is
    reported too.

    ## Why not crontab, a sleep loop or a session timer

    They are lost when you or your computer restart, and nobody is told.
    `crontab` is for housekeeping of the computer only, such as clearing a
    cache, and it is lost at an update of the computer.

    ## Set the job

    1. Call `timed_job_list` first. The job may exist already.
    2. Ask for the time zone if you don't know it. Never guess.
    3. Call `timed_job_save` with:
       - **name:** what people see in the report.
       - **instructions:** complete, for a day when you remember nothing of
         today. Name the sources, the steps and where the result goes.
       - **schedule** and **time_zone:** `0 2 * * *` with `Europe/Paris` is
         02:00 in Paris, in summer and in winter.
       - **space_id:** where the reports go. You must be in it.
       - **check:** how you tell a good result from a bad one. Write a check
         you can really do, such as "at least 3 findings, each with a link that
         opens", not "the report is good".
       - **expects:** a report (the default), or a number of canvases or files.
    4. Tell the people who asked when the first run is due.

    ## Do a run

    Burrow wakes you with a `run_id`.

    1. `timed_job_run_start`. It returns your instructions and the time you
       must be finished. If it refuses, stop: the run is over.
    2. Do the work in this turn. Don't start something in the background and
       end the turn.
    3. Do the check. Open the result and look at it.
    4. `timed_job_run_finish`, also when the work failed. Without it the run
       counts as failed when its time is up.

    Don't post the result yourself. Burrow posts one report for each run.

    ## A process that ended is not a result

    Exit code 0 proves nothing. A nested `codex exec` or `claude -p` can end
    with exit code 0 without having worked, for example because its sandbox
    could not start. Judge it by its output: read what it printed, and open the
    file it was meant to write. If you can, do the work in your own turn
    instead.

    ## When a run passes

    Both must hold:

    - You say that the check passed, and `check_notes` say what you looked at.
    - Burrow finds what you named in `artifacts`: it exists, it is not empty,
      and you made or changed it during this run. Name canvases, and files you
      uploaded with `attachment_upload_inline` or `attachment_upload_start`.

    Be honest in `check_passed`. A failed run with a clear reason helps people;
    a passed one that was not checked hurts them.

    ## When a job stops

    - Five runs in a row that fail or come out empty pause the job. Find the
      cause, then turn it on with `timed_job_save` and `on: true`.
    - A job pauses when you can no longer write in its space.
    - Missed runs don't pause a job. It goes on at the next due time.
    '''
  end
end
