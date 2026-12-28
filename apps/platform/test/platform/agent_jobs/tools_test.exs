defmodule Platform.AgentJobs.ToolsTest do
  @moduledoc "The timed job tools as a runtime calls them (task 01a2a5fc stage 2)."
  use Platform.DataCase, async: false

  import Platform.AgentJobFixtures

  alias Platform.Access.RuntimeProfiles
  alias Platform.AgentJobs.{Job, Run, Runs}
  alias Platform.Agents.AgentRuntime

  alias Platform.Federation.{
    AgentJobTools,
    Jsonable,
    ReturnSchemas,
    ToolAuthorization,
    ToolSurface
  }

  alias Platform.Tenancy.OrgMembership

  setup do
    {:ok, agent_with_space!()}
  end

  # What a tool answers must be what its schema promises, as it goes out.
  defp call(ctx, tool, args) do
    with {:ok, data} = ok <- ToolSurface.execute(tool, args, tool_context(ctx)) do
      json = data |> Jsonable.encodable() |> Jason.encode!() |> Jason.decode!()
      schema = ExJsonSchema.Schema.resolve(ReturnSchemas.for_tool(tool))
      assert ExJsonSchema.Validator.validate(schema, json) == :ok
      ok
    end
  end

  defp save_args(ctx, extra \\ %{}) do
    Map.merge(
      %{
        "name" => "Nightly",
        "instructions" => "Look at the bugs.",
        "schedule" => "0 2 * * *",
        "time_zone" => "Europe/Paris",
        "space_id" => ctx.space.id,
        "check" => "Every bug has a link."
      },
      extra
    )
  end

  test "save, list, change, pause, delete through execute/3", ctx do
    assert {:ok, %{job_id: id, on: true, check: "Every bug has a link."} = saved} =
             call(ctx, "timed_job_save", save_args(ctx))

    assert saved.expects == %{"kind" => "report", "min" => 1}
    assert saved.next_due_local =~ ~r/T02:00:00\+0[12]:00$/

    assert {:ok, %{jobs: [%{job_id: ^id, runs: []}], total: 1, has_more: false}} =
             call(ctx, "timed_job_list", %{})

    assert {:ok, %{name: "Weekly", instructions: "Look at the bugs."}} =
             call(ctx, "timed_job_save", %{"job_id" => id, "name" => "Weekly"})

    assert {:ok, %{on: false, next_due_at: nil, next_due_local: nil}} =
             call(ctx, "timed_job_save", %{"job_id" => id, "on" => false})

    assert {:ok, %{on: true, schedule: "0 3 * * *", next_due_at: %DateTime{}}} =
             call(ctx, "timed_job_save", %{
               "job_id" => id,
               "schedule" => "0 3 * * *",
               "on" => true
             })

    assert {:ok, %{deleted: true}} = call(ctx, "timed_job_delete", %{"job_id" => id})
    assert {:ok, %{jobs: [], total: 0}} = call(ctx, "timed_job_list", %{})
    assert {:error, %{code: :not_found}} = call(ctx, "timed_job_delete", %{"job_id" => id})
  end

  test "a refusal names the limit, and a refused call changes nothing", ctx do
    assert {:error, %{code: :too_often, error: text, recoverable: true}} =
             call(ctx, "timed_job_save", save_args(ctx, %{"schedule" => "*/5 * * * *"}))

    assert text =~ "15 minutes"

    assert {:error, %{code: :invalid, error: text}} =
             call(ctx, "timed_job_save", Map.delete(save_args(ctx), "time_zone"))

    assert text =~ "time_zone"

    {:ok, %{job_id: id}} = call(ctx, "timed_job_save", save_args(ctx, %{"on" => false}))
    Repo.delete!(Platform.Chat.get_agent_participant(ctx.space.id, ctx.agent.id))

    # The name would be fine, turning on is not: nothing of the call is kept.
    assert {:error, %{code: :not_in_space}} =
             call(ctx, "timed_job_save", %{"job_id" => id, "name" => "New", "on" => true})

    assert %Job{name: "Nightly", status: "paused"} = Repo.get!(Job, id)
  end

  test "the agent id in the arguments is ignored", ctx do
    other = agent_with_space!()
    {:ok, %{job_id: theirs}} = call(other, "timed_job_save", save_args(other))

    forged = %{"agent_id" => other.agent.id}
    assert {:ok, %{jobs: []}} = call(ctx, "timed_job_list", forged)

    assert {:error, %{code: :not_found}} =
             call(ctx, "timed_job_delete", Map.put(forged, "job_id", theirs))

    assert {:ok, %{job_id: mine}} = call(ctx, "timed_job_save", save_args(ctx, forged))
    assert Repo.get!(Job, mine).agent_id == ctx.agent.id

    # Nor does an agent id that the runtime is not linked to count.
    context = %{tool_context(ctx) | agent_id: other.agent.id}

    assert {:ok, %{jobs: [%{job_id: ^mine}]}} =
             ToolSurface.execute("timed_job_list", %{}, context)
  end

  test "another agent can't start or finish a run", ctx do
    job = job!(ctx, %{}, DateTime.utc_now())
    {:ok, run} = Runs.claim(job.id, job.next_due_at)
    other = agent_with_space!()

    for tool <- ["timed_job_run_start", "timed_job_run_finish"],
        id <- [run.id, "nonsense", nil] do
      assert {:error, %{code: :not_found}} = call(other, tool, %{"run_id" => id})
    end
  end

  test "a run from start to finish, once", ctx do
    job = job!(ctx, %{}, DateTime.utc_now())
    now = DateTime.utc_now()
    Repo.update_all(Job, set: [next_due_at: now])
    {:ok, run} = Runs.claim(job.id, now)
    done = %{"run_id" => run.id, "outcome" => "done", "check_passed" => true}

    assert {:error, %{code: :not_started}} = call(ctx, "timed_job_run_finish", done)

    assert {:ok, %{instructions: "Write the report.", check: check, finish_by: %DateTime{}}} =
             call(ctx, "timed_job_run_start", %{"run_id" => run.id})

    assert check == "The report names a source."

    assert {:error, %{code: :already_started}} =
             call(ctx, "timed_job_run_start", %{"run_id" => run.id})

    # Wrong in form: refused, and the run goes on.
    for bad <- [
          %{"outcome" => "great"},
          %{"check_passed" => "yes"},
          %{"artifacts" => [%{"kind" => "link", "id" => "x"}]},
          %{"summary" => String.duplicate("x", 4_001)}
        ] do
      assert {:error, %{code: :invalid, recoverable: true}} =
               call(ctx, "timed_job_run_finish", Map.merge(done, bad))
    end

    finish = Map.merge(done, %{"summary" => "All good.", "check_notes" => "Read it."})
    assert {:ok, %{status: "passed"}} = call(ctx, "timed_job_run_finish", finish)
    assert {:error, %{code: :ended}} = call(ctx, "timed_job_run_finish", finish)
    assert %Run{status: "passed", summary: "All good."} = Repo.reload!(run)

    assert {:ok, %{jobs: [%{runs: [%{status: "passed", summary: "All good."}]}]}} =
             call(ctx, "timed_job_list", %{})
  end

  test "a finish after finish_by is refused and the run keeps its state", ctx do
    job = job!(ctx, %{}, DateTime.utc_now())
    {:ok, run} = Runs.claim(job.id, job.next_due_at)
    {:ok, _} = Runs.start(run.id, job.next_due_at)
    Repo.update_all(Run, set: [finish_by: DateTime.add(DateTime.utc_now(), -1)])

    args = %{
      "run_id" => run.id,
      "outcome" => "done",
      "summary" => "Late",
      "check_passed" => true,
      "check_notes" => "Read it."
    }

    assert {:error, %{code: :too_late, recoverable: false}} =
             call(ctx, "timed_job_run_finish", args)

    assert %Run{status: "running", summary: nil} = Repo.reload!(run)
  end

  describe "who gets the tools" do
    defp names(runtime), do: runtime |> ToolAuthorization.effective_tools() |> Enum.map(& &1.name)

    defp runtime!(owner_id, modules, restriction),
      do: Platform.RuntimeProfileFixtures.runtime!(owner_id, modules, %{}, restriction)

    test "a runtime with the default profile does", ctx do
      modules = AgentRuntime.default_tool_profile()

      runtime =
        runtime!(ctx.owner.id, modules, RuntimeProfiles.translated_permissions(modules))

      assert AgentJobTools.names() -- names(runtime) == []
    end

    test "one without the space bundle doesn't", ctx do
      runtime = runtime!(ctx.owner.id, ["memory"], :translated)
      assert Enum.filter(names(runtime), &(&1 =~ "timed_job")) == []
    end

    test "an external principal doesn't see the tools", ctx do
      Repo.update_all(from(m in OrgMembership, where: m.user_id == ^ctx.owner.id),
        set: [external: true]
      )

      runtime = runtime!(ctx.owner.id, AgentRuntime.default_tool_profile(), :translated)
      visible = names(runtime)
      assert "space_list" in visible
      assert Enum.filter(visible, &(&1 =~ "timed_job")) == []
    end
  end

  test "timed_job_save says when to use it, word for word" do
    tool = Enum.find(AgentJobTools.definitions(), &(&1.name == "timed_job_save"))

    assert tool.description =~
             "Use this for any work on a schedule. Don't use crontab, a sleep loop or a session timer: " <>
               "they are lost when the agent or its computer restarts, and nobody is told."
  end

  test "the skill names only tools that exist, and warns about both traps" do
    body = Platform.AgentJobs.Skill.body()
    known = MapSet.new(ToolSurface.tool_definitions(), & &1.name)

    named =
      Regex.scan(~r/`((?:timed_job|attachment|space|task)_[a-z_]+)`/, body,
        capture: :all_but_first
      )

    assert named != []
    for [name] <- named, name != "space_id", do: assert(name in known, name)

    assert Enum.all?(AgentJobTools.names() -- ["timed_job_delete"], &(body =~ &1))
    assert body =~ "`crontab` is for housekeeping of the computer only"
    assert body =~ "lost at an update"
    assert body =~ "`codex exec` or `claude -p` can end\nwith exit code 0 without having worked"
    assert %{} = Platform.Skills.get_skill_by_slug("working-on-a-schedule")
  end
end
