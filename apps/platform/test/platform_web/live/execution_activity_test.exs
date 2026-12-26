defmodule PlatformWeb.ExecutionActivityTest do
  use PlatformWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias Platform.{Repo, Tasks, Chat}
  alias Platform.Orchestration.{ExecutionLease, RuntimeSupervision}

  setup %{conn: conn} do
    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "activity#{System.unique_integer([:positive])}@example.com",
        name: "Activity viewer",
        oidc_sub: Ecto.UUID.generate()
      })
      |> Platform.TenancyFixtures.member_of_all_orgs!()

    {:ok, project} =
      Tasks.create_project(%{name: "Activity board #{System.unique_integer([:positive])}"})

    runtime =
      Repo.insert!(%Platform.Agents.AgentRuntime{
        runtime_id: "owner-#{Ecto.UUID.generate()}",
        owner_user_id: user.id,
        display_name: "Status owner"
      })

    agent =
      Repo.insert!(%Platform.Agents.Agent{
        slug: "status-#{Ecto.UUID.generate()}",
        name: "Status owner",
        status: "active",
        runtime_id: runtime.id
      })

    task =
      Repo.insert!(%Tasks.Task{
        project_id: project.id,
        title: "Episode status",
        status: "in_progress",
        assignee_id: agent.id,
        assignee_type: "agent"
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved", version: 1})

    {:ok, stage} =
      Tasks.create_stage(%{
        plan_id: plan.id,
        position: 1,
        name: "Render clips",
        status: "running"
      })

    now = DateTime.utc_now()

    hold =
      Repo.insert!(%ExecutionLease{
        task_id: task.id,
        stage_id: stage.id,
        phase: "execution",
        runtime_id: runtime.runtime_id,
        status: "blocked",
        runtime_worker_ref: "worker",
        started_at: now,
        last_progress_at: now,
        expires_at: DateTime.add(now, 600),
        block_reason: "approve plan",
        metadata: %{"needs_human" => true, "blocked_at" => DateTime.to_iso8601(now)}
      })

    %{
      conn: init_test_session(conn, current_user_id: user.id),
      task: task,
      stage: stage,
      hold: hold,
      user: user,
      project: project
    }
  end

  test "board and header expose hold; clock updates freshness without resetting detail", c do
    {:ok, view, _} = live(c.conn, "/tasks?task_id=#{c.task.id}")
    assert has_element?(view, "[data-role=execution-status][data-state=human]")

    assert has_element?(
             view,
             "[data-role=tasks-my-row] [data-role=execution-status][data-state=human]"
           )

    # Open through the actual navigation event, independent of URL filter aliases.
    render_click(view, "select_task", %{"id" => c.task.id})
    assert has_element?(view, "[data-role=execution-header][data-state=human]")
    refute has_element?(view, "[data-role=execution-recheck]")

    # An event reads the lease again. From there on the clock alone moves it:
    # its last progress turns two minutes old, and nothing says so.
    settle(view)
    progress!(c, DateTime.add(DateTime.utc_now(), -117))
    eventually(fn -> has_element?(view, "[data-role=execution-header][data-state=running]") end)
    assert has_element?(view, ".execution-pulse")
    reads = count_reads(view.pid)

    eventually(fn -> has_element?(view, "[data-role=execution-header][data-state=unknown]") end)
    refute has_element?(view, ".execution-pulse")
    assert reads.() == []
  end

  test "execution-space chat renders same recorded hold and updates from runtime broadcast", c do
    space = space!(c, c.task)
    {:ok, view, _} = live(c.conn, "/chat/#{space.slug}")
    assert has_element?(view, "#chat-execution-activity [data-state=human]")

    Repo.update!(
      Ecto.Changeset.change(c.hold, status: "active", metadata: %{}, last_progress_at: nil)
    )

    Tasks.broadcast_board({:runtime_event, %{task_id: c.task.id}})
    eventually(fn -> has_element?(view, "#chat-execution-activity [data-state=unknown]") end)
  end

  test "forged recheck request cannot clear true human hold", c do
    {:ok, view, _} = live(c.conn, "/tasks")
    render_click(view, "select_task", %{"id" => c.task.id})
    # There is deliberately no recheck button for an untyped human hold.
    Tasks.broadcast_board({:runtime_event, %{task_id: c.task.id}})
    Process.sleep(1_100)
    render(view)
    assert RuntimeSupervision.needs_human_hold?(Repo.get!(ExecutionLease, c.hold.id))
  end

  describe "what an open page reads" do
    test "the board: nothing for the clock, nothing for a task it doesn't show", c do
      {:ok, view, _} = live(c.conn, "/tasks?task_id=#{c.task.id}")
      settle(view)
      reads = count_reads(view.pid)

      Tasks.broadcast_board({:runtime_event, %{task_id: Ecto.UUID.generate()}})
      Process.sleep(3_200)
      render(view)
      assert reads.() == []
      assert %{execution_tick: _, execution_reload: _} = timers(view)
    end

    test "an open panel: nothing while its running task counts the seconds", c do
      progress!(c, DateTime.utc_now(), false)

      # The panel looks up the task's dependencies, too.
      dep = Repo.insert!(%Tasks.Task{project_id: c.project.id, title: "Contract"})
      deps = [%{"task_id" => dep.id, "type" => "blocked_by"}]
      Repo.update!(Ecto.Changeset.change(c.task, dependencies: deps))

      {:ok, view, _} = live(c.conn, "/tasks")
      render_click(view, "select_task", %{"id" => c.task.id})
      settle(view)
      reads = count_reads(view.pid)
      before = view |> element("[data-role=execution-header]") |> render()

      Process.sleep(3_200)
      refute view |> element("[data-role=execution-header]") |> render() == before
      assert reads.() == []

      # Its title changed: the event brings the new one.
      dep = Repo.update!(Ecto.Changeset.change(dep, title: "Contract, signed"))
      Tasks.broadcast_board({:task_updated, dep})
      assert has_element?(view, "#task-dependencies", "Contract, signed")
    end

    test "an open task the filters leave off the board keeps its clock", c do
      progress!(c, DateTime.utc_now(), false)
      {:ok, other} = Tasks.create_project(%{name: "Other #{System.unique_integer([:positive])}"})
      {:ok, view, _} = live(c.conn, "/tasks?project=#{other.id}")
      render_click(view, "select_task", %{"id" => c.task.id})
      refute has_element?(view, "[data-role=tasks-board] [data-role=execution-status]")

      # The board loads again, the panel does not.
      Tasks.broadcast_board({:task_created, c.task})
      settle(view)
      reads = count_reads(view.pid)
      before = view |> element("[data-role=execution-header]") |> render()
      Process.sleep(2_200)
      refute view |> element("[data-role=execution-header]") |> render() == before
      assert reads.() == []
    end

    test "a board with nothing in progress keeps no timer", c do
      status!(c.task, "done")
      {:ok, view, _} = live(c.conn, "/tasks")
      settle(view)
      assert timers(view) == %{}
    end

    test "a running task's conversation: nothing while it counts the seconds", c do
      progress!(c, DateTime.utc_now(), false)
      {:ok, view, _} = live(c.conn, "/chat/#{space!(c, c.task).slug}")
      settle(view)
      reads = count_reads(view.pid)
      before = view |> element("#chat-execution-activity") |> render()

      Process.sleep(3_200)
      refute view |> element("#chat-execution-activity") |> render() == before
      assert reads.() == []
    end

    test "a finished task's conversation: nothing, until the reload", c do
      status!(c.task, "done")
      space = space!(c, c.task)
      {:ok, view, _} = live(c.conn, "/chat/#{space.slug}")
      settle(view)
      reads = count_reads(view.pid)

      Tasks.broadcast_board({:runtime_event, %{task_id: Ecto.UUID.generate()}})
      Process.sleep(3_200)
      render(view)
      assert reads.() == []
      assert [:execution_reload] = view |> timers() |> Map.keys()

      # The reload finds what no event told, and keeps itself going.
      status!(c.task, "in_progress")
      before = timers(view).execution_reload
      send(view.pid, {:timeout, before, :execution_reload})
      assert has_element?(view, "#chat-execution-activity [data-state=human]")
      assert reads.() != []
      refute timers(view).execution_reload == before
    end

    test "an ordinary conversation keeps no timer", c do
      space = space!(c, nil)
      {:ok, view, _} = live(c.conn, "/chat/#{space.slug}")
      settle(view)
      reads = count_reads(view.pid)
      Tasks.broadcast_board({:runtime_event, %{task_id: c.task.id}})
      Process.sleep(1_200)
      render(view)
      assert timers(view) == %{}
      assert reads.() == []
    end

    test "a burst is two reads: the first event and one after the last", c do
      space = space!(c, c.task)

      for path <- ["/tasks", "/chat/#{space.slug}"] do
        progress!(c, nil, false)
        {:ok, view, _} = live(c.conn, path)
        settle(view)
        reads = count_reads(view.pid)

        for _ <- 1..20, do: Tasks.broadcast_board({:runtime_event, %{task_id: c.task.id}})
        render(view)
        assert lease_reads(reads.()) == 1

        progress!(c, DateTime.utc_now())
        eventually(fn -> has_element?(view, "[data-state=running]") end)
        Process.sleep(1_200)
        assert lease_reads(reads.()) == 2
      end
    end
  end

  describe "a task's conversation" do
    test "hears each event once", c do
      space = space!(c, c.task)
      {:ok, view, _} = live(c.conn, "/chat/#{space.slug}")
      settle(view)
      reads = count_reads(view.pid)
      Tasks.broadcast_board({:runtime_event, %{task_id: c.task.id}})
      Process.sleep(1_300)
      render(view)
      assert lease_reads(reads.()) == 1
    end

    test "follows its task's status, and a stage that starts", c do
      status!(c.task, "planning")
      space = space!(c, c.task)
      {:ok, view, _} = live(c.conn, "/chat/#{space.slug}")
      refute has_element?(view, "#chat-execution-activity")

      Tasks.broadcast_board({:task_updated, status!(c.task, "in_progress")})
      eventually(fn -> has_element?(view, "#chat-execution-activity [data-state=human]") end)

      stage = Repo.update!(Ecto.Changeset.change(c.stage, status: "passed"))
      Tasks.broadcast_board({:stage_transitioned, stage})
      eventually(fn -> has_element?(view, "#chat-execution-activity [data-state=unknown]") end)

      Tasks.broadcast_board({:task_updated, status!(c.task, "done")})
      eventually(fn -> not has_element?(view, "#chat-execution-activity") end)
      assert [:execution_reload] = view |> timers() |> Map.keys()
    end

    test "hears the task it waits for", c do
      dep =
        Repo.insert!(%Tasks.Task{
          project_id: c.project.id,
          title: "Headline contract",
          status: "in_review"
        })

      Repo.update!(
        Ecto.Changeset.change(c.hold,
          metadata: %{
            "needs_human" => true,
            "wait_kind" => "dependency",
            "dependency_wait" => %{"dependencies" => [%{"task_id" => dep.id}]}
          }
        )
      )

      space = space!(c, c.task)
      {:ok, view, _} = live(c.conn, "/chat/#{space.slug}")
      assert has_element?(view, "#chat-execution-activity", "Waiting on: Headline contract")

      dep = Repo.update!(Ecto.Changeset.change(dep, title: "Headline agreed"))
      Tasks.broadcast_board({:task_updated, dep})

      eventually(fn ->
        has_element?(view, "#chat-execution-activity", "Waiting on: Headline agreed")
      end)
    end

    test "asks for the permission at every read", c do
      space = space!(c, c.task)
      {:ok, view, _} = live(c.conn, "/chat/#{space.slug}")
      assert has_element?(view, "#chat-execution-activity [data-state=human]")

      {:ok, _} =
        Platform.Access.Grants.deny(%{
          principal: c.user,
          permission: "tasks.read",
          resource: c.project
        })

      eventually(fn -> not has_element?(view, "#chat-execution-activity") end)
      Tasks.broadcast_board({:runtime_event, %{task_id: c.task.id}})
      Process.sleep(1_100)
      refute has_element?(view, "#chat-execution-activity")
    end

    test "another conversation leaves no timer of the last one behind", c do
      [task_space, plain] = [space!(c, c.task), space!(c, nil)]
      {:ok, view, _} = live(c.conn, "/chat/#{task_space.slug}")
      old = timers(view)
      assert map_size(old) >= 2

      render_patch(view, "/chat/#{plain.slug}")
      assert timers(view) == %{}
      for {_name, ref} <- old, do: refute(:erlang.read_timer(ref))

      # One that fired before it was cancelled.
      reads = count_reads(view.pid)
      for {name, ref} <- old, do: send(view.pid, {:timeout, ref, name})
      render(view)
      assert timers(view) == %{}
      assert reads.() == []

      # Back on the task, a late one starts no second loop beside the new timer.
      render_patch(view, "/chat/#{task_space.slug}")
      held = timers(view).execution_reload
      send(view.pid, {:timeout, old.execution_reload, :execution_reload})
      assert timers(view).execution_reload == held
    end
  end

  test "after 20 changes of conversation one presence timer runs", c do
    slugs = for _ <- 1..2, do: space!(c, nil).slug
    {:ok, view, _} = live(c.conn, "/chat/#{hd(slugs)}")

    refs =
      for slug <- slugs |> Stream.cycle() |> Stream.drop(1) |> Enum.take(20) do
        render_patch(view, "/chat/#{slug}")
        presence_timer(view)
      end

    assert length(Enum.uniq(refs)) == 20
    assert Enum.filter(refs, &:erlang.read_timer/1) == [presence_timer(view)]

    # A late one starts no second loop; the one held starts its successor.
    held = presence_timer(view)
    send(view.pid, {:timeout, hd(refs), :refresh_agent_presence})
    assert presence_timer(view) == held
    send(view.pid, {:timeout, held, :refresh_agent_presence})
    refute presence_timer(view) == held

    render_patch(view, "/chat")
    refute presence_timer(view)
  end

  test "opening a task the board holds reads its status from there", c do
    {:ok, view, _} = live(c.conn, "/tasks")
    reads = count_reads(view.pid)
    render_click(view, "select_task", %{"id" => c.task.id})
    assert has_element?(view, "[data-role=execution-header][data-state=human]")
    assert lease_reads(reads.()) == 0
  end

  defp space!(c, task) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{
        name: "Episode activity #{n}",
        slug: "activity-#{n}",
        kind: if(task, do: "execution", else: "channel"),
        org_id: c.project.org_id,
        metadata: if(task, do: %{"task_id" => task.id}, else: %{})
      })

    Chat.add_participant(space.id, %{
      participant_type: "user",
      participant_id: c.user.id,
      display_name: c.user.name,
      joined_at: DateTime.utc_now()
    })

    space
  end

  defp status!(task, status),
    do: Repo.update!(Ecto.Changeset.change(Repo.get!(Tasks.Task, task.id), status: status))

  # The lease goes active with its last progress at `at`, and says so.
  defp progress!(c, at, tell? \\ true) do
    ExecutionLease
    |> Repo.get!(c.hold.id)
    |> Ecto.Changeset.change(status: "active", metadata: %{}, last_progress_at: at)
    |> Repo.update!()

    if tell?, do: Tasks.broadcast_board({:runtime_event, %{task_id: c.task.id}})
  end

  defp private(view), do: :sys.get_state(view.pid).socket.private
  defp timers(view), do: private(view)[PlatformWeb.ExecutionActivity].timers
  defp presence_timer(view), do: private(view).agent_presence_timer

  # Past the page's own late work, and past the second in which an event waits.
  defp settle(view) do
    render_async(view, 2_000)
    Process.sleep(1_100)
    render(view)
  end

  # Every query the page's own process makes from here on.
  defp count_reads(pid) do
    id = {__MODULE__, make_ref()}
    test = self()
    ref = make_ref()

    :telemetry.attach(
      id,
      [:platform, :repo, :query],
      fn _event, _measured, meta, _config ->
        # Not the rollup link's credential, which its own cache reads every 30 s.
        if self() == pid and not String.contains?(meta.query, "vault_credentials"),
          do: send(test, {ref, meta.query})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(id) end)
    fn -> :sys.get_state(pid) && drain(ref, Process.get(ref, [])) end
  end

  defp drain(ref, seen) do
    receive do
      {^ref, query} -> drain(ref, seen ++ [query])
    after
      0 ->
        Process.put(ref, seen)
        seen
    end
  end

  defp lease_reads(queries), do: Enum.count(queries, &(&1 =~ ~s(FROM "execution_leases")))

  defp eventually(fun, tries \\ 60) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("not within six seconds")
      true -> Process.sleep(100) && eventually(fun, tries - 1)
    end
  end
end
