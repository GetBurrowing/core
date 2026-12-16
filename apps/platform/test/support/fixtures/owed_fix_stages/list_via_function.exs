rows = Platform.Tasks.OwedFixStages.list()

for r <- rows do
  [
    r.task_id,
    String.slice(r.title || "", 0, 60),
    r.status,
    r.blocked_cause_kind || "-",
    r.gate_stage_id,
    r.review_round_count,
    "v#{r.plan_version}"
  ]
  |> Enum.join(" | ")
  |> IO.puts()
end

IO.puts("TOTAL: #{length(rows)}")
