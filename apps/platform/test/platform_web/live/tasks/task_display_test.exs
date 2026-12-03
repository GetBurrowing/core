defmodule PlatformWeb.Tasks.TaskDisplayTest do
  @moduledoc """
  Task 01a0cef1 stage 3: priority badges mark the exception, not the rule.

  The board is ordered by priority, so only `critical` (filled error) and
  `high` (outlined error) carry colour. `medium`, `low`, nil and unknown
  strings such as "urgent" share the neutral ghost badge. `badge-success` is
  the product's success/healthy token and must never read as a priority.

  Exact-string assertions, not substring checks: a substring test on
  "badge-ghost" would pass for a class that carried a colour token as well.
  """
  use ExUnit.Case, async: true

  alias PlatformWeb.Tasks.TaskDisplay

  @expected [
    {"critical", "badge badge-error badge-sm"},
    {"high", "badge badge-error badge-outline badge-sm"},
    {"medium", "badge badge-ghost badge-sm"},
    {"low", "badge badge-ghost badge-sm"},
    {nil, "badge badge-ghost badge-sm"},
    {"urgent", "badge badge-ghost badge-sm"}
  ]

  describe "priority_badge_class/1" do
    for {priority, class} <- @expected do
      test "#{inspect(priority)} maps to #{class}" do
        assert TaskDisplay.priority_badge_class(unquote(priority)) == unquote(class)
      end
    end

    test "no priority maps to a class containing badge-success or badge-warning" do
      for priority <- ["critical", "high", "medium", "low", nil, "urgent", ""] do
        class = TaskDisplay.priority_badge_class(priority)

        refute class =~ "badge-success",
               "#{inspect(priority)} maps to #{class}, which uses the healthy token"

        refute class =~ "badge-warning",
               "#{inspect(priority)} maps to #{class}, which carries warning colour"
      end
    end

    test "only critical and high carry a colour token" do
      coloured =
        for priority <- ["critical", "high", "medium", "low", nil, "urgent"],
            not String.contains?(TaskDisplay.priority_badge_class(priority), "badge-ghost"),
            do: priority

      assert coloured == ["critical", "high"]
    end
  end

  # ── Effective phase assignee (task 01a2350b stage 2) ──────────────────

  describe "effective_phase_assignee/3" do
    @a "01900000-0000-7000-8000-0000000000a1"
    @b "01900000-0000-7000-8000-0000000000b2"
    @c "01900000-0000-7000-8000-0000000000c3"
    @u "01900000-0000-7000-8000-0000000000d4"

    defp agent(id, name, status \\ "active"),
      do: %Platform.Agents.Agent{id: id, name: name, status: status}

    defp ctx(extra \\ %{}) do
      Map.merge(
        %{
          agents_by_id: %{@a => agent(@a, "Agent A"), @b => agent(@b, "Agent B")},
          users_by_id: %{@u => %{id: @u, name: "Person U", email: "u@example.com"}}
        },
        extra
      )
    end

    defp entry(id, type \\ "agent"), do: %{"assignee_id" => id, "assignee_type" => type}

    test "only a top-level agent: execution and review follow it, planning is chosen" do
      task = %Platform.Tasks.Task{
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(@a)}
      }

      [planning, execution, review] = TaskDisplay.phase_assignee_rows(task, ctx())

      assert %{source: :phase, name: "Agent A", second_line: nil} = planning
      assert planning.aria_label == "Planning: Agent A. Change."

      assert %{source: :task, name: "Agent A", second_line: "Same as task assignee"} = execution
      assert execution.aria_label == "Implementation: Agent A, same as task assignee. Change."

      assert %{source: :task, second_line: "Same as task assignee"} = review
    end

    test "an explicit different reviewer is chosen, with no second line" do
      task = %Platform.Tasks.Task{
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(@a), "review" => entry(@b)}
      }

      row = TaskDisplay.effective_phase_assignee(task, "review", ctx())
      assert %{source: :phase, name: "Agent B", second_line: nil, reachable?: true} = row
    end

    test "an inactive agent keeps its name and gets the unreachable line instead of Same as" do
      task = %Platform.Tasks.Task{assignee_id: @c, assignee_type: "agent", phase_assignees: %{}}
      inactive = %{@c => agent(@c, "Agent C", "inactive")}

      row =
        TaskDisplay.effective_phase_assignee(
          task,
          "execution",
          ctx(%{agents_any_status: inactive})
        )

      assert %{source: :task, name: "Agent C", reachable?: false, second_line: :unreachable} = row

      assert row.aria_label ==
               "Implementation: Agent C, same as task assignee, no longer available. Change."

      chosen = %{task | phase_assignees: %{"review" => entry(@c)}}

      row =
        TaskDisplay.effective_phase_assignee(
          chosen,
          "review",
          ctx(%{agents_any_status: inactive})
        )

      assert row.aria_label == "Validation: Agent C, no longer available. Change."
    end

    test "an agent in the active map with a non-active status is unreachable" do
      task = %Platform.Tasks.Task{phase_assignees: %{"review" => entry(@c)}}
      ctx = ctx(%{agents_by_id: %{@c => agent(@c, "Agent C", "paused")}})

      assert %{reachable?: false, second_line: :unreachable} =
               TaskDisplay.effective_phase_assignee(task, "review", ctx)
    end

    test "an agent with no row at all renders as Unknown agent, unreachable" do
      task = %Platform.Tasks.Task{phase_assignees: %{"review" => entry(@c)}}

      assert %{name: "Unknown agent", reachable?: false, second_line: :unreachable} =
               TaskDisplay.effective_phase_assignee(task, "review", ctx())
    end

    test "nobody: no name, no second line, unassigned aria label" do
      row = TaskDisplay.effective_phase_assignee(%Platform.Tasks.Task{}, "review", ctx())

      assert %{source: :none, name: nil, second_line: nil} = row
      assert row.aria_label == "Validation: unassigned. Assign."
    end

    test "a person top-level assignee is shown on following rows, as a person" do
      task = %Platform.Tasks.Task{assignee_id: @u, assignee_type: "user", phase_assignees: %{}}

      assert %{kind: :user, name: "Person U", source: :task, reachable?: true} =
               TaskDisplay.effective_phase_assignee(task, "review", ctx())
    end

    test "a loaded stack fills planning with Same as stack assignee" do
      stack = %Platform.Tasks.Stack{
        metadata: %{"phase_assignees" => %{"planning" => entry(@b)}}
      }

      task = %Platform.Tasks.Task{phase_assignees: %{}, stack: stack}

      assert %{source: :stack, name: "Agent B", second_line: "Same as stack assignee"} =
               TaskDisplay.effective_phase_assignee(task, "planning", ctx())

      assert %{source: :none} = TaskDisplay.effective_phase_assignee(task, "review", ctx())
    end

    test "unlisted_phase_agent_ids/2 names only resolved agents missing from the active map" do
      task = %Platform.Tasks.Task{
        assignee_id: @c,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(@a), "review" => entry(@u, "user")}
      }

      assert TaskDisplay.unlisted_phase_agent_ids(task, ctx().agents_by_id) == [@c]
    end

    test "stored_phase_assignee_id/2 reads the stored slot only" do
      task = %Platform.Tasks.Task{assignee_id: @a, assignee_type: "agent", phase_assignees: %{}}
      assert TaskDisplay.stored_phase_assignee_id(task, "review") == nil
    end
  end
end
