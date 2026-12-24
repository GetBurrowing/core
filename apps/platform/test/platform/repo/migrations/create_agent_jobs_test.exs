defmodule Platform.Repo.Migrations.CreateAgentJobsTest do
  @moduledoc """
  The tables of `20261224180000_create_agent_jobs`, as the suite's own
  migration run built them (task 01a2a5fc stage 1).
  """
  use Platform.DataCase, async: true

  defp column(sql, params), do: Repo.query!(sql, params).rows |> List.flatten()

  defp index(name),
    do: column("SELECT indexdef FROM pg_indexes WHERE indexname = $1", [name]) |> List.first()

  test "a due time of a job, and a name of an agent, are unique" do
    assert index("agent_job_runs_job_id_due_at_index") =~
             ~r/UNIQUE INDEX .* \(job_id, due_at\)$/

    assert index("agent_jobs_agent_id_name_index") =~
             ~r/UNIQUE INDEX .* \(agent_id, lower\(name\)\)$/
  end

  test "a tick reads through partial indexes" do
    assert index("agent_jobs_next_due_at_index") =~ ~r/\(next_due_at\) WHERE \(status = 'on'/
    assert index("agent_job_runs_open_index") =~ ~r/WHERE .*report_state IS NULL.*'due'/
  end

  test "deleting an agent or a job cascades; deleting a space leaves the job" do
    rules =
      Repo.query!("""
      SELECT conrelid::regclass::text, confrelid::regclass::text, confdeltype::text
      FROM pg_constraint
      WHERE contype = 'f' AND conrelid IN ('agent_jobs'::regclass, 'agent_job_runs'::regclass)
      ORDER BY 1, 2
      """).rows

    assert rules == [
             ["agent_job_runs", "agent_jobs", "c"],
             ["agent_jobs", "agents", "c"],
             ["agent_jobs", "chat_spaces", "n"]
           ]
  end

  test "both statuses and the report state are checked by the database" do
    checks =
      column(
        """
        SELECT conname::text FROM pg_constraint
        WHERE contype = 'c' AND conrelid IN ('agent_jobs'::regclass, 'agent_job_runs'::regclass)
        ORDER BY 1
        """,
        []
      )

    assert checks == [
             "agent_job_runs_report_message_check",
             "agent_job_runs_report_state_check",
             "agent_job_runs_status_check",
             "agent_jobs_status_check"
           ]
  end
end
