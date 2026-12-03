defmodule Platform.Tasks.ResolvePhaseAssigneeTest do
  @moduledoc """
  `Platform.Tasks.resolve_phase_assignee/3` is the ONE resolution of who
  owns a phase (task 01a2350b stage 2). Dispatch reads it through
  `assignee_for_phase/2`, the stack fan-out through
  `Stacks.resolve_planning_assignee/2`, and the task page through
  `TaskDisplay.effective_phase_assignee/3`.

  The router-parity block pins that `assignee_for_phase/2`'s output did not
  move by a byte when it became a projection: every task shape the router
  test (`task_router_phase_assignee_test.exs`) builds, plus the edge shapes
  the old clauses distinguished, is run through both the new projection and
  `reference_assignee_for_phase/2`, a verbatim copy of the pre-stage-2
  implementation kept here as the oracle.
  """
  use ExUnit.Case, async: true

  alias Platform.Tasks
  alias Platform.Tasks.{Stack, Stacks, Task}

  @a "01900000-0000-7000-8000-0000000000a1"
  @b "01900000-0000-7000-8000-0000000000b2"
  @c "01900000-0000-7000-8000-0000000000c3"
  @user "01900000-0000-7000-8000-0000000000d4"

  defp entry(id, type \\ "agent"), do: %{"assignee_id" => id, "assignee_type" => type}

  defp stack_with_planning(id) do
    %Stack{metadata: %{"phase_assignees" => %{"planning" => entry(id)}}}
  end

  describe "resolve_phase_assignee/3 — the four sources" do
    test ":phase — a stored slot wins over the top-level assignee" do
      task = %Task{
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{"review" => entry(@b)}
      }

      assert Tasks.resolve_phase_assignee(task, "review") ==
               %{assignee_id: @b, assignee_type: "agent", source: :phase}
    end

    test ":phase — a slot without a type defaults to agent" do
      task = %Task{phase_assignees: %{"execution" => %{"assignee_id" => @b}}}

      assert Tasks.resolve_phase_assignee(task, "execution") ==
               %{assignee_id: @b, assignee_type: "agent", source: :phase}
    end

    test ":task — an absent slot follows the top-level assignee" do
      task = %Task{
        assignee_id: @a,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(@a)}
      }

      assert Tasks.resolve_phase_assignee(task, "execution") ==
               %{assignee_id: @a, assignee_type: "agent", source: :task}
    end

    test ":task — a cleared %{} slot follows the top-level assignee" do
      task = %Task{assignee_id: @a, assignee_type: "agent", phase_assignees: %{"review" => %{}}}

      assert Tasks.resolve_phase_assignee(task, "review").source == :task
    end

    test ":task — a person top-level assignee is returned for a following phase" do
      task = %Task{assignee_id: @user, assignee_type: "user", phase_assignees: %{}}

      assert Tasks.resolve_phase_assignee(task, "review") ==
               %{assignee_id: @user, assignee_type: "user", source: :task}
    end

    test ":stack — consulted for planning only, and only when a stack is given" do
      task = %Task{phase_assignees: %{}}
      stack = stack_with_planning(@c)

      assert Tasks.resolve_phase_assignee(task, "planning", stack: stack) ==
               %{assignee_id: @c, assignee_type: "agent", source: :stack}

      assert Tasks.resolve_phase_assignee(task, "planning").source == :none

      for phase <- ~w(execution review) do
        stack = %Stack{metadata: %{"phase_assignees" => %{phase => entry(@c)}}}
        assert Tasks.resolve_phase_assignee(task, phase, stack: stack).source == :none
      end
    end

    test ":stack — the task's own top-level assignee wins over the stack" do
      task = %Task{assignee_id: @a, assignee_type: "agent", phase_assignees: %{}}

      assert Tasks.resolve_phase_assignee(task, "planning", stack: stack_with_planning(@c)) ==
               %{assignee_id: @a, assignee_type: "agent", source: :task}
    end

    test ":none — no slot, no top-level, no stack" do
      none = %{assignee_id: nil, assignee_type: nil, source: :none}

      assert Tasks.resolve_phase_assignee(%Task{phase_assignees: %{}}, "review") == none
      assert Tasks.resolve_phase_assignee(%Task{phase_assignees: nil}, "planning") == none
      assert Tasks.resolve_phase_assignee(nil, "planning") == none
      assert Tasks.resolve_phase_assignee(%Task{}, :planning) == none
    end
  end

  describe "Stacks.resolve_planning_assignee/2 is a projection of the resolver" do
    test "task, then stack, then nothing" do
      stack = stack_with_planning(@c)

      assert Stacks.resolve_planning_assignee(
               %Task{assignee_id: @a, assignee_type: "agent"},
               stack
             ) ==
               {@a, "agent"}

      assert Stacks.resolve_planning_assignee(%Task{phase_assignees: %{}}, stack) ==
               {@c, "agent"}

      assert Stacks.resolve_planning_assignee(%Task{phase_assignees: %{}}, nil) == {nil, nil}
      assert Stacks.resolve_planning_assignee(nil, stack) == {nil, nil}
    end
  end

  # ── Router parity ─────────────────────────────────────────────────────

  # Verbatim copy of `Platform.Tasks.assignee_for_phase/2` and its private
  # helpers as they stood on the stage 1 tip, before it became a projection
  # of `resolve_phase_assignee/3`. The oracle the parity test compares to.
  defp reference_assignee_for_phase(%Task{} = task, phase) when is_binary(phase) do
    case reference_per_phase_assignee(task.phase_assignees, phase) do
      {nil, nil} -> reference_top_level_assignee(task)
      pair -> pair
    end
  end

  defp reference_assignee_for_phase(_, _), do: {nil, nil}

  defp reference_per_phase_assignee(pa, phase) when is_map(pa) do
    case Map.get(pa, phase) do
      %{"assignee_id" => id, "assignee_type" => type}
      when is_binary(id) and is_binary(type) ->
        {id, type}

      %{"assignee_id" => id} when is_binary(id) ->
        {id, "agent"}

      _ ->
        {nil, nil}
    end
  end

  defp reference_per_phase_assignee(_, _), do: {nil, nil}

  defp reference_top_level_assignee(%Task{assignee_id: id, assignee_type: type})
       when is_binary(id) and is_binary(type),
       do: {id, type}

  defp reference_top_level_assignee(_), do: {nil, nil}

  # Every task shape `task_router_phase_assignee_test.exs` builds, by its
  # test name, then the edge shapes the old clauses told apart.
  defp parity_fixtures do
    [
      {"router: planning->execution goes to the EXECUTION phase agent",
       %Task{
         assignee_id: @a,
         assignee_type: "agent",
         phase_assignees: %{"planning" => entry(@a), "execution" => entry(@b)}
       }},
      {"router: reassigning the execution phase on a live router",
       %Task{
         assignee_id: @a,
         assignee_type: "agent",
         phase_assignees: %{"planning" => entry(@a), "execution" => entry(@c)}
       }},
      {"router: dispatch follows phase_assignees when the flat pointer is stale",
       %Task{
         assignee_id: @a,
         assignee_type: "agent",
         phase_assignees: %{"planning" => entry(@b), "execution" => entry(@b)}
       }},
      {"router: pre-existing rows without execution/review slots",
       %Task{
         assignee_id: @b,
         assignee_type: "agent",
         phase_assignees: %{"planning" => entry(@a)}
       }},
      {"router: a USER phase assignee suppresses the dispatch",
       %Task{
         assignee_id: @a,
         assignee_type: "agent",
         phase_assignees: %{"planning" => entry(@a), "execution" => entry(@user, "user")}
       }},
      {"router: an unresolvable AGENT runtime fails open",
       %Task{
         assignee_id: @a,
         assignee_type: "agent",
         phase_assignees: %{"planning" => entry(@a), "execution" => entry(@c)}
       }},
      {"router: foreign lease on the running stage",
       %Task{
         assignee_id: @b,
         assignee_type: "agent",
         phase_assignees: %{"planning" => entry(@a), "execution" => entry(@b)}
       }},
      {"router: one agent on planning and execution",
       %Task{
         assignee_id: @a,
         assignee_type: "agent",
         phase_assignees: %{"planning" => entry(@a), "execution" => entry(@a)}
       }},
      {"edge: empty map, no top-level", %Task{phase_assignees: %{}}},
      {"edge: nil phase_assignees, top-level person",
       %Task{assignee_id: @user, assignee_type: "user", phase_assignees: nil}},
      {"edge: top-level id without a type", %Task{assignee_id: @a, phase_assignees: %{}}},
      {"edge: cleared %{} slots",
       %Task{
         assignee_id: @a,
         assignee_type: "agent",
         phase_assignees: %{"execution" => %{}, "review" => %{}}
       }},
      {"edge: explicit nil slot",
       %Task{assignee_id: @a, assignee_type: "agent", phase_assignees: %{"review" => nil}}},
      {"edge: slot without a type",
       %Task{phase_assignees: %{"execution" => %{"assignee_id" => @b}}}},
      {"edge: slot with a nil id and a type",
       %Task{
         assignee_id: @a,
         assignee_type: "agent",
         phase_assignees: %{"execution" => %{"assignee_id" => nil, "assignee_type" => "agent"}}
       }},
      {"edge: slot with a non-binary type",
       %Task{phase_assignees: %{"execution" => %{"assignee_id" => @b, "assignee_type" => 7}}}},
      {"edge: malformed id string in a slot",
       %Task{phase_assignees: %{"execution" => entry("higgins")}}},
      {"edge: empty-string id in a slot",
       %Task{assignee_id: @a, assignee_type: "agent", phase_assignees: %{"review" => entry("")}}},
      {"edge: not a Task struct", %{phase_assignees: %{"planning" => entry(@a)}}},
      {"edge: nil task", nil}
    ]
  end

  test "router parity: assignee_for_phase/2 is byte-for-byte unchanged for every fixture" do
    phases = ~w(planning execution review) ++ ["deploying", ""]

    for {name, task} <- parity_fixtures(), phase <- phases do
      expected = reference_assignee_for_phase(task, phase)
      actual = Tasks.assignee_for_phase(task, phase)

      assert :erlang.term_to_binary(actual) == :erlang.term_to_binary(expected),
             "#{name} / #{inspect(phase)}: expected #{inspect(expected)}, got #{inspect(actual)}"
    end

    # A non-binary phase hit the old catch-all clause.
    for {name, task} <- parity_fixtures() do
      assert Tasks.assignee_for_phase(task, :planning) == {nil, nil}, name
    end
  end
end
