defmodule PlatformWeb.Tasks.MarkDoneCopyTest do
  # Pure functions: no DB.
  use ExUnit.Case, async: true

  alias PlatformWeb.Tasks.MarkDoneCopy

  defp c(label, as), do: %{label: label, as: as}

  describe "check_label/1" do
    test "names every validation kind in words, never as an identifier" do
      expected = %{
        "pr_merged" => "Merge gate",
        "ci_passed" => "CI",
        "ci_check" => "CI check",
        "test_pass" => "Tests",
        "lint_pass" => "Lint",
        "type_check" => "Type check",
        "manual_approval" => "Manual approval",
        "code_review" => "Code review"
      }

      for {kind, label} <- expected, do: assert(MarkDoneCopy.check_label(%{kind: kind}) == label)

      # Every kind the schema allows has a word label.
      for kind <- Platform.Tasks.Validation.kinds() do
        refute MarkDoneCopy.check_label(%{kind: kind, e2e_index: 1}) =~ "_"
      end
    end

    test "an e2e case reads by its 1-based order in the E2E Behavior section" do
      assert MarkDoneCopy.check_label(%{kind: "e2e_behavior", e2e_index: 3}) == "E2E case 3"
    end
  end

  describe "checks/1" do
    test "running is left as pending, failed as failed" do
      rows = [
        %{kind: "pr_merged", status: "running", e2e_index: nil},
        %{kind: "ci_passed", status: "failed", e2e_index: nil},
        %{kind: "e2e_behavior", status: "pending", e2e_index: 2}
      ]

      assert MarkDoneCopy.checks(rows) == [
               c("Merge gate", "pending"),
               c("CI", "failed"),
               c("E2E case 2", "pending")
             ]
    end
  end

  describe "title/1 and body/1" do
    test "0 unpassed: the honest all-passed title and sentence" do
      assert MarkDoneCopy.title([]) == "Mark this task done?"
      assert MarkDoneCopy.body([]) == "All checks have passed."
      assert MarkDoneCopy.list([]) == []
    end

    test "1 unpassed, pending and failed" do
      assert MarkDoneCopy.title([c("Merge gate", "pending")]) ==
               "Mark done without finishing review?"

      assert MarkDoneCopy.body([c("Merge gate", "pending")]) ==
               "Merge gate (pending) hasn't passed; it will show as Left pending, marked by you."

      assert MarkDoneCopy.body([c("CI", "failed")]) ==
               "CI (failed) hasn't passed; it will show as Left failed, marked by you."
    end

    test "2 unpassed, mixed: chips in order of first appearance" do
      assert MarkDoneCopy.body([c("A", "failed"), c("B", "pending")]) ==
               "A (failed) and B (pending) haven't passed; they will show as Left failed or Left pending, marked by you."
    end

    test "3 unpassed: no Oxford comma" do
      body = MarkDoneCopy.body([c("A", "failed"), c("B", "pending"), c("C", "pending")])

      assert body ==
               "A (failed), B (pending) and C (pending) haven't passed; they will show as Left failed or Left pending, marked by you."

      refute body =~ ", and"
    end

    test "3 unpassed, all pending: only the chip that will appear is named" do
      assert MarkDoneCopy.body([c("A", "pending"), c("B", "pending"), c("C", "pending")]) ==
               "A (pending), B (pending) and C (pending) haven't passed; they will show as Left pending, marked by you."
    end

    test "4 or more: a count sentence ending in a colon, then one check per line" do
      checks = [
        c("Merge gate", "pending"),
        c("CI", "failed"),
        c("Tests", "pending"),
        c("Lint", "pending"),
        c("E2E case 1", "failed")
      ]

      assert MarkDoneCopy.body(checks) ==
               "These 5 checks haven't passed; they will show as Left pending or Left failed, marked by you:"

      assert MarkDoneCopy.list(checks) == [
               "Merge gate (pending)",
               "CI (failed)",
               "Tests (pending)",
               "Lint (pending)",
               "E2E case 1 (failed)"
             ]
    end

    test "fewer than 4 render no list" do
      assert MarkDoneCopy.list([c("A", "pending"), c("B", "pending"), c("C", "failed")]) == []
    end
  end

  describe "the real gates on tasks 01a23c97 and 01a23dcd" do
    # Read with plan_get on 2026-12-04. Each task's only unpassed validation
    # is its deploy stage's pr_merged gate, pending:
    #   01a23c97-7901-7000-9842-cd3553dc87c5  stage 7 "Deploy: PR merge"
    #   01a23dcd-8650-7000-af66-3d07d36d2920  stage 5 "Deploy: PR merge"
    # Every other gate on both plans (test_pass, lint_pass, e2e_behavior) passed.
    @real_unpassed %{
      "01a23c97-7901-7000-9842-cd3553dc87c5" => [
        %{kind: "pr_merged", status: "pending", e2e_index: nil}
      ],
      "01a23dcd-8650-7000-af66-3d07d36d2920" => [
        %{kind: "pr_merged", status: "pending", e2e_index: nil}
      ]
    }

    test "each reads as a Merge gate left pending" do
      for {_task_id, rows} <- @real_unpassed do
        checks = MarkDoneCopy.checks(rows)

        assert MarkDoneCopy.title(checks) == "Mark done without finishing review?"

        assert MarkDoneCopy.body(checks) ==
                 "Merge gate (pending) hasn't passed; it will show as Left pending, marked by you."
      end
    end
  end

  describe "the other lines" do
    test "agent, status-changed and failure copy" do
      assert MarkDoneCopy.agent_line() == "The agent reviewing this task will be stopped."

      assert MarkDoneCopy.status_changed("in_progress") ==
               "This task is no longer in review. It's now In Progress."

      assert MarkDoneCopy.status_changed("done") ==
               "This task is no longer in review. It's now Done."

      assert MarkDoneCopy.failed(:error) == "Couldn't mark this task done. Nothing changed."
      assert MarkDoneCopy.failed(:timeout) == "Couldn't mark this task done."
    end
  end
end
