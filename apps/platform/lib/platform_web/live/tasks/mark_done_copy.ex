defmodule PlatformWeb.Tasks.MarkDoneCopy do
  @moduledoc """
  The words of the task panel's Mark Done confirm on an `in_review` task
  (task 01a23eab stage 3). Pure: fed by `Platform.Tasks.unpassed_checks/1`,
  it returns strings and touches nothing.

  The confirm names every check that has not passed, by a display name
  (`check_label/1`), with `(pending)` or `(failed)` after it. Running counts
  as pending, because a left running check is stamped `"as" => "pending"`.
  After the semicolon it names only the chip labels the panel will actually
  show (`Left pending`, `Left failed`, or both), in order of first
  appearance. Lists never use an Oxford comma.
  """

  alias PlatformWeb.Tasks.StatusLabels

  @typedoc "One check as the copy sees it."
  @type check :: %{label: String.t(), as: String.t()}

  @title_unfinished "Mark done without finishing review?"
  @title_all_passed "Mark this task done?"

  @labels %{
    "pr_merged" => "Merge gate",
    "ci_passed" => "CI",
    "ci_check" => "CI check",
    "test_pass" => "Tests",
    "lint_pass" => "Lint",
    "type_check" => "Type check",
    "manual_approval" => "Manual approval",
    "code_review" => "Code review"
  }

  @doc """
  The display name of a check. `e2e_behavior` reads `E2E case N`, N being
  its 1-based order in the panel's E2E Behavior section (`e2e_index`). An
  unknown kind reads as itself with underscores turned into spaces and the
  first letter capitalised, never as a raw identifier.
  """
  @spec check_label(%{required(:kind) => String.t(), optional(atom()) => term()}) :: String.t()
  def check_label(%{kind: "e2e_behavior"} = check) do
    case Map.get(check, :e2e_index) do
      n when is_integer(n) -> "E2E case #{n}"
      _ -> "E2E case"
    end
  end

  def check_label(%{kind: kind}) when is_map_key(@labels, kind), do: Map.fetch!(@labels, kind)

  def check_label(%{kind: kind}) when is_binary(kind) do
    kind |> String.replace("_", " ") |> String.capitalize()
  end

  @doc """
  Turn `Tasks.unpassed_checks/1` rows into the copy's checks: a label and
  how the check will be left (`"pending"` or `"failed"`).
  """
  @spec checks([map()]) :: [check()]
  def checks(unpassed) when is_list(unpassed) do
    Enum.map(unpassed, fn row ->
      %{label: check_label(row), as: if(row.status == "failed", do: "failed", else: "pending")}
    end)
  end

  @doc "The dialog title."
  @spec title([check()]) :: String.t()
  def title([]), do: @title_all_passed
  def title(_checks), do: @title_unfinished

  @doc """
  The dialog sentence. For four or more checks it ends with a colon and the
  checks follow as `list/1`.
  """
  @spec body([check()]) :: String.t()
  def body([]), do: "All checks have passed."

  def body([%{} = one]) do
    "#{named(one)} hasn't passed; it will show as #{chips([one])}, marked by you."
  end

  def body(checks) when length(checks) <= 3 do
    names = join(Enum.map(checks, &named/1))
    "#{names} haven't passed; they will show as #{chips(checks)}, marked by you."
  end

  def body(checks) do
    count = length(checks)
    "These #{count} checks haven't passed; they will show as #{chips(checks)}, marked by you:"
  end

  @doc "The one-per-line list shown under the sentence for four or more checks, else `[]`."
  @spec list([check()]) :: [String.t()]
  def list(checks) when length(checks) >= 4, do: Enum.map(checks, &named/1)
  def list(_checks), do: []

  @doc "The secondary line, shown only while a review-phase agent holds a lease."
  @spec agent_line() :: String.t()
  def agent_line, do: "The agent reviewing this task will be stopped."

  @doc """
  The state-7 body: the task left review while the dialog was open. The
  status reads as the panel's badge does (`StatusLabels.status_label/1`).
  """
  @spec status_changed(String.t()) :: String.t()
  def status_changed(status) when is_binary(status) do
    "This task is no longer in review. It's now #{StatusLabels.status_label(status)}."
  end

  @doc """
  The state-6 line after the ✕. ` Nothing changed.` is guaranteed by
  `Tasks.complete_task/3`'s single transaction, so it is said for an error
  result. It is dropped after a time-out, when the outcome is unknown.
  """
  @spec failed(:error | :timeout) :: String.t()
  def failed(:error), do: "Couldn't mark this task done. Nothing changed."
  def failed(:timeout), do: "Couldn't mark this task done."

  defp named(%{label: label, as: as}), do: "#{label} (#{as})"

  defp chips(checks) do
    checks
    |> Enum.map(&"Left #{&1.as}")
    |> Enum.uniq()
    |> Enum.join(" or ")
  end

  # "A", "A and B", "A, B and C": never an Oxford comma.
  defp join([one]), do: one
  defp join(items), do: Enum.join(Enum.drop(items, -1), ", ") <> " and " <> List.last(items)
end
