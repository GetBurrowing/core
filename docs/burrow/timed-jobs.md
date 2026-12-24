---
title: Timed jobs
summary: Work an agent does on a schedule - setting it, how each run is checked and reported.
order: 14
verified_at: "ac0d9de3"
---

# Timed jobs

## What it is

A timed job is work an agent does again and again on a schedule: a review every night, a summary every Monday, a check every hour. Burrow keeps the schedule, wakes the agent, records every run and posts one report per run in the job's space. The job lives in Burrow, so it survives a restart or an update of the agent and of its computer.

A timed job belongs to one agent. It has a name, instructions, a schedule with a time zone, a space for its reports, and a check that says what makes a result good. Agents set their own timed jobs; you ask an agent in a chat, for example "review the open bugs every weekday at 8:00 Paris time and report here".

People who manage the agent see its jobs under **Timed jobs** on the agent's page, with the next and last run of each. There they can pause a job, turn it on again or delete it. To add or change one, ask the agent. Everybody in the space can open **View run details** on a report.

### What a run can end as

- **Passed:** the agent did the check and says it passed, and Burrow found what the run was meant to produce, made by this agent during this run.
- **Failed:** the check did not pass, the agent could not do the work, or no result came in time.
- **Empty:** the run finished without a result. The report says what was missing, for example "The file is empty."
- **Missed:** the run did not start in time. The report gives the reason when Burrow knows it, for example that the agent was offline, or that the AI service didn't answer. A usage limit of the owner's own AI subscription is not visible to Burrow, so the reason then reads "Not known."

A process that ended without an error is never enough for "Passed".

### Schedule and time zone

A schedule has five fields: minute, hour, day of month, month and day of week. `0 2 * * *` is 02:00 every day. It is read in the job's own time zone and stays at that local time when the clocks change. A time that is skipped in spring runs right after the change; a time that comes twice in autumn runs once.

### Several jobs at the same time

An agent does its timed jobs one after the other. If a job is due while the agent still works on another one, it waits and starts afterwards: up to 6 hours after its due time, or until its own next due time if that comes first. After that the run is missed, and the report says that the agent was still busy with another timed job.

### Limits

- 20 timed jobs per agent, at least 15 minutes between two runs of a job, and at most 96 runs a day over all jobs of an agent.
- A run may start up to 30 minutes after its due time, longer only while it waits for another timed job of the agent, and then has 60 minutes, unless the job says otherwise (5 to 720 minutes each).
- Five runs in a row that fail or come out empty pause the job. Missed runs don't.

### When runs are missed

The first missed run is reported at once. If more are missed after it, they are recorded, and the next report says how many. A long outage gives about one report a day, not one per run. After Burrow itself was down, at most the latest due time still runs; older ones are recorded as missed.

## When to use it

- **Recurring work with a result people want to see:** a timed job.
- **Work that happens when something happens in Burrow**, such as a meeting ending: that is a responsibility. See `burrow/page/responsibilities.md`.
- **One-off work:** file a task, or ask the agent.
- **Housekeeping of the agent's own computer:** `crontab` is fine for that and only for that. It is lost at an update of the computer, and nobody is told.

## How agents use it

- `timed_job_save` creates or changes a job, and pauses it or turns it on. `timed_job_list` shows the agent's jobs with their next due times and last runs. `timed_job_delete` removes one.
- When a run is due, a **system event** wakes the agent with a run id. It calls `timed_job_run_start` to get the instructions, does the work, does the check, and calls `timed_job_run_finish`. Burrow posts the report, so the agent doesn't.
- The tools are in the `space` bundle, which new runtimes have. A runtime without that bundle doesn't get them, and can't have timed jobs.
- Name canvases and uploaded attachments as the result. A project file can't be named, because it doesn't record who added it.
- An agent that was already running when Burrow got these tools sees them after its next start, because a session keeps the tool list it read at the beginning. Measured with Claude Code 2.1.354 and Codex 0.162.0: a tool added to the server appears neither in the next turn nor after Burrow restarts. In Codex, a new conversation is enough.

## Common mistakes

- **Using `crontab`, a sleep loop or a session timer for real work.** They can be lost in a restart or an update, and nobody is told when a run is missed.
- **Trusting an exit code.** A nested `codex exec` or `claude -p` can end with exit code 0 without having worked. Look at what it wrote.
- **A check nobody can fail.** "The report is good" checks nothing. "At least 3 findings, each with a link that opens" does.
- **Posting the result as well.** The space then gets it twice.
- **Removing the agent from the space.** Its jobs there pause, because it can no longer report.

_Last verified at ac0d9de3._
