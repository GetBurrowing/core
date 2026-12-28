defmodule Platform.AgentJobs.Check do
  @moduledoc """
  Who judges a run of a timed job (task 01a2a5fc). A pure decision over facts
  that `Platform.AgentJobs.Artifacts` has loaded.

  A run is `passed` only when both hold:

    * the AGENT says so: outcome `done`, `check_passed` true, and notes that
      say what it looked at;
    * CORE can see it: every named artifact exists, this agent may read it, it
      isn't empty, this agent made or changed it after the run started, and
      there are as many of the expected kind as the job asks for.

  Nothing at all, or only empty artifacts, is `empty`. Anything else is
  `failed`: `agent_failed` when the agent says it could not do the work,
  `check` when one of the two verdicts is missing. Both are kept apart.
  """

  @type artifact :: %{
          kind: String.t(),
          id: String.t(),
          name: String.t(),
          problem: nil | :not_found | :empty | :not_by_agent | :before_start
        }

  @type facts :: %{
          outcome: String.t(),
          check_passed: boolean(),
          check_notes: String.t() | nil,
          summary: String.t() | nil,
          artifacts: [artifact()],
          expects: map()
        }

  @type verdict :: %{
          status: String.t(),
          cause: String.t() | nil,
          agent_check: map(),
          core_check: map()
        }

  @doc "The end state of a run, its cause, and the two verdicts."
  @spec decide(facts()) :: verdict()
  def decide(facts) do
    problems = problems(facts)
    notes? = present?(facts.check_notes)
    agent? = facts.outcome == "done" and facts.check_passed and notes?

    {status, cause} =
      cond do
        facts.outcome != "done" -> {"failed", "agent_failed"}
        nothing?(facts) -> {"empty", nil}
        agent? and problems == [] -> {"passed", nil}
        true -> {"failed", "check"}
      end

    %{
      status: status,
      cause: cause,
      agent_check: %{
        "outcome" => facts.outcome,
        "passed" => facts.check_passed,
        "notes" => if(notes?, do: String.trim(facts.check_notes))
      },
      core_check: %{"passed" => problems == [], "problems" => problems}
    }
  end

  defp nothing?(%{artifacts: []} = facts), do: not present?(facts.summary)
  defp nothing?(%{artifacts: artifacts}), do: Enum.all?(artifacts, &(&1.problem == :empty))

  defp problems(facts) do
    named =
      for %{problem: problem} = artifact when problem != nil <- facts.artifacts do
        %{"problem" => to_string(problem), "kind" => artifact.kind, "name" => artifact.name}
      end

    named ++ missing(facts)
  end

  # A summary or anything else named is the report; without both the run is
  # `empty`, and a named thing that doesn't hold is a problem of its own.
  defp missing(%{expects: %{"kind" => "report"}}), do: []

  defp missing(%{expects: %{"kind" => kind, "min" => min}, artifacts: artifacts}) do
    found = Enum.count(artifacts, &(&1.kind == kind and &1.problem == nil))

    if found >= min,
      do: [],
      else: [%{"problem" => "too_few", "kind" => kind, "expected" => min, "found" => found}]
  end

  defp present?(text), do: is_binary(text) and String.trim(text) != ""
end
