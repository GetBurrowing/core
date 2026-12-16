sql = ~S"""
SELECT t0."id", t0."title", t0."status", t0."metadata" -> 'blocked_cause' ->> 'kind', s2."id", t0."review_round_count", p1."id", p1."version" FROM "tasks" AS t0 INNER JOIN "plans" AS p1 ON (p1."task_id" = t0."id") AND p1."status" IN ('approved','completed') INNER JOIN "stages" AS s2 ON (s2."plan_id" = p1."id") AND (s2."status" = 'failed') INNER JOIN "projects" AS p3 ON p3."id" = t0."project_id" WHERE (NOT (exists((SELECT 1 FROM "plans" AS sp0 WHERE (((sp0."task_id" = t0."id") AND sp0."status" IN ('approved','completed')) AND (sp0."version" > p1."version")))))) AND (exists((SELECT 1 FROM "validations" AS sv0 WHERE (((sv0."stage_id" = s2."id") AND (sv0."kind" = 'e2e_behavior')) AND (sv0."status" = 'failed'))))) AND (NOT (exists((SELECT 1 FROM "stages" AS ss0 WHERE ((ss0."plan_id" = p1."id") AND ss0."status" IN ('pending','running')))))) AND (NOT (exists((SELECT 1 FROM "stages" AS ss0 WHERE (((ss0."plan_id" = p1."id") AND (ss0."name" = $1)) AND (ss0."position" > s2."position")))))) AND ((t0."status" = 'in_progress') OR ((t0."status" = 'blocked') AND t0."metadata" -> 'blocked_cause' ->> 'kind' = $2)) AND (((((t0."deleted_at" IS NULL) AND (t0."trust" != 'quarantined')) AND (t0."assignee_type" = 'agent')) AND NOT (t0."assignee_id" IS NULL)) AND (p3."dispatch_paused" = FALSE)) AND (NOT (exists((SELECT 1 FROM "execution_leases" AS se0 WHERE (se0."task_id" = t0."id") AND (((se0."status" = 'blocked') AND NOT (se0."stage_id" IS NULL)) AND coalesce(se0."metadata" ->> 'needs_human', 'false') = 'true'))))) ORDER BY t0."inserted_at", t0."id", s2."position"
"""

params = ["Address the failed behavioural gate", "execution.safety_net_fired"]

failed_cases =
  "SELECT evidence FROM validations WHERE stage_id = $1 AND kind = 'e2e_behavior' " <>
    "AND status = 'failed' ORDER BY inserted_at"

{:ok, rows} =
  Platform.Repo.transaction(fn ->
    Platform.Repo.query!("SET LOCAL transaction_read_only = on")
    %{rows: rows} = Platform.Repo.query!(sql, params)

    Enum.reject(rows, fn [_task, _title, _status, _kind, gate | _] ->
      %{rows: evidence} = Platform.Repo.query!(failed_cases, [gate])
      cases = Enum.map(evidence, fn [e] -> %{evidence: e} end)
      match?({:could_not_evaluate, _}, Platform.Tasks.ReviewDisposition.classify_all(cases))
    end)
  end)

for [task, title, status, kind, gate, rounds, _plan, version] <- rows do
  [
    Ecto.UUID.load!(task),
    String.slice(title || "", 0, 60),
    status,
    kind || "-",
    Ecto.UUID.load!(gate),
    rounds,
    "v#{version}"
  ]
  |> Enum.join(" | ")
  |> IO.puts()
end

IO.puts("TOTAL: #{length(rows)}")
