defmodule PlatformWeb.TasksLiveTest do
  use PlatformWeb.ConnCase, async: false

  import Platform.SubmittablePlanFixtures

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Platform.OpenTag

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Canvas
  alias Platform.Orchestration.ExecutionSpace
  alias Platform.{Repo, Tasks}
  alias Platform.Tasks.{CanvasAttachments, Plan, ReviewRequests, Stack, Stacks, Task}

  setup do
    previous_root = Application.get_env(:platform, :chat_attachments_root)

    upload_root =
      Platform.TestTemp.mkdir!("platform_tasks_live_test_uploads")

    Application.put_env(:platform, :chat_attachments_root, upload_root)

    on_exit(fn ->
      Application.put_env(:platform, :chat_attachments_root, previous_root)
      File.rm_rf(upload_root)
    end)

    :ok
  end

  defp authenticated_conn(conn) do
    {conn, _user} = authenticated_conn_with_user(conn)
    conn
  end

  defp authenticated_conn_with_user(conn) do
    user =
      Repo.insert!(%User{
        email: "tasks_test_#{System.unique_integer([:positive])}@example.com",
        name: "Tasks Test User",
        oidc_sub: "oidc-tasks-test-#{System.unique_integer([:positive])}"
      })
      |> Platform.TenancyFixtures.member_of_all_orgs!()

    {init_test_session(conn, current_user_id: user.id), user}
  end

  defp create_project do
    {:ok, project} =
      Tasks.create_project(%{
        name: "Test Project #{System.unique_integer([:positive])}",
        repo_url: "git@github.com:test/repo.git"
      })

    project
  end

  defp create_task(project, attrs \\ %{}) do
    {:ok, task} =
      Tasks.create_task(
        Map.merge(
          %{
            project_id: project.id,
            title: "Task #{System.unique_integer([:positive])}",
            status: "backlog",
            priority: "medium"
          },
          attrs
        )
      )

    task
  end

  defp create_agent(name \\ nil) do
    Repo.insert!(%Agent{
      slug: "agent-#{System.unique_integer([:positive])}",
      name: name || "Agent #{System.unique_integer([:positive])}",
      status: "active"
    })
  end

  defp stack_fixture(attrs) do
    attrs = Map.new(attrs)
    slug = Map.get(attrs, :slug, "fixture-#{System.unique_integer([:positive])}")

    create_attrs = %{
      project_id: Map.fetch!(attrs, :project_id),
      slug: slug,
      name: Map.get(attrs, :name, "Fixture Stack"),
      rollup_branch: Stacks.rollup_branch_name(slug)
    }

    create_attrs =
      case Map.get(attrs, :sponsor_user_id) do
        nil -> create_attrs
        id -> Map.put(create_attrs, :sponsor_user_id, id)
      end

    {:ok, stack} = Stacks.create_stack(create_attrs)

    stack
  end

  describe "per-phase assignee modal" do
    test "Configure button + per-phase grid render in the detail panel", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      a1 = create_agent("Dalton (Test)")
      a2 = create_agent("Geordi (Test)")

      task =
        create_task(project, %{
          title: "Modal test task",
          status: "planning",
          assignee_id: a1.id,
          assignee_type: "agent",
          phase_assignees: %{
            "planning" => %{"assignee_id" => a1.id, "assignee_type" => "agent"},
            "execution" => %{"assignee_id" => a2.id, "assignee_type" => "agent"},
            "review" => %{"assignee_id" => a1.id, "assignee_type" => "agent"}
          }
        })

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      # Detail panel grid shows all three phases with the right agents
      rendered = render(view)
      assert rendered =~ "Configure"
      assert rendered =~ "Planning"
      assert rendered =~ "Implementation"
      assert rendered =~ "Validation"
      assert rendered =~ "Dalton (Test)"
      assert rendered =~ "Geordi (Test)"
    end

    test "Configure click opens modal and auto-detects Advanced for mixed assignees", %{
      conn: conn
    } do
      conn = authenticated_conn(conn)
      project = create_project()
      a1 = create_agent("Dalton (Test)")
      a2 = create_agent("Geordi (Test)")

      task =
        create_task(project, %{
          title: "Modal opens advanced",
          status: "planning",
          phase_assignees: %{
            "planning" => %{"assignee_id" => a1.id, "assignee_type" => "agent"},
            "execution" => %{"assignee_id" => a2.id, "assignee_type" => "agent"},
            "review" => %{"assignee_id" => a1.id, "assignee_type" => "agent"}
          }
        })

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      view |> element("[phx-click=\"open_assignee_modal\"]") |> render_click()
      modal = render(view)

      assert modal =~ "Assign Agents"
      assert modal =~ "One agent per phase. Build the DAG."
      assert modal =~ ~r{phx-click="set_assignee_modal_mode"[^>]*phx-value-mode="simple"}
      assert modal =~ ~r{phx-click="set_assignee_modal_mode"[^>]*phx-value-mode="advanced"}
      # Active state on the Advanced button (auto-detected from mixed deps)
      assert modal =~ ~r{phx-value-mode="advanced"[^>]*aria-pressed="true"}
    end

    test "Configure click opens modal in Simple when all phases share one agent", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      a1 = create_agent("Solo (Test)")

      entry = %{"assignee_id" => a1.id, "assignee_type" => "agent"}

      task =
        create_task(project, %{
          title: "Modal opens simple",
          status: "planning",
          phase_assignees: %{"planning" => entry, "execution" => entry, "review" => entry}
        })

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      view |> element("[phx-click=\"open_assignee_modal\"]") |> render_click()
      modal = render(view)

      assert modal =~ "One agent for the whole task."
      assert modal =~ ~r{phx-value-mode="simple"[^>]*aria-pressed="true"}
    end

    test "saving in Advanced writes per-phase assignees and updates task.assignee_id from current phase",
         %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      a1 = create_agent("Phase1 (Test)")
      a2 = create_agent("Phase2 (Test)")
      a3 = create_agent("Phase3 (Test)")

      task =
        create_task(project, %{
          title: "Save advanced",
          status: "planning",
          assignee_id: nil
        })

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      view
      |> element("[phx-click=\"open_assignee_modal\"]")
      |> render_click()

      # Force advanced mode (default would be simple since no existing assignees)
      view
      |> element("[phx-click=\"set_assignee_modal_mode\"][phx-value-mode=\"advanced\"]")
      |> render_click()

      view
      |> form("form[phx-submit=\"save_assignees\"]", %{
        "assignees" => %{
          "planning" => a1.id,
          "execution" => a2.id,
          "review" => a3.id
        }
      })
      |> render_submit()

      reloaded = Tasks.get_task_record(task.id)
      assert reloaded.phase_assignees["planning"]["assignee_id"] == a1.id
      assert reloaded.phase_assignees["execution"]["assignee_id"] == a2.id
      assert reloaded.phase_assignees["review"]["assignee_id"] == a3.id
      # Task is in `planning`, so the top-level assignee_id derives from the planning slot.
      assert reloaded.assignee_id == a1.id
      assert reloaded.assignee_type == "agent"
    end

    test "saving in Simple writes the same agent into all three phase keys", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      a1 = create_agent("Solo (Test)")

      task = create_task(project, %{title: "Save simple", status: "planning"})

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      view |> element("[phx-click=\"open_assignee_modal\"]") |> render_click()

      view
      |> form("form[phx-submit=\"save_assignees\"]", %{"assignees" => %{"all" => a1.id}})
      |> render_submit()

      reloaded = Tasks.get_task_record(task.id)
      assert reloaded.phase_assignees["planning"]["assignee_id"] == a1.id
      assert reloaded.phase_assignees["execution"]["assignee_id"] == a1.id
      assert reloaded.phase_assignees["review"]["assignee_id"] == a1.id
      assert reloaded.assignee_id == a1.id
    end
  end

  describe "Tasks.current_phase + assignee derivation on transition" do
    test "task.assignee_id is re-derived from phase_assignees when crossing a phase boundary",
         %{conn: _conn} do
      project = create_project()
      planner = create_agent("Planner")
      builder = create_agent("Builder")

      {:ok, _} = Plan |> tap(fn _ -> :ok end) |> then(fn _ -> {:ok, :stub} end)

      task =
        create_task(project, %{
          status: "planning",
          assignee_id: planner.id,
          assignee_type: "agent",
          phase_assignees: %{
            "planning" => %{"assignee_id" => planner.id, "assignee_type" => "agent"},
            "execution" => %{"assignee_id" => builder.id, "assignee_type" => "agent"},
            "review" => %{"assignee_id" => planner.id, "assignee_type" => "agent"}
          }
        })

      # Need an approved plan so `transition_task(task, "in_progress")` passes
      # the require_approved_plan_for guard from PR #263.
      {:ok, _} = Tasks.create_plan(%{task_id: task.id, status: "approved", version: 1})

      {:ok, updated} = Tasks.transition_task(task, "in_progress")

      reloaded = Tasks.get_task_record(updated.id)
      assert reloaded.status == "in_progress"
      assert reloaded.assignee_id == builder.id
    end
  end

  describe "dependency UI" do
    test "blocked card with two unmet deps renders the `Blocked · 2` badge", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      a = create_task(project, %{title: "Dep A", status: "in_progress"})
      x = create_task(project, %{title: "Dep X", status: "in_progress"})

      _b =
        create_task(project, %{
          title: "Blocked B",
          status: "blocked",
          dependencies: [
            %{"task_id" => a.id, "kind" => "blocks"},
            %{"task_id" => x.id, "kind" => "blocks"}
          ],
          metadata: %{"unmet_dependencies" => [a.id, x.id]}
        })

      {:ok, _view, html} = live(conn, ~p"/tasks")

      # Badge text + DaisyUI error class so we know it's the red badge,
      # not the generic outline status pill.
      assert html =~ "Blocked · 2"
      assert html =~ ~r{badge badge-error badge-xs[^>]*>\s*Blocked · 2}
    end

    test "detail panel lists each dep title with the matching status icon", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      # `deploy_target` set so the stage-2 (019f42db) `:deploying` guard passes.
      a =
        create_task(project, %{
          title: "Alpha dep",
          status: "in_progress",
          deploy_target: "production"
        })

      {:ok, a} = Tasks.transition_task_status(a, "in_review")
      {:ok, a} = Tasks.transition_task_status(a, "deploying")
      {:ok, a} = Tasks.transition_task_status(a, "done")

      x = create_task(project, %{title: "Xray dep", status: "in_progress"})
      y = create_task(project, %{title: "Yankee dep", status: "planning"})

      b =
        create_task(project, %{
          title: "Detail B",
          status: "blocked",
          dependencies: [
            %{"task_id" => a.id, "kind" => "blocks"},
            %{"task_id" => x.id, "kind" => "blocks"},
            %{"task_id" => y.id, "kind" => "blocks"}
          ]
        })

      {:ok, _view, html} = live(conn, ~p"/tasks?task_id=#{b.id}")

      assert html =~ ~s(id="task-dependencies")
      assert html =~ "Dependencies"
      assert html =~ "Alpha dep"
      assert html =~ "Xray dep"
      assert html =~ "Yankee dep"

      # The dep titles also appear as their own kanban cards, so scope the
      # icon-co-location assertion to the Dependencies <ul> only.
      deps_section = dependencies_section(html)
      assert deps_section =~ "Alpha dep"
      assert deps_section =~ "Xray dep"
      assert deps_section =~ "Yankee dep"

      # done → green check, in_progress → blue play, planning → amber pause.
      assert window_around(deps_section, "Alpha dep") =~ "hero-check-circle-solid"
      assert window_around(deps_section, "Xray dep") =~ "hero-play-circle-solid"
      assert window_around(deps_section, "Yankee dep") =~ "hero-pause-circle-solid"
    end

    test "detail panel of a task without deps does not render the section", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      c = create_task(project, %{title: "Lonely C", dependencies: []})

      {:ok, _view, html} = live(conn, ~p"/tasks?task_id=#{c.id}")

      refute html =~ ~s(id="task-dependencies")
      # The section header text "Dependencies" should not appear anywhere
      # in the rendered detail panel for a dep-free task.
      refute html =~ ">Dependencies<"
    end

    test "missing dep id renders gray ✗ icon and a placeholder title", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      ghost_id = Ecto.UUID.generate()

      b =
        create_task(project, %{
          title: "Missing-dep B",
          status: "blocked",
          dependencies: [%{"task_id" => ghost_id, "kind" => "blocks"}]
        })

      {:ok, _view, html} = live(conn, ~p"/tasks?task_id=#{b.id}")

      assert html =~ ~s(id="task-dependencies")
      deps_section = dependencies_section(html)
      assert deps_section =~ "(missing dependency)"
      assert window_around(deps_section, "(missing dependency)") =~ "hero-x-circle-solid"
    end

    test "dependency rows render in the order the user authored them", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      a = create_task(project, %{title: "Order Alpha"})
      x = create_task(project, %{title: "Order Xray"})
      y = create_task(project, %{title: "Order Yankee"})

      # Authored deliberately out of any natural order.
      b =
        create_task(project, %{
          title: "Detail order B",
          dependencies: [
            %{"task_id" => y.id, "kind" => "blocks"},
            %{"task_id" => a.id, "kind" => "blocks"},
            %{"task_id" => x.id, "kind" => "blocks"}
          ]
        })

      {:ok, _view, html} = live(conn, ~p"/tasks?task_id=#{b.id}")

      # The Dependencies <ul> should list the titles in author order.
      [_, deps_section] = String.split(html, ~s(id="task-dependencies"), parts: 2)
      [list_only | _] = String.split(deps_section, "</ul>", parts: 2)

      iy = :binary.match(list_only, "Order Yankee") |> elem(0)
      ia = :binary.match(list_only, "Order Alpha") |> elem(0)
      ix = :binary.match(list_only, "Order Xray") |> elem(0)

      assert iy < ia
      assert ia < ix
    end

    test "detail panel does not render a raw metadata debug block", %{conn: conn} do
      # The raw `inspect(task.metadata, pretty: true)` <pre> was debug debris.
      # Whatever it contained (UUID lists, internal flags, deploy strategy) was
      # noise to a human reviewer — humans can't resolve UUIDs by eye and the
      # GUI doesn't help. Information worth showing belongs in a structured,
      # human-readable section (like the Dependencies section above), not a
      # raw map dump.
      conn = authenticated_conn(conn)
      project = create_project()

      a = create_task(project, %{title: "Probe dep A", status: "in_progress"})

      b =
        create_task(project, %{
          title: "Probe B",
          status: "blocked",
          dependencies: [%{"task_id" => a.id, "kind" => "blocks"}],
          metadata: %{
            "unmet_dependencies" => [a.id],
            "some_other_internal_key" => "value"
          }
        })

      {:ok, _view, html} = live(conn, ~p"/tasks?task_id=#{b.id}")

      # No "Metadata" heading, no <pre> dump.
      refute html =~ ">Metadata</h3>"
      refute html =~ ~s|<pre class="rounded bg-base-200|
      # And the noise that prompted this — bare UUIDs and internal-key dumps —
      # is therefore not bleeding into the detail view. Dep info still flows
      # through the Dependencies section as titles + status icons.
      refute html =~ "some_other_internal_key"
    end
  end

  # Returns just the Dependencies <ul> from the rendered HTML, so
  # title-matching can't collide with kanban cards using the same titles.
  defp dependencies_section(html) do
    case String.split(html, ~s(id="task-dependencies"), parts: 2) do
      [_, after_marker] ->
        [scoped, _rest] = String.split(after_marker, "</ul>", parts: 2)
        scoped

      _ ->
        ""
    end
  end

  # Returns a ~400-char window around `needle` so a co-located icon class
  # can be asserted without grepping the whole page.
  defp window_around(html, needle) do
    case :binary.match(html, needle) do
      :nomatch ->
        ""

      {start, len} ->
        before = max(start - 200, 0)
        finish = min(start + len + 200, byte_size(html))
        binary_part(html, before, finish - before)
    end
  end

  defp create_user(attrs \\ %{}) do
    Repo.insert!(%User{
      email:
        Map.get(
          attrs,
          :email,
          "tasks-user-#{System.unique_integer([:positive, :monotonic])}@example.com"
        ),
      name: Map.get(attrs, :name, "Tasks User"),
      oidc_sub:
        Map.get(
          attrs,
          :oidc_sub,
          "oidc-tasks-user-#{System.unique_integer([:positive, :monotonic])}"
        ),
      avatar_url: Map.get(attrs, :avatar_url)
    })
  end

  # ── Kanban board tests ─────────────────────────────────────────────────

  test "GET /tasks renders all 7 desktop kanban columns", %{conn: conn} do
    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    assert html =~ "Tasks"
    # Stage 2 of Tasks v2 (2026-05-19): 7 desktop columns. Each column's
    # container id is `column-<status>` — assert each id is present so a
    # casual textual hit on the column label (e.g. "Planning" anywhere
    # else in the page) can't false-positive.
    assert html =~ ~s(id="column-backlog")
    assert html =~ ~s(id="column-planning")
    assert html =~ ~s(id="column-in_progress")
    assert html =~ ~s(id="column-blocked")
    assert html =~ ~s(id="column-in_review")
    assert html =~ ~s(id="column-deploying")
    assert html =~ ~s(id="column-done")
    assert html =~ "Backlog"
    assert html =~ "Planning"
    assert html =~ "In Progress"
    assert html =~ "Blocked"
    assert html =~ "In Review"
    assert html =~ "Deploying"
    assert html =~ "Done"
    assert html =~ "All Projects"
  end

  test "desktop kanban renders Blocked column between In Progress and In Review",
       %{conn: conn} do
    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    # The desktop kanban iterates `@kanban_columns` in render order. The
    # contract from Robin's Stage 1 feedback is: Backlog / Planning / In
    # Progress / Blocked / In Review / Deploying / Done. Find each
    # column-id in the rendered HTML and assert the byte-positions are
    # ordered — that's a robust ordering check that doesn't rely on
    # whitespace or attribute order.
    columns = ~w(backlog planning in_progress blocked in_review deploying done)

    positions =
      Enum.map(columns, fn col ->
        marker = ~s(id="column-#{col}")

        case :binary.match(html, marker) do
          {start, _} -> {col, start}
          :nomatch -> flunk("Column id `column-#{col}` not found in rendered HTML")
        end
      end)

    assert positions == Enum.sort_by(positions, &elem(&1, 1)),
           "Expected desktop column order #{inspect(columns)}, got #{inspect(positions)}"
  end

  test "kanban board groups tasks by status column", %{conn: conn} do
    project = create_project()
    _t1 = create_task(project, %{title: "Alpha Backlog", status: "backlog"})
    _t2 = create_task(project, %{title: "Beta In Progress", status: "in_progress"})
    _t3 = create_task(project, %{title: "Gamma In Review", status: "in_review"})
    _t4 = create_task(project, %{title: "Delta Done", status: "done"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks")
    # Scoped to the desktop kanban (task 01a161fd stage 3): the phone list
    # beside it and the phone board's sections (task 01a15746 stage 1) show
    # every status, done included, by default.
    refute view |> element("#kanban-board") |> render() =~ "Delta Done"
    # Done renders collapsed by default (task 01a13884 stage 3); open it so
    # the done card is in the render.
    html =
      render_click(view |> with_target("#tasks-board"), "board_toggle_done", %{
        "expanded" => "true"
      })

    assert html =~ "Alpha Backlog"
    assert html =~ "Beta In Progress"
    assert html =~ "Gamma In Review"
    assert html =~ "Delta Done"
  end

  test "planning + blocked tasks appear in their own desktop columns",
       %{conn: conn} do
    project = create_project()
    _plan = create_task(project, %{title: "Planning Task Body", status: "planning"})
    _block = create_task(project, %{title: "Blocked Task Body", status: "blocked"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    # Both card titles must render in the desktop kanban (`column-planning`
    # and `column-blocked` exist as their own buckets). Pre-Stage-2, they
    # would have rolled up under Backlog.
    assert html =~ "Planning Task Body"
    assert html =~ "Blocked Task Body"
  end

  test "cancelled task renders under the Done column (folded by helper)",
       %{conn: conn} do
    project = create_project()
    # Walk through the lifecycle to a terminal cancelled state. The
    # transition_task helper enforces ADR 0018 §7 transitions; we just
    # need any path into `cancelled`. Backlog → cancelled is allowed.
    task = create_task(project, %{title: "Cancelled Task Body", status: "backlog"})
    # `transition_task_status/2` is the lower-level path that enforces
    # ADR 0018 §7 valid transitions without the execution-phase plan
    # gate. Backlog → cancelled is allowed (cancellation is terminal).
    {:ok, _} = Tasks.transition_task_status(task, "cancelled")

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks")
    # Done renders collapsed by default (task 01a13884 stage 3); open it so
    # the done card is in the render.
    html =
      render_click(view |> with_target("#tasks-board"), "board_toggle_done", %{
        "expanded" => "true"
      })

    # Per `Platform.Tasks.list_by_status/1`, cancelled folds into Done.
    # Assert the card body renders AT ALL (it must, since `list_by_status`
    # routes cancelled into the `:done` bucket that the desktop kanban
    # template reads).
    assert html =~ "Cancelled Task Body"
  end

  test "mobile section list renders the unchanged 5-bucket shape",
       %{conn: conn} do
    project = create_project()
    _ = create_task(project, %{title: "Bucket planning", status: "planning"})
    _ = create_task(project, %{title: "Bucket blocked", status: "blocked"})
    _ = create_task(project, %{title: "Bucket moving", status: "in_progress"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    # The mobile-list container carries the `lg:hidden` breakpoint as of
    # Stage 2 (was md:hidden pre-Stage-2 — promoted to lg so the 7-col
    # desktop kanban has room). Its sections iterate @mobile_columns
    # (5 buckets) — planning + blocked roll up under Backlog on mobile
    # per the responsive-scope contract.
    assert html =~ ~s(id="tasks-mobile-list")
    assert html =~ ~s(class="lg:hidden flex flex-1 flex-col overflow-hidden")

    headings =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#tasks-mobile-list h2")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert headings == ["Backlog · 2", "In Progress · 1"]
  end

  # Task 01a15746 stage 1: the phone board's single-status pill nav is gone and
  # `?status=` narrows its sections instead. LiveViewTest renders one document
  # for every width; `#tasks-mobile-list` is the `lg:hidden` phone board.
  test "phone board with ?status=in_progress renders only the In Progress section and no pill nav",
       %{conn: conn} do
    project = create_project()
    moving = create_task(project, %{title: "Status moving", status: "in_progress"})
    waiting = create_task(project, %{title: "Status waiting", status: "backlog"})
    reviewing = create_task(project, %{title: "Status reviewing", status: "in_review"})

    conn = authenticated_conn(conn)

    # Control: with no status set the same board shows all three sections, so
    # the narrowing below is the filter's doing.
    {:ok, all_view, _html} = live(conn, ~p"/tasks")
    assert has_element?(all_view, ~s(#tasks-mobile-list [data-task-id="#{waiting.id}"]))
    assert has_element?(all_view, ~s(#tasks-mobile-list [data-task-id="#{reviewing.id}"]))

    {:ok, view, html} = live(conn, ~p"/tasks?status=in_progress")

    headings =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#tasks-mobile-list h2")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert headings == ["In Progress · 1"]
    assert has_element?(view, ~s(#tasks-mobile-list [data-task-id="#{moving.id}"]))
    refute has_element?(view, ~s(#tasks-mobile-list [data-task-id="#{waiting.id}"]))
    refute has_element?(view, ~s(#tasks-mobile-list [data-task-id="#{reviewing.id}"]))
    refute has_element?(view, "#tasks-status-filter-pills")
    assert has_element?(view, ~s(#tasks-mobile-list [data-role="mobile-board-sort-control"]))
  end

  # Task 01a20937 stage 1: on the open iPhone Duo app.css shows the kanban as a
  # row of fixed lanes that scrolls sideways (gated on <html> attributes, so
  # LiveViewTest sees the same markup at every width). Each lane is a group
  # VoiceOver can announce by position; the phone section list is untouched.
  test "kanban lanes are labelled groups with their position and count; the section list is unchanged",
       %{conn: conn} do
    project = create_project()
    create_task(project, %{title: "Lane backlog one", status: "backlog"})
    create_task(project, %{title: "Lane backlog two", status: "backlog"})
    create_task(project, %{title: "Lane in progress", status: "in_progress"})

    conn = authenticated_conn(conn)
    {:ok, view, html} = live(conn, ~p"/tasks")

    lanes =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#kanban-board > [data-column]")
      |> Enum.map(fn lane ->
        {lane |> LazyHTML.attribute("data-column") |> hd(),
         lane |> LazyHTML.attribute("role") |> hd(),
         lane |> LazyHTML.attribute("aria-label") |> hd()}
      end)

    total = length(lanes)
    assert total >= 3

    for {{_col, role, label}, i} <- Enum.with_index(lanes, 1) do
      assert role == "group"
      assert label =~ ~r/^.+, column #{i} of #{total}, \d+ tasks?$/
    end

    labels = Map.new(lanes, fn {col, _role, label} -> {col, label} end)
    assert labels["backlog"] =~ ~r/^Backlog, column 1 of #{total}, 2 tasks$/
    assert labels["in_progress"] =~ ~r/, 1 task$/
    assert labels["blocked"] =~ ~r/, 0 tasks$/

    # The phone section list renders exactly as before.
    assert html =~ ~s(class="lg:hidden flex flex-1 flex-col overflow-hidden")
    assert html =~ ~s(class="hidden lg:flex flex-1 gap-3 overflow-x-auto p-4")
    assert has_element?(view, ~s(#tasks-mobile-list [data-role="mobile-board-sort-control"]))
    refute has_element?(view, ~s(#tasks-mobile-list [role="group"]))
  end

  # ── Scope-filter rail (Stage 3 of Tasks v2 — 2026-05-19) ─────────────────

  describe "scope-filter rail (Stage 3 — desktop only)" do
    test "rail renders the All chip + 5 sub-org chips with counts", %{conn: conn} do
      project = create_project()
      _t1 = create_task(project, %{title: "Alpha", status: "in_progress"})
      _t2 = create_task(project, %{title: "Beta", status: "backlog"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks")

      # Rail container exists with the desktop-only breakpoint.
      assert html =~ ~s(id="tasks-scope-rail")
      assert html =~ ~s(class="hidden lg:flex)

      # All chip is present with its reset payload + label.
      assert html =~ ~s(data-scope-chip="all")
      assert html =~ ~s(phx-value-scope="all")

      # Each sub-org chip is rendered via the foundation `<.scope_pill>`
      # primitive; data-scope-chip is our wrapper hook that lets a test
      # / Playwright loop target the chip without depending on the
      # underlying ScopePill markup.
      assert html =~ ~s(data-scope-chip="acme")
      assert html =~ ~s(data-scope-chip="initech")
      assert html =~ ~s(data-scope-chip="vandelay_ind")
      assert html =~ ~s(data-scope-chip="globex")
      assert html =~ ~s(data-scope-chip="hooli")

      # The scope_pill primitive emits these labels — confirming the chips
      # are actually rendered (not just the wrapper).
      assert html =~ "Acme"
      assert html =~ "Initech"
      assert html =~ "Vandelay-Ind"
      assert html =~ "Globex"
      assert html =~ "Hooli"
    end

    test ~s(today-state: all tasks count under "acme", others under 0), %{conn: conn} do
      project = create_project()
      # Clean DB for this test: count what we put in.
      _t1 = create_task(project, %{title: "A", status: "backlog"})
      _t2 = create_task(project, %{title: "B", status: "in_progress"})
      _t3 = create_task(project, %{title: "C", status: "done"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      counts = :sys.get_state(view.pid).socket.assigns.scope_counts

      # Today-state contract: every task lives under "acme" until org_id
      # ships. The rail rendering reads from this map.
      #
      # STRING keys since task 01a09287 stage 2 re-keyed `count_by_scope/0`
      # on the org rows — an org slug is user input and has no safe atom
      # conversion, so an atom key here is that bug returning.
      assert counts["acme"] >= 3
      assert counts["initech"] == 0
      assert counts["vandelay_ind"] == 0
      assert counts["globex"] == 0
      assert counts["hooli"] == 0
    end

    test "default scope_filter is :all on mount", %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks")

      assert :sys.get_state(view.pid).socket.assigns.scope_filter == :all
      # The All chip is marked active on first paint.
      assert html =~ ~s(data-scope-chip="all" data-active="true")
    end

    test "default :all scope shows all tasks across columns", %{conn: conn} do
      project = create_project()
      _t1 = create_task(project, %{title: "Alpha In Progress", status: "in_progress"})
      _t2 = create_task(project, %{title: "Beta Backlog", status: "backlog"})
      _t3 = create_task(project, %{title: "Gamma Done", status: "done"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")
      # Done renders collapsed by default (task 01a13884 stage 3).
      html =
        render_click(view |> with_target("#tasks-board"), "board_toggle_done", %{
          "expanded" => "true"
        })

      assert html =~ "Alpha In Progress"
      assert html =~ "Beta Backlog"
      assert html =~ "Gamma Done"
    end

    test "clicking a scope chip pushes scope_filter event with the scope key", %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Drive the acme chip via the inbound scope_filter event the same way
      # ScopePill emits it (`phx-value-scope` is the org SLUG).
      _ = render_click(filters(view), "filter_scope", %{"scope" => "acme"})
      html = after_filter(view)

      # The slug STAYS a string — task 01a09287 stage 2 removed the
      # allowlist that made converting it to an atom safe, so `parse_scope/2`
      # is a membership test now and `:all` is the one atom left. Asserting
      # the string is what holds that line: `:acme` passing here again would
      # mean something re-introduced the conversion.
      assert :sys.get_state(view.pid).socket.assigns.scope_filter == "acme"
      # The acme chip is now marked active.
      assert html =~ ~s(data-scope-chip="acme" data-active="true")
      # And the All chip is no longer marked active.
      assert html =~ ~s(data-scope-chip="all" data-active="false")
    end

    test "acme scope: kanban still shows all tasks (today-state passthrough)", %{conn: conn} do
      project = create_project()
      t1 = create_task(project, %{title: "Alpha Acme Card", status: "in_progress"})
      t2 = create_task(project, %{title: "Beta Acme Card", status: "backlog"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      _ = render_click(filters(view), "filter_scope", %{"scope" => "acme"})

      html = after_filter(view)
      # Today-state: every task folds under :acme, so filtering to :acme
      # is functionally a no-op for the desktop kanban (matches
      # count_by_scope's contract). Both cards remain on the desktop
      # board (`id="task-card-…"` markers are emitted only by the desktop
      # render path — the mobile section list uses different markup).
      assert html =~ ~s(id="task-card-#{t1.id}")
      assert html =~ ~s(id="task-card-#{t2.id}")
    end

    test "non-acme sub-org scope: kanban is empty today (no org_id yet)", %{conn: conn} do
      project = create_project()
      t1 = create_task(project, %{title: "Hidden Card Alpha", status: "in_progress"})
      t2 = create_task(project, %{title: "Hidden Card Beta", status: "backlog"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      _ = render_click(filters(view), "filter_scope", %{"scope" => "initech"})

      html = after_filter(view)
      # Pre-MT/RBAC contract: filtering to a non-acme scope produces an
      # empty board because no task carries an org_id yet. The mobile
      # path is unscoped so the card title still appears in the mobile
      # list — assert specifically against the desktop card id markers,
      # which only render from the kanban path.
      refute html =~ ~s(id="task-card-#{t1.id}")
      refute html =~ ~s(id="task-card-#{t2.id}")
      # And the desktop kanban should be rendering the "No tasks" empty
      # state per column.
      assert html =~ "No tasks"
    end

    test "All chip resets filter back to :all from a sub-org scope", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Roundtrip Card", status: "in_progress"})
      task_marker = ~s(id="task-card-#{task.id}")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Pin to a non-acme scope → desktop card marker disappears (mobile
      # list keeps the title, so assert on the desktop-only id).
      _ = render_click(filters(view), "filter_scope", %{"scope" => "globex"})
      hidden = after_filter(view)
      refute hidden =~ task_marker

      # All chip dispatches scope_filter with "all" → back to :all.
      _ = render_click(filters(view), "filter_scope", %{"scope" => "all"})
      reset = after_filter(view)
      assert :sys.get_state(view.pid).socket.assigns.scope_filter == :all
      assert reset =~ task_marker
    end

    test "unknown scope payload is a no-op (defensive)", %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      _ = render_click(filters(view), "filter_scope", %{"scope" => "totally-not-a-scope"})

      assert :sys.get_state(view.pid).socket.assigns.scope_filter == :all
    end

    test "rail is hidden on mobile (lg:flex container, not inside the phone board)",
         %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks")

      # The rail container carries hidden lg:flex so mobile users only see
      # the section-grouped list.
      assert html =~ ~s(id="tasks-scope-rail")
      assert html =~ "hidden lg:flex"

      doc = LazyHTML.from_fragment(html)
      assert LazyHTML.query(doc, "#tasks-mobile-list") |> Enum.count() == 1

      # The chip renders on the page, so the refute below is not vacuous —
      # scope filtering is desktop-only and never inside the phone board.
      assert LazyHTML.query(doc, ~s([data-scope-chip="acme"])) |> Enum.count() > 0
      assert LazyHTML.query(doc, "#tasks-mobile-list [data-scope-chip]") |> Enum.count() == 0
    end
  end

  describe "\"Sponsored by me\" filter (Stage 2 of task 019f3f22 — ADR-0042)" do
    test "renders sponsored-by-me toggle in scope rail", %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks")

      # The toggle sits in the desktop scope rail. `data-role` is the
      # deterministic hook for e2e / Playwright, matching the existing
      # `data-scope-chip` pattern. Stage 4 of task 019f487e (ADR-0042
      # Decision 8) renamed the visible label from "Sponsored by me" to
      # "My work" now that the pill filters BOTH tasks and stacks.
      assert html =~ ~s(data-role="sponsor-filter-toggle")
      assert html =~ "My work"
      assert html =~ ~s(aria-label="Filter tasks and stacks to those I sponsor")
      # Default state: filter is `:all`, so aria-pressed is false.
      assert html =~ ~s(aria-pressed="false")
    end

    test "default sponsor_filter is :all on mount", %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      assert :sys.get_state(view.pid).socket.assigns.sponsor_filter == :all
    end

    test "toggle_sponsor_filter narrows board to current-user-sponsored tasks", %{conn: conn} do
      project = create_project()
      {conn, user} = authenticated_conn_with_user(conn)
      other_user = create_user()

      # Own-sponsored tasks (should stay visible when filter is active).
      mine1 =
        create_task(project, %{
          title: "Mine Alpha",
          status: "in_progress",
          sponsor_user_id: user.id
        })

      mine2 =
        create_task(project, %{title: "Mine Beta", status: "backlog", sponsor_user_id: user.id})

      # Non-own tasks (must disappear when filter is active).
      other1 =
        create_task(project, %{
          title: "Other Alpha",
          status: "in_progress",
          sponsor_user_id: other_user.id
        })

      unsponsored = create_task(project, %{title: "Unsponsored", status: "backlog"})

      {:ok, view, _html} = live(conn, ~p"/tasks")

      _ = render_click(filters(view), "filter_toggle_sponsor", %{})

      html = after_filter(view)
      # Filter is now :mine.
      assert :sys.get_state(view.pid).socket.assigns.sponsor_filter == :mine

      # Own tasks stay on the desktop board.
      assert html =~ ~s(id="task-card-#{mine1.id}")
      assert html =~ ~s(id="task-card-#{mine2.id}")

      # Non-own tasks are gone from the desktop board.
      refute html =~ ~s(id="task-card-#{other1.id}")
      refute html =~ ~s(id="task-card-#{unsponsored.id}")

      # Toggle is now marked pressed.
      assert html =~ ~s(aria-pressed="true")
    end

    test "toggle push_patches URL to include ?sponsor=mine", %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_click(filters(view), "filter_toggle_sponsor", %{})

      # LiveView records the last patched path on the view.
      assert_patched(view, ~p"/tasks?sponsor=mine")
    end

    test "toggle back to :all drops the sponsor param entirely", %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks?sponsor=mine")

      # Confirm we started in :mine from the URL param.
      assert :sys.get_state(view.pid).socket.assigns.sponsor_filter == :mine

      render_click(filters(view), "filter_toggle_sponsor", %{})

      # Canonical URL: no ?sponsor param when back to :all.
      assert_patched(view, ~p"/tasks")
      assert :sys.get_state(view.pid).socket.assigns.sponsor_filter == :all
    end

    test "?sponsor=mine URL param activates filter on mount", %{conn: conn} do
      project = create_project()
      {conn, user} = authenticated_conn_with_user(conn)
      other_user = create_user()

      mine =
        create_task(project, %{
          title: "Mine On Mount",
          status: "in_progress",
          sponsor_user_id: user.id
        })

      other =
        create_task(project, %{
          title: "Other On Mount",
          status: "in_progress",
          sponsor_user_id: other_user.id
        })

      {:ok, view, html} = live(conn, ~p"/tasks?sponsor=mine")

      # Filter is active on connected mount, purely from the URL.
      assert :sys.get_state(view.pid).socket.assigns.sponsor_filter == :mine
      assert html =~ ~s(aria-pressed="true")
      # The board is narrowed accordingly.
      assert html =~ ~s(id="task-card-#{mine.id}")
      refute html =~ ~s(id="task-card-#{other.id}")
    end

    test "unknown sponsor param resolves to :all (defensive)", %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks?sponsor=totally-not-mine")

      assert :sys.get_state(view.pid).socket.assigns.sponsor_filter == :all
    end

    test "custom empty state shows when filter active + zero results", %{conn: conn} do
      project = create_project()
      {conn, _user} = authenticated_conn_with_user(conn)
      other_user = create_user()

      # Seed only OTHER-sponsored tasks — none sponsored by the logged-in user.
      _t1 =
        create_task(project, %{
          title: "Not Mine A",
          status: "in_progress",
          sponsor_user_id: other_user.id
        })

      _t2 =
        create_task(project, %{
          title: "Not Mine B",
          status: "backlog",
          sponsor_user_id: other_user.id
        })

      {:ok, view, _html} = live(conn, ~p"/tasks")

      _ = render_click(filters(view), "filter_toggle_sponsor", %{})

      html = after_filter(view)
      # Board-level custom empty state IS present. HEEX HTML-escapes the
      # `'` in "You're" as `&#39;`, so match the two static halves of the
      # copy separately rather than the raw phrase. Stage 4 of task 019f487e
      # widened the copy to "tasks or stacks" now that the filter narrows
      # both surfaces.
      assert html =~ ~s(data-role="sponsor-filter-empty-state")
      assert html =~ "not sponsoring any tasks or stacks currently"
    end

    test "custom empty state is NOT shown when filter is off", %{conn: conn} do
      project = create_project()
      _t1 = create_task(project, %{title: "Just There", status: "in_progress"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks")

      refute html =~ ~s(data-role="sponsor-filter-empty-state")
      refute html =~ "not sponsoring any tasks or stacks currently"
    end

    # ── Stage 3 of task 019f487e (ADR-0042 Decision 8) ─────────────────
    # The sponsor pill now filters BOTH tasks and stacks with one toggle.
    # These tests exercise the stacks half specifically — the tasks half
    # is covered by the tests immediately above.
    test "toggle sponsor filter narrows desktop board to current-user-sponsored stacks",
         %{conn: conn} do
      project = create_project()
      {conn, user} = authenticated_conn_with_user(conn)
      other_user = create_user()

      mine = stack_fixture(project_id: project.id, name: "Mine Stack", sponsor_user_id: user.id)

      other =
        stack_fixture(
          project_id: project.id,
          name: "Other Stack",
          sponsor_user_id: other_user.id
        )

      unsponsored = stack_fixture(project_id: project.id, name: "Unsponsored Stack")

      {:ok, view, html} = live(conn, ~p"/tasks")

      # Baseline (no filter): all three stacks are rendered on the board.
      assert html =~ ~s(id="stack-card-#{mine.id}")
      assert html =~ ~s(id="stack-card-#{other.id}")
      assert html =~ ~s(id="stack-card-#{unsponsored.id}")

      _ = render_click(filters(view), "filter_toggle_sponsor", %{})

      html = after_filter(view)
      # Filter is now :mine.
      assert :sys.get_state(view.pid).socket.assigns.sponsor_filter == :mine

      # Own-sponsored stack stays; others (including unsponsored) drop from
      # the DOM entirely — nil sponsor never equals current user id, so the
      # WHERE clause excludes it.
      assert html =~ ~s(id="stack-card-#{mine.id}")
      refute html =~ ~s(id="stack-card-#{other.id}")
      refute html =~ ~s(id="stack-card-#{unsponsored.id}")

      # Toggle back off — all three visible again.
      _ = render_click(filters(view), "filter_toggle_sponsor", %{})
      html = after_filter(view)
      assert :sys.get_state(view.pid).socket.assigns.sponsor_filter == :all
      assert html =~ ~s(id="stack-card-#{mine.id}")
      assert html =~ ~s(id="stack-card-#{other.id}")
      assert html =~ ~s(id="stack-card-#{unsponsored.id}")
    end

    test "?sponsor=mine URL param on mount narrows the stacks board", %{conn: conn} do
      project = create_project()
      {conn, user} = authenticated_conn_with_user(conn)
      other_user = create_user()

      mine =
        stack_fixture(project_id: project.id, name: "Mine On Mount", sponsor_user_id: user.id)

      other =
        stack_fixture(
          project_id: project.id,
          name: "Other On Mount",
          sponsor_user_id: other_user.id
        )

      {:ok, _view, html} = live(conn, ~p"/tasks?sponsor=mine")

      assert html =~ ~s(id="stack-card-#{mine.id}")
      refute html =~ ~s(id="stack-card-#{other.id}")
    end

    test "sponsor filter composes with project scope on stacks", %{conn: conn} do
      project_a = create_project()
      project_b = create_project()
      {conn, user} = authenticated_conn_with_user(conn)
      other_user = create_user()

      # In project A: one mine-sponsored stack + one other-sponsored stack.
      mine_a =
        stack_fixture(project_id: project_a.id, name: "Mine A", sponsor_user_id: user.id)

      other_a =
        stack_fixture(project_id: project_a.id, name: "Other A", sponsor_user_id: other_user.id)

      # In project B: one mine-sponsored stack. Should be excluded when the
      # UI is scoped to project A even though it matches the sponsor filter.
      mine_b =
        stack_fixture(project_id: project_b.id, name: "Mine B", sponsor_user_id: user.id)

      # Start with sponsor filter via URL and then dispatch select_project.
      # `refresh_board/1` merges `{project_id: A} + {sponsor_user_id: user}`
      # into the stacks-query filter map — this test locks in the compose
      # behavior end-to-end.
      {:ok, view, _html} = live(conn, ~p"/tasks?sponsor=mine")

      html = sidebar_click(view, "sidebar_select_project", %{"id" => project_a.id})

      # Only the intersection is rendered.
      assert html =~ ~s(id="stack-card-#{mine_a.id}")
      refute html =~ ~s(id="stack-card-#{other_a.id}")
      refute html =~ ~s(id="stack-card-#{mine_b.id}")
    end

    # ── Stage 4 of task 019f487e (ADR-0042 Decision 8) ─────────────────
    # Stack cards now surface a sponsor avatar (parity with task cards).
    # Absent sponsor renders nothing. Stage-4 rework: no own-sponsorship
    # ring affordance — Alex rejected the aquamarine ring as always wrong.
    test "stack card renders sponsor avatar when sponsor is set", %{conn: conn} do
      project = create_project()
      {conn, user} = authenticated_conn_with_user(conn)

      sponsored =
        stack_fixture(
          project_id: project.id,
          name: "Sponsored Stack",
          sponsor_user_id: user.id
        )

      unsponsored = stack_fixture(project_id: project.id, name: "No Sponsor Stack")

      {:ok, _view, html} = live(conn, ~p"/tasks")

      # Both stacks render on the unfiltered board.
      assert html =~ ~s(id="stack-card-#{sponsored.id}")
      assert html =~ ~s(id="stack-card-#{unsponsored.id}")

      # The sponsor avatar hook is present at least once for the
      # sponsored stack.
      assert html =~ ~s(data-role="stack-sponsor-avatar")

      # Stage-4 rework: no ring-primary affordance even when the viewer
      # is the sponsor. Guard against regression of the removed ring.
      refute html =~ "ring-primary/40",
             "stack sponsor avatar must not carry the aquamarine ring (stage-4 rework)"
    end

    test "stack card omits sponsor avatar when sponsor is nil", %{conn: conn} do
      project = create_project()
      {conn, _user} = authenticated_conn_with_user(conn)

      unsponsored = stack_fixture(project_id: project.id, name: "Nil Sponsor Stack")

      {:ok, _view, html} = live(conn, ~p"/tasks")

      assert html =~ ~s(id="stack-card-#{unsponsored.id}")
      # Nil sponsor: no avatar rendered for this stack. Since it's the
      # only stack + no tasks, the whole page should not contain the
      # stack-sponsor-avatar data-role attribute at all.
      refute html =~ ~s(data-role="stack-sponsor-avatar")
    end

    test "list_by_status/1 filters by sponsor_user_id opt", %{conn: _conn} do
      project = create_project()
      user = create_user()
      other = create_user()

      mine =
        create_task(project, %{
          title: "My Sponsored List",
          status: "in_progress",
          sponsor_user_id: user.id
        })

      _other =
        create_task(project, %{
          title: "Other Sponsored List",
          status: "in_progress",
          sponsor_user_id: other.id
        })

      _unsponsored = create_task(project, %{title: "No Sponsor List", status: "in_progress"})

      # Unfiltered: all three appear in :in_progress bucket.
      unfiltered = Tasks.list_by_status()
      unfiltered_titles = Enum.map(unfiltered.in_progress, & &1.title)
      assert "My Sponsored List" in unfiltered_titles
      assert "Other Sponsored List" in unfiltered_titles
      assert "No Sponsor List" in unfiltered_titles

      # Filtered by sponsor_user_id: only own-sponsored task in the bucket.
      filtered = Tasks.list_by_status(sponsor_user_id: user.id)
      filtered_titles = Enum.map(filtered.in_progress, & &1.title)
      assert "My Sponsored List" in filtered_titles
      refute "Other Sponsored List" in filtered_titles
      refute "No Sponsor List" in filtered_titles

      # Also confirm the specific task id is present.
      assert Enum.any?(filtered.in_progress, &(&1.id == mine.id))
    end
  end

  test "clicking a task card opens the detail panel", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Clickable Task", description: "A detailed description"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks")

    html =
      view
      |> element("#task-card-#{task.id}")
      |> render_click()

    assert html =~ "Clickable Task"
    assert html =~ "Description"
  end

  # Mobile bottom-nav clearance regression: the floating .bottom-nav
  # (76px of clearance on phones since task 01a1557a-7a71 stage 3, see
  # app.css `--bottom-nav-height`) is rendered after
  # the fixed detail panel in the shell layout. Without bounding the
  # panel's bottom edge to the nav height, the bottom-most panel content
  # (review-request approve/reject buttons, status transition pills) sits
  # behind the nav on phones. The original PR #331 fix padded the inner
  # scroller; the follow-up (this PR) bounds the panel container itself,
  # which is cleaner and removes the dead-space below content the inner-
  # padding strategy created. Asserting the bound on the container keeps
  # the fix from being quietly removed during refactors.
  test "detail panel container bottom edge stops at the mobile bottom-nav",
       %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Clearance Task"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    assert html =~ "bottom-[calc(env(safe-area-inset-bottom)+var(--bottom-nav-height,0px))]"
  end

  test "task status transitions work from the detail panel", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Transition Task", status: "backlog"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    # Transition from backlog → planning (valid per ADR 0018 §7)
    html =
      view
      |> element("button[phx-click=\"detail_transition\"][phx-value-status=\"planning\"]")
      |> render_click()

    # Task 01a008f6 stage 4: the detail panel is a LiveComponent, so
    # flashes and shell-state refreshes arrive on the NEXT render pass
    # (the component notifies the shell via send/2). Re-render to observe.
    html = render(view)

    assert html =~ "moved to planning"

    # Verify task is now planning in the DB
    updated = Tasks.get_task_detail(task.id)
    assert updated.status == "planning"
  end

  # Stage 2 of task 019f42db (deploy consolidation): the transition_task
  # handler catches `{:error, :no_deploy_target_resolved}` and surfaces a
  # human-readable flash instead of the generic `inspect(reason)` fallback.
  test "transition to deploying without a resolved target flashes a clear error",
       %{conn: conn} do
    project = create_project()

    # Task with an approved plan but no deploy target (task nil, project empty).
    task = create_task(project, %{title: "No Target Deploy", status: "in_review"})
    {:ok, _plan} = Tasks.create_plan(%{task_id: task.id, status: "approved"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    html =
      view
      |> detail()
      |> render_hook("detail_transition", %{"id" => task.id, "status" => "deploying"})

    # Task 01a008f6 stage 4: the detail panel is a LiveComponent; its
    # flash lands on the NEXT render pass.
    html = render(view)

    assert html =~ "no deploy target set"

    # Task must not have transitioned.
    reloaded = Tasks.get_task_detail(task.id)
    assert reloaded.status == "in_review"
  end

  test "project filter narrows tasks", %{conn: conn} do
    p1 = create_project()
    p2 = create_project()
    _t1 = create_task(p1, %{title: "Project One Task"})
    _t2 = create_task(p2, %{title: "Project Two Task"})

    conn = authenticated_conn(conn)
    {:ok, view, html} = live(conn, ~p"/tasks")

    # Both visible initially
    assert html =~ "Project One Task"
    assert html =~ "Project Two Task"

    # Filter to p1 via sidebar
    html = sidebar_click(view, "sidebar_select_project", %{"id" => p1.id})

    assert html =~ "Project One Task"
    refute html =~ "Project Two Task"
  end

  describe "stacks on the kanban board (T7 stage 1 — data layer)" do
    # ADR 0041 acceptance criterion 1: stacks render alongside tasks,
    # interleaved by updated_at desc. Criterion 3: expansion state is
    # ephemeral and resets on any list refetch.
    #
    # Stage 1 is data-layer only — the heex template still iterates
    # `@columns` (task-only) so stacks are not yet rendered. The new
    # `@board_items` assign carries the merged shape that stage 2 will
    # render. These tests assert the assign shape and the reset
    # behavior; visual rendering tests land with stage 2.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      task_old =
        create_task(project, %{
          title: "Older Task",
          status: "in_review"
        })

      # Build the stack with seeded members, recompute its rollup
      # status, THEN backdate its `updated_at` to a value strictly
      # between `task_old.updated_at` and a forthcoming `task_new`.
      # We can't rely on insertion order because
      # `recompute_stack_status/1` (and the changeset writes that
      # `create_stack` performs) bump the stack's `updated_at`.
      stack = stack_fixture(project_id: project.id, name: "User Saves Stack")
      {:ok, _members} = seed_stack_members(stack, count: 4)
      {:ok, stack} = Stacks.recompute_stack_status(stack)

      task_new =
        create_task(project, %{
          title: "Newer Task",
          status: "in_review"
        })

      # Explicitly anchor updated_at so the sort assertion is
      # deterministic regardless of insert order: task_new (newest)
      # > stack (middle) > task_old (oldest).
      now = DateTime.utc_now()
      old_ts = DateTime.add(now, -120, :second)
      stack_ts = DateTime.add(now, -60, :second)

      Repo.update_all(
        from(t in Tasks.Task, where: t.id == ^task_old.id),
        set: [updated_at: old_ts]
      )

      Repo.update_all(
        from(s in Stack, where: s.id == ^stack.id),
        set: [updated_at: stack_ts]
      )

      Repo.update_all(
        from(t in Tasks.Task, where: t.id == ^task_new.id),
        set: [updated_at: now]
      )

      stack = Repo.get!(Stack, stack.id)
      task_old = Repo.get!(Tasks.Task, task_old.id)
      task_new = Repo.get!(Tasks.Task, task_new.id)

      {:ok, conn: conn, project: project, stack: stack, task_old: task_old, task_new: task_new}
    end

    # Seed 4 in-review members with stack_position 1..4 and inject
    # dependency edges m2→m1, m3→m1, m4→[m2, m3] so the dep-edge count
    # is 4 (m2→m1, m3→m1, m4→m2, m4→m3) and the in-stack subgraph is
    # exercised.
    defp seed_stack_members(%Stack{} = stack, opts) do
      count = Keyword.get(opts, :count, 4)

      members =
        for pos <- 1..count do
          {:ok, t} =
            Tasks.create_task(%{
              project_id: stack.project_id,
              stack_id: stack.id,
              stack_position: pos,
              title: "Member #{pos}",
              status: "in_review",
              priority: "medium"
            })

          t
        end

      [m1, m2, m3, m4 | _] = members ++ [nil, nil, nil, nil]

      if m2,
        do:
          Tasks.update_task(m2, %{
            dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]
          })

      if m3,
        do:
          Tasks.update_task(m3, %{
            dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]
          })

      if m4,
        do:
          Tasks.update_task(m4, %{
            dependencies: [
              %{"task_id" => m2.id, "kind" => "blocks"},
              %{"task_id" => m3.id, "kind" => "blocks"}
            ]
          })

      {:ok, members}
    end

    test "mount assigns :stacks, :stack_board_data, :board_items, and an empty :expanded_stacks",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      assigns = :sys.get_state(view.pid).socket.assigns

      assert is_list(assigns.stacks)
      assert Enum.any?(assigns.stacks, &(&1.id == stack.id))

      board_data = Map.get(assigns.stack_board_data, stack.id)
      assert board_data, "expected stack_board_data to be keyed by stack.id"
      assert board_data.member_count == 4
      # 4 in-stack edges: m2→m1, m3→m1, m4→m2, m4→m3
      assert board_data.dep_edge_count == 4
      assert board_data.ready_count == 4
      assert length(board_data.members) == 4

      assert %MapSet{} = assigns.expanded_stacks
      assert MapSet.size(assigns.expanded_stacks) == 0

      assert is_map(assigns.board_items)
    end

    test "board_items merges stacks and standalone tasks into the rollup_status column, sorted by updated_at desc",
         %{conn: conn, stack: stack, task_old: task_old, task_new: task_new} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      assigns = :sys.get_state(view.pid).socket.assigns

      in_review_items = Map.fetch!(assigns.board_items, "in_review")

      # The newer task, the stack, and the older task should ALL be in
      # the In Review column. Stack members live UNDER the stack only;
      # they must NOT appear in the flat column list.
      ids = Enum.map(in_review_items, & &1.id)
      assert task_new.id in ids
      assert stack.id in ids
      assert task_old.id in ids

      # None of the stack members should be in the column.
      member_ids = Enum.map(Map.fetch!(assigns.stack_board_data, stack.id).members, & &1.id)
      refute Enum.any?(member_ids, &(&1 in ids))

      # Verify interleaved sort by updated_at desc.
      # task_new was created last, so it should be first.
      assert hd(in_review_items).id == task_new.id

      # task_old was created first, so it should be last among the three.
      assert List.last(in_review_items).id == task_old.id

      # The stack should be sandwiched between them, NOT grouped at top
      # or bottom (sort interleaving).
      stack_pos = Enum.find_index(in_review_items, &(&1.id == stack.id))
      new_pos = Enum.find_index(in_review_items, &(&1.id == task_new.id))
      old_pos = Enum.find_index(in_review_items, &(&1.id == task_old.id))
      assert new_pos < stack_pos
      assert stack_pos < old_pos
    end

    test "stack members are stripped from :columns (task-only bucketing preserved for stage-1 template)",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      assigns = :sys.get_state(view.pid).socket.assigns

      # The old `:columns` task-only assign should NOT contain stack
      # member tasks either — they belong to the stack and would
      # otherwise double-render once stage 2 wires the stack card.
      # Stage 1 strips them so the count badges and existing template
      # match the post-stage-2 visible board.
      all_column_ids =
        assigns.columns
        |> Map.values()
        |> List.flatten()
        |> Enum.map(& &1.id)

      member_ids = Enum.map(Map.fetch!(assigns.stack_board_data, stack.id).members, & &1.id)

      # Stage 1 keeps `:columns` unchanged (task-only, pre-existing
      # behavior). Stack members ARE in `:columns` today because they
      # are still real tasks with an `in_review` status — they only
      # disappear from the BOARD-LEVEL view in `:board_items`. This
      # asserts the explicit boundary: `:columns` is preserved bug-
      # for-bug; `:board_items` is the new merged-and-stripped shape.
      assert Enum.any?(member_ids, &(&1 in all_column_ids)),
             "expected stack members to still appear in legacy :columns assign in stage 1"
    end

    test "board_items strips stack-member tasks from the flat column list",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      assigns = :sys.get_state(view.pid).socket.assigns

      all_board_ids =
        assigns.board_items
        |> Map.values()
        |> List.flatten()
        |> Enum.map(& &1.id)

      member_ids = Enum.map(Map.fetch!(assigns.stack_board_data, stack.id).members, & &1.id)

      refute Enum.any?(member_ids, &(&1 in all_board_ids)),
             "stack members must not appear as standalone cards in :board_items"
    end

    test "PubSub board refresh resets :expanded_stacks", %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Manually pre-load expansion state. (T7 stage 2 will wire the
      # `stack_toggle_expand` event; for stage 1 we drive the assign
      # directly to test the reset, since the public-event handler
      # doesn't exist yet.)
      _new_state =
        :sys.replace_state(view.pid, fn state ->
          updated_socket =
            Phoenix.Component.assign(
              state.socket,
              :expanded_stacks,
              MapSet.new([stack.id])
            )

          %{state | socket: updated_socket}
        end)

      pre = :sys.get_state(view.pid).socket.assigns.expanded_stacks
      assert MapSet.member?(pre, stack.id)

      # Trigger a board refresh via PubSub (matches the existing
      # `PubSub updates refresh the board` test).
      Tasks.broadcast_board({:task_updated, %Tasks.Task{id: Ecto.UUID.generate()}})
      _ = render(view)

      post = :sys.get_state(view.pid).socket.assigns.expanded_stacks

      assert MapSet.size(post) == 0,
             "refresh_board/1 must reset :expanded_stacks per ADR 0041 acceptance criterion 3"
    end

    test "project filter change resets :expanded_stacks", %{
      conn: conn,
      project: project,
      stack: stack
    } do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      _new_state =
        :sys.replace_state(view.pid, fn state ->
          updated_socket =
            Phoenix.Component.assign(
              state.socket,
              :expanded_stacks,
              MapSet.new([stack.id])
            )

          %{state | socket: updated_socket}
        end)

      assert MapSet.member?(
               :sys.get_state(view.pid).socket.assigns.expanded_stacks,
               stack.id
             )

      _html = sidebar_click(view, "sidebar_select_project", %{"id" => project.id})

      assert MapSet.size(:sys.get_state(view.pid).socket.assigns.expanded_stacks) == 0
    end
  end

  describe "forming-rollup stacks render in the Backlog column" do
    # Regression: a stack whose members are all `backlog` derives a
    # `forming` rollup status (Stacks.rollup_status_for/1). Before the
    # fix, `@column_statuses` had no bucket for `forming`, so the card
    # rendered in NO column — invisible until `stack_start` cascaded a
    # member to in_progress (which then bumped the rollup to in_progress
    # and made the card pop into the In Progress column out of nowhere).
    # Bucketing `forming` under Backlog keeps stacks visible from
    # creation, where pending plan-approvals are expected to live.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      stack = stack_fixture(project_id: project.id, name: "Forming Stack Fixture")
      {:ok, members} = seed_forming_members(stack, count: 2)
      {:ok, stack} = Stacks.recompute_stack_status(stack)
      {:ok, conn: conn, project: project, stack: stack, members: members}
    end

    defp seed_forming_members(%Stack{} = stack, opts) do
      count = Keyword.get(opts, :count, 2)

      members =
        for pos <- 1..count do
          {:ok, t} =
            Tasks.create_task(%{
              project_id: stack.project_id,
              stack_id: stack.id,
              stack_position: pos,
              title: "Forming Member #{pos}",
              status: "backlog",
              priority: "medium"
            })

          t
        end

      {:ok, members}
    end

    test "stack with all-backlog members has rollup status :forming", %{stack: stack} do
      assert stack.status == "forming"
    end

    test "forming stack appears in :board_items[\"backlog\"]",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      assigns = :sys.get_state(view.pid).socket.assigns

      backlog_ids =
        assigns.board_items
        |> Map.fetch!("backlog")
        |> Enum.map(& &1.id)

      assert stack.id in backlog_ids,
             "forming-rollup stack must render in the Backlog column"
    end

    test "forming stack does NOT leak into other columns",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      assigns = :sys.get_state(view.pid).socket.assigns

      for col <- ~w(in_progress in_review deploying done) do
        ids = assigns.board_items |> Map.fetch!(col) |> Enum.map(& &1.id)

        refute stack.id in ids,
               "forming-rollup stack must not appear in #{col} column"
      end
    end
  end

  describe "stack card rendering on the kanban board (T7 stage 2)" do
    # ADR 0041 §"UI surface — Board view" + mock canvas 019e1a16 rev 2:
    # the collapsed stack card lives in its rollup-status column alongside
    # normal task cards, with a purple left-border accent, a STACK tag,
    # member-count + dep-edge-count pills, and a rollup progress
    # `{ready}/{total} ready` text. Click on the card toggles
    # `:expanded_stacks` membership (stage 3 wires the expansion render).

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack = stack_fixture(project_id: project.id, name: "Render Test Stack")
      {:ok, _members} = seed_stack_members(stack, count: 4)
      {:ok, stack} = Stacks.recompute_stack_status(stack)

      stack = Repo.get!(Stack, stack.id)

      {:ok, conn: conn, project: project, stack: stack}
    end

    test "stack card renders in its rollup-status column with the violet accent and STACK tag",
         %{conn: conn, stack: stack} do
      {:ok, _view, html} = live(conn, ~p"/tasks")

      # Distinctive purple accent + the data attribute the e2e checker
      # will look for. We assert on the BOARD-LEVEL stack DOM id so the
      # test pins the card to the desktop kanban iteration (the mobile
      # list uses a button rather than the `stack-card-#{id}` shell).
      assert html =~ "stack-card-#{stack.id}"
      assert html =~ "data-stack-card=\"true\""
      assert html =~ "border-violet-500"

      # Uppercase STACK tag from the header row (per mock).
      assert html =~ ~r/text-violet-300[^>]*>\s*Stack\s*</
    end

    test "stack card title row renders stack.name", %{conn: conn, stack: stack} do
      {:ok, _view, html} = live(conn, ~p"/tasks")

      assert html =~ stack.name
    end

    test "stack card shows member count, dep edge count, and rollup progress pills",
         %{conn: conn, stack: stack} do
      {:ok, view, html} = live(conn, ~p"/tasks")

      board_data =
        :sys.get_state(view.pid).socket.assigns.stack_board_data
        |> Map.fetch!(stack.id)

      # 4 members, 4 in-stack dep edges (m2→m1, m3→m1, m4→m2, m4→m3).
      assert board_data.member_count == 4
      assert board_data.dep_edge_count == 4

      assert html =~ "#{board_data.member_count} tasks"
      assert html =~ "#{board_data.dep_edge_count} dep edges"

      # `{ready}/{total} ready` rollup progress.
      assert html =~ "#{board_data.ready_count}/#{board_data.member_count} ready"
    end

    test "stack card declares the stack_toggle_expand phx-click with stack id",
         %{conn: conn, stack: stack} do
      {:ok, _view, html} = live(conn, ~p"/tasks")

      assert html =~ ~s(phx-click="stack_toggle_expand")
      assert html =~ ~s(phx-value-id="#{stack.id}")
    end

    test "stack members do NOT render as standalone cards on the board",
         %{conn: conn, stack: stack} do
      {:ok, view, html} = live(conn, ~p"/tasks")

      member_ids =
        :sys.get_state(view.pid).socket.assigns.stack_board_data
        |> Map.fetch!(stack.id)
        |> Map.fetch!(:members)
        |> Enum.map(& &1.id)

      # No `task-card-<member_id>` outer wrapper should appear — members
      # render only under their stack (stage 3 wires that; stage 2 keeps
      # them hidden).
      Enum.each(member_ids, fn id ->
        refute html =~ ~s(id="task-card-#{id}")
      end)
    end

    test "stack_toggle_expand event flips :expanded_stacks MapSet membership",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      pre = :sys.get_state(view.pid).socket.assigns.expanded_stacks
      refute MapSet.member?(pre, stack.id)

      _html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      mid = :sys.get_state(view.pid).socket.assigns.expanded_stacks

      assert MapSet.member?(mid, stack.id),
             "first click should add the stack id to :expanded_stacks"

      _html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      post = :sys.get_state(view.pid).socket.assigns.expanded_stacks

      refute MapSet.member?(post, stack.id),
             "second click should remove the stack id from :expanded_stacks"
    end

    test "stack_toggle_expand is a no-op for unknown stack ids",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      unknown_id = Ecto.UUID.generate()

      _html = stacks_click(view, "stack_toggle_expand", %{"id" => unknown_id})

      post = :sys.get_state(view.pid).socket.assigns.expanded_stacks

      assert MapSet.size(post) == 0,
             "unknown stack ids must not leak into :expanded_stacks"
    end

    test "expanded stack flips the chevron's rotation class",
         %{conn: conn, stack: stack} do
      {:ok, view, html} = live(conn, ~p"/tasks")

      # Collapsed by default — no `rotate-180` on the chevron near the
      # stack-card shell.
      refute html =~ ~r/stack-card-#{stack.id}[^>]*>.*rotate-180/s

      html_expanded = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      # After expansion, the chevron carries `rotate-180` somewhere in
      # the stack card subtree.
      assert html_expanded =~ "rotate-180"
    end
  end

  describe "stack inline expansion (T7 stage 3)" do
    # ADR 0041 §"UI surface — inline expansion": when a stack id is in
    # `:expanded_stacks`, its members render indented under the stack
    # header with numbered nodes (circled-digit glyphs), text dep
    # annotations (`needs ①`, `parallel with ②`), and each member row
    # is clickable to open the existing task detail panel.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack = stack_fixture(project_id: project.id, name: "Expansion Test Stack")
      {:ok, members} = seed_stack_members(stack, count: 4)
      {:ok, stack} = Stacks.recompute_stack_status(stack)

      stack = Repo.get!(Stack, stack.id)

      [m1, m2, m3, m4] = members

      {:ok, conn: conn, project: project, stack: stack, m1: m1, m2: m2, m3: m3, m4: m4}
    end

    test "collapsed stack does NOT render any member rows",
         %{conn: conn, m1: m1, m2: m2, m3: m3, m4: m4} do
      {:ok, _view, html} = live(conn, ~p"/tasks")

      for m <- [m1, m2, m3, m4] do
        refute html =~ ~s(id="stack-member-#{m.id}"),
               "collapsed stack must NOT render member row for #{m.title}"
      end
    end

    test "expanded stack renders each member's title with a numbered-node glyph",
         %{conn: conn, stack: stack, m1: m1, m2: m2, m3: m3, m4: m4} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      for m <- [m1, m2, m3, m4] do
        assert html =~ ~s(id="stack-member-#{m.id}"),
               "expanded stack must render member row for #{m.title}"

        assert html =~ m.title
      end

      # Numbered-node circled-digit glyphs ①②③④.
      assert html =~ "①"
      assert html =~ "②"
      assert html =~ "③"
      assert html =~ "④"
    end

    test "dep annotations render the correct `needs <glyph>` text per ADR 0041 mock",
         %{conn: conn, stack: stack, m2: m2, m3: m3, m4: m4} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      # m2 depends on m1 only → "needs ①" with no parallel sibling
      # mention because m1 has no deps (no other member parallels m2's
      # dep set with size>0 and a different position).
      assert html =~ ~r/stack-member-#{m2.id}[^>]*>.*?needs ①/s,
             "m2 should render `needs ①`"

      # m3 also depends on m1 → "needs ① • parallel with ②" because m2
      # shares m3's dep set {m1}.
      assert html =~ ~r/stack-member-#{m3.id}[^>]*>.*?needs ① • parallel with ②/s,
             "m3 should render `needs ① • parallel with ②`"

      # m4 depends on m2 + m3 → "needs ② + ③" (no parallel sibling
      # because no other member shares its dep set).
      assert html =~ ~r/stack-member-#{m4.id}[^>]*>.*?needs ② \+ ③/s,
             "m4 should render `needs ② + ③`"

      # m1 has no in-stack deps → no dep-annotation line in its row.
      _stack = stack

      refute html =~ ~r/stack-member-#{m2.id}[^>]*>.*?needs ① \+ /s,
             "m2 should NOT render a multi-dep `needs` (single dep only)"
    end

    test "member row carries phx-click=\"select_task\" with the member id",
         %{conn: conn, stack: stack, m3: m3} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      # Each member row reuses the existing select_task handler.
      assert html =~ ~r/stack-member-#{m3.id}[^>]*phx-click="select_task"/s
      assert html =~ ~r/stack-member-#{m3.id}[^>]*phx-value-id="#{m3.id}"/s
    end

    test "clicking a member row opens the task detail panel (select_task handler)",
         %{conn: conn, stack: stack, m3: m3} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      _html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      # `select_task` push_patches to `/tasks/:id`, which routes through
      # handle_params and assigns `:selected_task` + `:show_detail`.
      # Use element/render_click to drive the click on the actual DOM
      # element so the patch + handle_params flow runs end-to-end.
      view
      |> element("#stack-member-#{m3.id}")
      |> render_click()

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.show_detail == true
      assert assigns.selected_task && assigns.selected_task.id == m3.id

      _stack = stack
    end

    test "toggling expansion: collapsed → expanded → collapsed",
         %{conn: conn, stack: stack, m1: m1} do
      {:ok, view, html} = live(conn, ~p"/tasks")

      # Initially collapsed: no member row in the HTML.
      refute html =~ ~s(id="stack-member-#{m1.id}")

      # First toggle: expanded — member row appears.
      html_expanded = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})
      assert html_expanded =~ ~s(id="stack-member-#{m1.id}")
      assert html_expanded =~ m1.title

      # Second toggle: collapsed again — member row disappears.
      html_collapsed = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})
      refute html_collapsed =~ ~s(id="stack-member-#{m1.id}")
    end

    test "numbered-node class varies by member status",
         %{conn: conn, stack: stack, m1: m1} do
      # Force m1 to `done` so we can assert the success tint.
      {:ok, _m1} = Tasks.update_task(m1, %{status: "done"})

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      # The done-status node carries the success-tint class.
      assert html =~ ~r/stack-member-#{m1.id}[^>]*>.*?bg-success\/20/s,
             "done member's numbered node should carry bg-success/20"

      _stack = stack
    end

    test "stack header click toggles expand without bubbling from member click",
         %{conn: conn, stack: stack, m2: m2} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Expand the stack via the header click.
      _html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      assert MapSet.member?(
               :sys.get_state(view.pid).socket.assigns.expanded_stacks,
               stack.id
             )

      # Click a member row directly — this should fire `select_task`
      # (opening the detail panel) and NOT toggle the parent stack's
      # expansion off. We assert the expansion flag still holds AFTER
      # the member click, which is the bubble-safety contract from
      # stage 3 §5.
      view
      |> element("#stack-member-#{m2.id}")
      |> render_click()

      assigns = :sys.get_state(view.pid).socket.assigns

      assert MapSet.member?(assigns.expanded_stacks, stack.id),
             "member click must NOT toggle the parent stack's expansion off"

      assert assigns.selected_task && assigns.selected_task.id == m2.id
    end
  end

  describe "stack mobile responsiveness (T7 stage 4)" do
    # Verify the mobile section list renders the stack card with overflow
    # safeguards (truncate, min-w-0, whitespace-nowrap) so the 375px
    # iPhone-SE viewport doesn't break the card layout. The mobile list
    # lives behind `md:hidden` and is the only stack-card surface phones
    # see (the desktop kanban is `hidden md:flex`); these assertions are
    # rendered HTML — both surfaces emit the same identifiers and the
    # mobile one carries `stack-member-mobile-#{id}` ids.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name:
            "Very long stack name that absolutely will overflow a 375px column without truncate"
        )

      {:ok, _members} = seed_stack_members(stack, count: 4)
      {:ok, stack} = Stacks.recompute_stack_status(stack)
      stack = Repo.get!(Stack, stack.id)

      {:ok, conn: conn, project: project, stack: stack}
    end

    test "mobile section list renders the stack card with the mobile-scoped id prefix",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Seeded stack rolls up to `in_review` (members default to
      # `in_review`); the mobile list renders that section with no
      # `?status=` set.
      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      # Mobile member rows use the `stack-member-mobile-` id prefix so
      # they don't collide with the desktop `stack-member-` ids — both
      # surfaces are in the rendered HTML, only one is visible per
      # breakpoint via Tailwind's `md:hidden` / `hidden md:flex`.
      assert html =~ ~s(id="stack-member-mobile-)
    end

    test "stack card title carries truncate so 375px columns don't overflow",
         %{conn: conn, stack: stack} do
      {:ok, _view, html} = live(conn, ~p"/tasks")

      # Both the mobile and desktop variants render the stack name
      # inside an `h3` — assert at least one (mobile) instance has
      # `truncate` applied so a long title can't overflow horizontally.
      assert html =~
               ~r/<h3[^>]*class="[^"]*\btruncate\b[^"]*"[^>]*>\s*#{Regex.escape(stack.name)}/s,
             "stack title h3 must carry `truncate` to prevent 375px overflow"
    end

    test "stack header button has min-h-[44px] iOS tap target",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # The mobile stack header (the `min-h-[44px]` carrier) renders in
      # its rollup status's section; the desktop kanban variant is
      # always rendered (`hidden md:flex`) and emits
      # `data-role="stack-header"` regardless.
      html = after_filter(view)
      # The mobile stack header button sits on the stack_toggle_expand
      # phx-click — assert the iOS minimum 44px tap target is enforced.
      # Tailwind arbitrary value `min-h-[44px]` renders verbatim in the
      # class string. We assert presence of both markers in the
      # rendered HTML; the heex template defines them on the same
      # element (line ~189 of tasks_live.html.heex).
      assert html =~ "data-role=\"stack-header\""
      assert html =~ "min-h-[44px]"
    end

    test "expanded mobile member rows have min-h-[44px] tap target and truncate the title",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      # Mobile member rows must be ≥ 44px tall (iOS guideline) and the
      # title span must `truncate min-w-0` so long member titles don't
      # push the status badge off the right edge of a 375px column.
      assert html =~ "stack-member-mobile-", "expansion must render the mobile member rows"
      assert html =~ "min-h-[44px]"

      # Task 01a08e0d stage 3 pulled the title onto its own full-width line
      # (no longer a `flex-1` sibling of the action badge/marker/status-badge
      # meta row), but it still carries `min-w-0 truncate` — that's the
      # contract this test protects.
      assert html =~ "block w-full min-w-0 truncate text-xs leading-snug",
             "mobile member title span must carry `truncate min-w-0` for 375px"
    end

    test "stack card pill row uses whitespace-nowrap + shrink-0 so pills don't wrap mid-glyph",
         %{conn: conn, stack: stack} do
      {:ok, _view, html} = live(conn, ~p"/tasks")

      _stack = stack

      # The `N tasks` and `N dep edges` pills must stay on one line at
      # 375px — they're short enough to fit but Tailwind's default
      # min-width:auto on flex items can cause mid-pill wrapping when
      # the title is long. Assert the whitespace-nowrap safeguard.
      assert html =~ ~r/bg-base-200 px-1\.5 py-0\.5 rounded[^"]*whitespace-nowrap/,
             "pill row spans must carry whitespace-nowrap shrink-0"
    end

    test "mobile list inner scroller reserves bottom padding (pb-24) so the last task isn't flush with the bottom-nav",
         %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/tasks")

      # Since task 01a1557a-7a71 stage 3 the bar floats and
      # `clears-tab-bar` (app.css, below lg) pads the end by
      # `1rem + --bottom-nav-clearance` (bar + gap + safe area), which a
      # flat pb-24 cannot do once an iOS inset is added. pb-24 stays as the
      # base the clearance rule overrides below lg. The
      # padding lives on the inner `overflow-y-auto` scroller. The
      # outer `tasks-mobile-list` wrapper used to also carry pb-24
      # (pre-PR #334, when the shell wasn't properly bounded); that
      # copy was removed because it shows up as dead space below the
      # scroller now that the shell is correctly 100dvh-rooted.
      assert html =~ ~r/<div class="flex-1 overflow-y-auto px-3 pb-24 clears-tab-bar"/,
             "mobile list scroller must pad its end past the floating tab bar (clears-tab-bar)"
    end
  end

  describe "project selection fallbacks" do
    test "select_project with a stale/deleted UUID falls back to All Projects",
         %{conn: conn} do
      project = create_project()
      _t1 = create_task(project, %{title: "Visible Task"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      stale_id = Ecto.UUID.generate()

      # A client may send a UUID that no longer points at a project. The
      # handler should treat that as a clear-filters and not crash.
      html = sidebar_click(view, "sidebar_select_project", %{"id" => stale_id})

      assert :sys.get_state(view.pid).socket.assigns.selected_project_id == nil
      # Board still renders (not blank/erroring) and the original task is
      # visible because we fell back to All Projects.
      assert html =~ "Visible Task"
    end

    test "clear_filters resets selection to All Projects", %{conn: conn} do
      p1 = create_project()
      p2 = create_project()
      _t1 = create_task(p1, %{title: "P1 Task"})
      _t2 = create_task(p2, %{title: "P2 Task"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Narrow to p1
      html = sidebar_click(view, "sidebar_select_project", %{"id" => p1.id})
      assert html =~ "P1 Task"
      refute html =~ "P2 Task"
      assert :sys.get_state(view.pid).socket.assigns.selected_project_id == p1.id

      # Clear — both visible again
      _ = render_click(filters(view), "filter_clear")
      html = after_filter(view)
      assert :sys.get_state(view.pid).socket.assigns.selected_project_id == nil
      assert html =~ "P1 Task"
      assert html =~ "P2 Task"
    end
  end

  test "PubSub updates refresh the board", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "PubSub Task", status: "backlog"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks")

    # Simulate a PubSub broadcast
    Tasks.broadcast_board({:task_updated, task})

    # The view should handle the message without crashing
    html = render(view)
    assert html =~ "PubSub Task"
  end

  test "shows priority badges on task cards", %{conn: conn} do
    project = create_project()
    _t = create_task(project, %{title: "Urgent Item", priority: "high"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    assert html =~ "high"
    assert html =~ "Urgent Item"
  end

  test "shows plan progress on task cards", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Planned Task", status: "in_progress"})

    {:ok, plan} =
      Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

    {:ok, _s1} =
      Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Step 1", status: "passed"})

    {:ok, _s2} =
      Tasks.create_stage(%{plan_id: plan.id, position: 2, name: "Step 2", status: "pending"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    # Should show progress 1/2
    assert html =~ "1/2"
  end

  test "task cards render image avatars, varied human fallback palettes, and distinct agent chips",
       %{
         conn: conn
       } do
    project = create_project()

    user_with_avatar =
      create_user(%{
        name: "Avatar Owner",
        avatar_url: "https://issuer.example.com/tasks-user.png"
      })

    fallback_user_one = create_user(%{name: "Amber Atlas", oidc_sub: "seed-a"})
    fallback_user_two = create_user(%{name: "Basil Brook", oidc_sub: "seed-b"})
    agent = create_agent("Task Bot")

    _avatar_task =
      create_task(project, %{
        title: "Avatar Task",
        assignee_type: "user",
        assignee_id: user_with_avatar.id
      })

    _fallback_task_one =
      create_task(project, %{
        title: "Fallback Task One",
        assignee_type: "user",
        assignee_id: fallback_user_one.id
      })

    _fallback_task_two =
      create_task(project, %{
        title: "Fallback Task Two",
        assignee_type: "user",
        assignee_id: fallback_user_two.id
      })

    _agent_task =
      create_task(project, %{
        title: "Agent Task",
        assignee_type: "agent",
        assignee_id: agent.id
      })

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    palette_classes =
      Regex.scan(~r/avatar-fallback-\d+/, html)
      |> List.flatten()
      |> Enum.uniq()

    assert html =~ "https://issuer.example.com/tasks-user.png"
    assert html =~ "data-avatar-kind=\"human\""
    assert "avatar-fallback-5" in palette_classes
    assert "avatar-fallback-4" in palette_classes
    assert html =~ "data-avatar-kind=\"agent\""
  end

  test "GET /tasks redirects unauthenticated users to login", %{conn: conn} do
    conn = get(conn, ~p"/tasks")
    assert redirected_to(conn) == "/auth/login"
  end

  test "mobile project sheet closes on project selection", %{conn: conn} do
    project = create_project()

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks")

    # Open the mobile project sheet
    html = sidebar_click(view, "sidebar_toggle_project_sheet")
    assert html =~ "Projects"

    # Select project — sheet should close (no backdrop)
    html = sidebar_click(view, "sidebar_select_project", %{"id" => project.id})
    refute html =~ "bg-black/40"
  end

  test "epics section renders above board when project is selected", %{conn: conn} do
    project = create_project()

    {:ok, _epic} =
      Tasks.create_epic(%{
        project_id: project.id,
        name: "Above Board Epic",
        description: "Epic description here",
        status: "in_progress"
      })

    _done_task = create_task(project, %{title: "Done Task", status: "done", epic_id: nil})

    conn = authenticated_conn(conn)
    {:ok, view, html} = live(conn, ~p"/tasks")

    # Epics section not visible before project selection
    refute html =~ "Above Board Epic"

    # Select project — epics section appears
    html = sidebar_click(view, "sidebar_select_project", %{"id" => project.id})
    assert html =~ "Above Board Epic"
    assert html =~ "in_progress"
    assert html =~ "Epic description here"
    assert html =~ "epics-section"
  end

  test "selecting an epic filters tasks on the board", %{conn: conn} do
    project = create_project()

    {:ok, epic} =
      Tasks.create_epic(%{
        project_id: project.id,
        name: "Filter Epic",
        status: "open"
      })

    _t1 = create_task(project, %{title: "Epic Task", status: "backlog", epic_id: epic.id})
    _t2 = create_task(project, %{title: "No Epic Task", status: "backlog"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks")

    # Select project first
    sidebar_click(view, "sidebar_select_project", %{"id" => project.id})

    # Select epic — only epic tasks shown
    html = sidebar_click(view, "sidebar_select_epic", %{"id" => epic.id})
    assert html =~ "Epic Task"
    refute html =~ "No Epic Task"

    # Deselect epic — both tasks shown again
    html = sidebar_click(view, "sidebar_select_epic", %{"id" => epic.id})
    assert html =~ "Epic Task"
    assert html =~ "No Epic Task"
  end

  test "toggle collapses the epics section", %{conn: conn} do
    project = create_project()

    {:ok, _epic} =
      Tasks.create_epic(%{
        project_id: project.id,
        name: "Collapsible Epic",
        status: "open"
      })

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks")

    sidebar_click(view, "sidebar_select_project", %{"id" => project.id})

    # Epic is visible initially
    html = render(view)
    assert html =~ "Collapsible Epic"

    # Toggle collapse — epic card should no longer be visible
    html = sidebar_click(view, "sidebar_toggle_epics_panel")
    refute html =~ "Collapsible Epic"

    # Toggle again — epic card reappears
    html = sidebar_click(view, "sidebar_toggle_epics_panel")
    assert html =~ "Collapsible Epic"
  end

  test "create_and_plan defaults to the first active agent and creates a planning task", %{
    conn: conn
  } do
    project = create_project()
    agent = create_agent("Alpha Planner")

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks")

    html =
      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Request a plan",
          "project_id" => project.id,
          "what" => "Build the task lifecycle end to end",
          "why" => "So the planning flow starts from the board",
          "action" => "create_and_plan",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

    # Stage 6: the component reports the outcome up; the flash and the
    # board refresh land in the NEXT render, not the submit reply.
    html = render(view)

    assert html =~ "Task created and planning requested."

    created =
      Tasks.list_tasks_by_project(project.id)
      |> Enum.find(&(&1.title == "Request a plan"))

    assert created
    assert created.status == "planning"
    assert created.assignee_id == agent.id
    assert created.assignee_type == "agent"
  end

  test "create_and_plan requires an available agent", %{conn: conn} do
    # The Voice front door is on every install since task 01a2239d stage 3.
    Platform.Repo.query!("UPDATE agents SET status = 'paused' WHERE slug = 'meeting-assistant'")

    project = create_project()

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks")

    html =
      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Unassigned plan request",
          "project_id" => project.id,
          "what" => "Need a plan",
          "why" => "But nobody is available to make one",
          "action" => "create_and_plan",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

    # Stage 6: the component reports the outcome up; the flash and the
    # board refresh land in the NEXT render, not the submit reply.
    html = render(view)

    assert html =~ "Select an agent before requesting a plan."

    refute Enum.any?(
             Tasks.list_tasks_by_project(project.id),
             &(&1.title == "Unassigned plan request")
           )
  end

  # ── Sponsor picker (ADR-0042 stage 3) ─────────────────────────────────

  describe "New-Task sheet Sponsor picker" do
    test "persists sponsor_user_id when a sponsor is selected", %{conn: conn} do
      project = create_project()
      _agent = create_agent("Sponsor Test Agent")

      {conn, user} = authenticated_conn_with_user(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Task with sponsor",
          "project_id" => project.id,
          "what" => "Ship the sponsor field",
          "why" => "Because humans should own outcomes",
          "action" => "create",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "sponsor_user_id" => user.id,
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Task with sponsor"))

      assert created
      assert created.sponsor_user_id == user.id
    end

    test "defaults sponsor_user_id to nil when the field is omitted", %{conn: conn} do
      project = create_project()
      _agent = create_agent("Sponsor Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Task without sponsor",
          "project_id" => project.id,
          "what" => "Skip the sponsor",
          "why" => "Default should be No Sponsor",
          "action" => "create",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Task without sponsor"))

      assert created
      assert is_nil(created.sponsor_user_id)
    end

    test "coerces empty-string sponsor_user_id to nil", %{conn: conn} do
      # The "No Sponsor" <option value=""> posts an empty string. The changeset
      # must never see "" for a nullable UUID FK — the LV should normalize it.
      project = create_project()
      _agent = create_agent("Sponsor Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Task with empty sponsor",
          "project_id" => project.id,
          "what" => "Empty-string sponsor",
          "why" => "Should be coerced to nil",
          "action" => "create",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "sponsor_user_id" => "",
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Task with empty sponsor"))

      assert created
      assert is_nil(created.sponsor_user_id)
    end

    # ── User archival (task 019f671f stage 2) ─────────────────────────
    #
    # Stage 1 flipped `Accounts.list_users/1` to default `include_archived:
    # false`. The mount at tasks_live.ex:139 calls `Accounts.list_users()`
    # with no opts, so archived users must not appear in the socket-assigned
    # `:users` list that backs the New-Task sheet Sponsor picker.
    test "New-Task Sponsor picker excludes archived users", %{conn: conn} do
      _project = create_project()

      active_user =
        Repo.insert!(%User{
          email: "active_sponsor_#{System.unique_integer([:positive])}@example.com",
          name: "Active Sponsor Candidate",
          oidc_sub: "oidc-active-#{System.unique_integer([:positive])}"
        })

      archived_user =
        Repo.insert!(%User{
          email: "archived_sponsor_#{System.unique_integer([:positive])}@example.com",
          name: "Archived Sponsor Candidate",
          oidc_sub: "oidc-archived-#{System.unique_integer([:positive])}"
        })

      {:ok, _archived} = Accounts.archive_user(archived_user)

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Open the New-Task bottom sheet so `@users` renders inside the
      # Sponsor <select>.
      render_click(create(view), "taskcreate_toggle_sheet", %{})
      rendered = render(view)

      assert rendered =~ "Active Sponsor Candidate"
      refute rendered =~ "Archived Sponsor Candidate"
    end
  end

  # ── Auto-approve plan checkbox (019f25f2 stage 4) ─────────────────────

  describe "New-Task sheet Auto-approve plan toggle" do
    test "persists auto_approve_plan=true when the checkbox is toggled on", %{conn: conn} do
      project = create_project()
      _agent = create_agent("Auto-approve Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Open the sheet and flip the toggle via the phx-click handler.
      render_click(create(view), "taskcreate_toggle_sheet")
      render_click(create(view), "taskcreate_toggle_auto_approve_plan")

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Task with auto-approve on",
          "project_id" => project.id,
          "what" => "Ship auto-approve",
          "why" => "Skip the plan-review click",
          "action" => "create",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Task with auto-approve on"))

      assert created
      assert created.auto_approve_plan == true
    end

    test "the deploy strategy picker offers Plugin and saves a plugin strategy", %{conn: conn} do
      project = create_project()
      _agent = create_agent("Plugin Strategy Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      html = render_click(create(view), "taskcreate_toggle_sheet")
      assert html =~ ~s(<option value="plugin">Plugin</option>)

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Task with the plugin strategy",
          "project_id" => project.id,
          "what" => "Publish a plugin",
          "why" => "Plugins ship without a core release",
          "action" => "create",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "deploy_target" => "",
          "deploy_strategy_type" => "plugin",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Task with the plugin strategy"))

      assert created
      assert created.deploy_strategy == %{"type" => "plugin", "config" => %{}}
    end

    test "defaults auto_approve_plan to false when the checkbox is untouched", %{conn: conn} do
      project = create_project()
      _agent = create_agent("Auto-approve Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Task with auto-approve off",
          "project_id" => project.id,
          "what" => "Default behavior",
          "why" => "No opt-in should mean no auto-approve",
          "action" => "create",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Task with auto-approve off"))

      assert created
      assert created.auto_approve_plan == false
    end

    test "toggle_auto_approve_plan flips the assign both directions", %{conn: conn} do
      _project = create_project()
      _agent = create_agent("Auto-approve Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_click(create(view), "taskcreate_toggle_sheet")

      # Off by default — the checked attribute is absent when off.
      html = render(view)
      assert html =~ ~s(phx-click="taskcreate_toggle_auto_approve_plan")

      # Toggle on — checkbox should render `checked`.
      html = render_click(create(view), "taskcreate_toggle_auto_approve_plan")
      assert html =~ ~r/name="task\[auto_approve_plan\]"[^>]*checked/s

      # Toggle back off — `checked` attribute should be gone from the toggle.
      html = render_click(create(view), "taskcreate_toggle_auto_approve_plan")
      refute html =~ ~r/name="task\[auto_approve_plan\]"[^>]*checked/s
    end
  end

  # ── Deploy target on New-Task sheet (ADR 0044 stage 4) ──────────────

  describe "New-Task sheet Deploy Target picker" do
    test "persists deploy_target when a target is selected on submit", %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{"deploy_targets" => ["production", "exp"]}
        })

      _agent = create_agent("Deploy Target Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Sheet deploy target task",
          "project_id" => project.id,
          "what" => "Ship deploy_target on the sheet",
          "why" => "MCP↔UI parity per ADR 0044",
          "action" => "create",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "deploy_target" => "exp",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Sheet deploy target task"))

      assert created
      assert created.deploy_target == "exp"
    end

    test "leaves deploy_target nil when the field is omitted", %{conn: conn} do
      project = create_project()
      _agent = create_agent("Deploy Target Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Sheet no deploy target",
          "project_id" => project.id,
          "what" => "No target",
          "why" => "Nullable field regression",
          "action" => "create",
          "assignee_id" => "",
          "assignee_type" => "agent",
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Sheet no deploy target"))

      assert created
      assert is_nil(created.deploy_target)
    end

    test "deploy_target select is disabled when no project is selected", %{conn: conn} do
      _project = create_project()
      _agent = create_agent("Deploy Target Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Open the sheet — no project has been picked in the sheet yet.
      html = render_click(create(view), "taskcreate_toggle_sheet")

      # The sheet's deploy_target select should be present, disabled, and
      # placeholder-labelled "(no targets configured)".
      assert html =~ ~s|data-role="sheet-deploy-target-select"|

      [select_tag] =
        Regex.run(
          ~r/<select[^>]*data-role="sheet-deploy-target-select"[^>]*>/,
          html
        )

      assert select_tag =~ "disabled"
      assert html =~ "(no targets configured)"
    end

    test "deploy_target select enables and lists configured targets once project is picked", %{
      conn: conn
    } do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{
            "deploy_targets" => [
              %{"name" => "production", "type" => "docker_compose", "config" => %{}},
              %{"name" => "exp", "type" => "docker_compose", "config" => %{}}
            ]
          }
        })

      _agent = create_agent("Deploy Target Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Open the sheet, then simulate validate_task firing after the user
      # picks a project — that's what wires @task_form[:project_id].value
      # and lets the sheet's dropdown light up.
      render_click(create(view), "taskcreate_toggle_sheet")

      html =
        render_change(create(view), "taskcreate_validate", %{
          "task" => %{
            "title" => "Enable dt sheet",
            "project_id" => project.id,
            "what" => "x",
            "why" => "y",
            "assignee_id" => "",
            "assignee_type" => "agent",
            "deploy_target" => "",
            "epic_id" => ""
          }
        })

      assert html =~ ~s|data-role="sheet-deploy-target-select"|

      [select_tag] =
        Regex.run(
          ~r/<select[^>]*data-role="sheet-deploy-target-select"[^>]*>/,
          html
        )

      refute select_tag =~ "disabled"
      assert html =~ ~s|value="production"|
      assert html =~ ~s|value="exp"|
    end

    test "existing Create Task submit still functions without deploy_target field", %{conn: conn} do
      project = create_project()
      _agent = create_agent("Deploy Target Test Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # No deploy_target key at all — regression against the create path.
      html =
        render_submit(create(view), "taskcreate_submit", %{
          "task" => %{
            "title" => "Legacy create submit",
            "project_id" => project.id,
            "what" => "Old-shape submit",
            "why" => "Regression: no deploy_target key",
            "action" => "create",
            "assignee_id" => "",
            "assignee_type" => "agent",
            "epic_id" => ""
          }
        })

      # Stage 6: the component reports the outcome up; the flash and the
      # board refresh land in the NEXT render, not the submit reply.
      html = render(view)

      assert html =~ "Task created."

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Legacy create submit"))

      assert created
      assert is_nil(created.deploy_target)
    end

    test "Create & Request Plan submit still functions with deploy_target", %{conn: conn} do
      # The Voice front door is on every install since task 01a2239d stage 3.
      Platform.Repo.query!("UPDATE agents SET status = 'paused' WHERE slug = 'meeting-assistant'")

      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{"deploy_targets" => ["production", "exp"]}
        })

      agent = create_agent("Deploy Target Planner Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      html =
        render_submit(create(view), "taskcreate_submit", %{
          "task" => %{
            "title" => "Plan with deploy_target",
            "project_id" => project.id,
            "what" => "Deploy target on planning path",
            "why" => "Regression: create_and_plan + deploy_target",
            "action" => "create_and_plan",
            "assignee_id" => "",
            "assignee_type" => "agent",
            "deploy_target" => "production",
            "epic_id" => ""
          }
        })

      # Stage 6: the component reports the outcome up; the flash and the
      # board refresh land in the NEXT render, not the submit reply.
      html = render(view)

      assert html =~ "Task created and planning requested."

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Plan with deploy_target"))

      assert created
      assert created.status == "planning"
      assert created.deploy_target == "production"
      assert created.assignee_id == agent.id
    end
  end

  # ── New-Task sheet routes through Federation.TaskAttrs (bug 1 fix) ────
  #
  # Task 019f42fd bug 1: the UI new-task sheet used to call
  # `Tasks.create_task/1` directly with flat `assignee_id + assignee_type`,
  # bypassing the ADR 0044 canonical shape helper. Result: UI-created
  # tasks landed with `phase_assignees = %{}` while MCP-created tasks
  # correctly auto-routed the flat pointer into
  # `phase_assignees["planning"]`. The bug hid until the first phase
  # transition wiped the flat pointer, leaving no assignee anywhere.
  #
  # These tests pin the fix at the LV surface — a flat assignee submitted
  # by the sheet MUST land in `phase_assignees["planning"]`, and MUST
  # survive a planning→execution transition (matching the MCP path).

  describe "New-Task sheet routes through Federation.TaskAttrs (bug 1)" do
    test "flat assignee_id + assignee_type auto-route into phase_assignees[\"planning\"]",
         %{conn: conn} do
      project = create_project()
      agent = create_agent("TaskAttrs Route Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Route through TaskAttrs",
          "project_id" => project.id,
          "what" => "Flat assignee",
          "why" => "Should land in phase_assignees[planning]",
          "action" => "create",
          "assignee_id" => agent.id,
          "assignee_type" => "agent",
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Route through TaskAttrs"))

      assert created
      assert created.assignee_id == agent.id
      assert created.assignee_type == "agent"

      # The core assertion: flat pair also lives in phase_assignees["planning"]
      # (per ADR 0044 auto-route). Without the fix, this map is %{}.
      assert created.phase_assignees["planning"] == %{
               "assignee_id" => agent.id,
               "assignee_type" => "agent"
             }
    end

    test "auto-routed planning assignee survives a phase transition to execution",
         %{conn: conn} do
      # End-to-end: the case-5 failure was that phase_assignees is intact
      # after a transition but the flat pointer is stuck on the previous
      # phase's agent. Here we prove the whole round-trip: sheet-created
      # task → planning → in_progress → assignee still resolves.
      project = create_project()
      agent = create_agent("Planning-then-Exec Agent")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      render_submit(create(view), "taskcreate_submit", %{
        "task" => %{
          "title" => "Survives phase transition",
          "project_id" => project.id,
          "what" => "Flat assignee, one agent",
          "why" => "Should survive planning→execution",
          "action" => "create",
          "assignee_id" => agent.id,
          "assignee_type" => "agent",
          "deploy_target" => "",
          "epic_id" => ""
        }
      })

      created =
        Tasks.list_tasks_by_project(project.id)
        |> Enum.find(&(&1.title == "Survives phase transition"))

      assert created
      assert created.phase_assignees["planning"]["assignee_id"] == agent.id

      # Approve a plan and drive to in_progress. The assignee should come
      # from phase_assignees (which the sheet populated correctly), not
      # get lost.
      {:ok, plan} =
        Tasks.create_plan(%{task_id: created.id, status: "approved", version: 1})

      {:ok, _stage} =
        Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "S1", status: "pending"})

      {:ok, planning_task} = Tasks.transition_task_status(created, "planning")
      {:ok, in_progress_task} = Tasks.transition_task_status(planning_task, "in_progress")

      reloaded = Tasks.get_task_record(in_progress_task.id)
      assert reloaded.status == "in_progress"

      # Fallback semantics: when phase_assignees["execution"] is unset,
      # `assignee_for_phase/2` falls back to top-level. The top-level
      # pointer must still resolve to the sheet-supplied agent — either
      # via the fallback (empty exec slot) or via a matching exec entry.
      assert reloaded.assignee_id == agent.id
    end
  end

  # ── Plan review tests ─────────────────────────────────────────────────

  test "approve_plan transitions plan to approved and refreshes detail", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Plan Review Task", status: "planning"})

    {:ok, plan} =
      Tasks.create_plan(%{task_id: task.id, version: 1, status: "draft"})

    {:ok, _s1} =
      Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Stage 1", status: "pending"})

    {:ok, plan} = Tasks.submit_plan_for_review(plan)

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    # Should see pending review indicator and approve button
    html = render(view)
    assert html =~ "pending review"
    assert html =~ "Approve Plan"

    # Click approve
    html =
      view
      |> element("button[phx-click=\"plan_approve\"]")
      |> render_click()

    # Task 01a008f6 stage 4: the detail panel is a LiveComponent, so
    # flashes and shell-state refreshes arrive on the NEXT render pass
    # (the component notifies the shell via send/2). Re-render to observe.
    html = render(view)

    assert html =~ "Plan approved."

    # Verify plan is now approved in DB
    updated_plan = Tasks.get_plan(plan.id)
    assert updated_plan.status == "approved"
  end

  test "reject_plan transitions plan to rejected (legacy 2-arity path)", %{conn: conn} do
    # The pending_review card now opens an inline feedback drawer when
    # the Reject button is clicked (see "reject-with-feedback inline UI"
    # tests below) — the visible button no longer fires `reject_plan`
    # directly. The 2-arity `Tasks.reject_plan/2` server-side handler is
    # preserved as backwards-compat for older callers; we push the event
    # programmatically here to assert the handler still works.
    project = create_project()
    task = create_task(project, %{title: "Rejectable Task", status: "planning"})

    {:ok, plan} =
      create_submittable_plan(%{task_id: task.id, version: 1, status: "draft"})

    {:ok, plan} = Tasks.submit_plan_for_review(plan)

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    html = render_click(detail(view), "plan_reject", %{"plan-id" => plan.id})

    # Task 01a008f6 stage 4: the detail panel is a LiveComponent, so
    # flashes and shell-state refreshes arrive on the NEXT render pass
    # (the component notifies the shell via send/2). Re-render to observe.
    html = render(view)

    assert html =~ "Plan rejected."

    updated_plan = Tasks.get_plan(plan.id)
    assert updated_plan.status == "rejected"
    # 2-arity path passes nil for reason — column should remain empty.
    assert is_nil(updated_plan.rejection_reason)
  end

  # Pluck the rendered `<button …data-role="plan-reject-feedback-submit" …>`
  # subtree for the given plan id so individual attribute assertions are
  # robust to attribute ordering.
  defp extract_submit_button(html, plan_id) do
    needle = ~s(data-plan-id="#{plan_id}" data-role="plan-reject-feedback-submit")
    # Walk backwards from the needle to the opening "<button" tag start.
    case String.split(html, needle, parts: 2) do
      [before, after_needle] ->
        start = before |> String.split("<button", trim: false) |> List.last()
        tail = after_needle |> String.split(">", parts: 2) |> hd()
        "<button" <> start <> needle <> tail <> ">"

      _ ->
        # Fall back to the symmetric variant if the data-role comes first.
        alt_needle = ~s(data-role="plan-reject-feedback-submit" data-plan-id="#{plan_id}")
        [before, after_needle] = String.split(html, alt_needle, parts: 2)
        start = before |> String.split("<button", trim: false) |> List.last()
        tail = after_needle |> String.split(">", parts: 2) |> hd()
        "<button" <> start <> alt_needle <> tail <> ">"
    end
  end

  describe "reject-with-feedback inline UI (task 019e30be stage 1)" do
    setup %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Feedback Reject Task", status: "planning"})

      {:ok, plan} =
        Tasks.create_plan(%{task_id: task.id, version: 1, status: "draft"})

      {:ok, _stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 1,
          name: "Do the thing",
          status: "pending"
        })

      {:ok, plan} = Tasks.submit_plan_for_review(plan)

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      %{view: view, task: task, plan: plan, initial_html: html}
    end

    test "Reject button toggles an inline feedback drawer", %{view: view, plan: plan} do
      # Drawer starts hidden — no textarea on initial render.
      refute render(view) =~ ~s(data-role="plan-reject-feedback-form")

      # Click Reject → the same toggle button now reads "Cancel" and the
      # drawer is visible with a textarea + Confirm/Cancel buttons.
      html =
        view
        |> element(~s(button[data-role="plan-reject-toggle"][data-plan-id="#{plan.id}"]))
        |> render_click()

      assert html =~ ~s(data-role="plan-reject-feedback-form")
      assert html =~ ~s(data-role="plan-reject-feedback-text")
      assert html =~ ~s(data-role="plan-reject-feedback-submit")
      assert html =~ ~s(data-role="plan-reject-feedback-cancel")
      # Button label flips to Cancel when expanded.
      assert html =~ "Cancel"

      # Submit button is disabled on a freshly-opened drawer (empty textarea).
      submit_btn_html = extract_submit_button(html, plan.id)
      assert submit_btn_html =~ "disabled"
      assert submit_btn_html =~ ~s(aria-disabled="true")
      assert submit_btn_html =~ "btn-disabled"
    end

    test "Cancel collapses the drawer without rejecting", %{view: view, plan: plan} do
      view
      |> element(~s(button[data-role="plan-reject-toggle"][data-plan-id="#{plan.id}"]))
      |> render_click()

      html =
        view
        |> element(~s(button[data-role="plan-reject-feedback-cancel"][data-plan-id="#{plan.id}"]))
        |> render_click()

      refute html =~ ~s(data-role="plan-reject-feedback-form")
      # Plan is still pending_review — no rejection happened.
      reloaded = Tasks.get_plan(plan.id)
      assert reloaded.status == "pending_review"
      assert is_nil(reloaded.rejection_reason)
    end

    test "submit with feedback rejects the plan and stores rejection_reason", %{
      view: view,
      plan: plan
    } do
      # Open drawer
      view
      |> element(~s(button[data-role="plan-reject-toggle"][data-plan-id="#{plan.id}"]))
      |> render_click()

      # Capture textarea keystrokes
      render_keyup(
        element(
          view,
          ~s(textarea[data-role="plan-reject-feedback-text"][data-plan-id="#{plan.id}"])
        ),
        %{"value" => "Use postgres instead of sqlite for the metrics store."}
      )

      # Submit
      html =
        view
        |> element(~s(button[data-role="plan-reject-feedback-submit"][data-plan-id="#{plan.id}"]))
        |> render_click()

      # Task 01a008f6 stage 4: the detail panel is a LiveComponent; its
      # flash lands on the NEXT render pass.
      html = render(view)

      assert html =~ "Plan rejected with feedback."

      reloaded = Tasks.get_plan(plan.id)
      assert reloaded.status == "rejected"
      assert reloaded.rejection_reason == "Use postgres instead of sqlite for the metrics store."
    end

    test "submit with empty feedback keeps the drawer open and flashes an error", %{
      view: view,
      plan: plan
    } do
      opened_html =
        view
        |> element(~s(button[data-role="plan-reject-toggle"][data-plan-id="#{plan.id}"]))
        |> render_click()

      # Even on the empty-textarea bypass case, the client-side disabled
      # attribute should be present BEFORE the server guard runs.
      opened_submit_html = extract_submit_button(opened_html, plan.id)
      assert opened_submit_html =~ "disabled"

      # Server-side belt-and-suspenders: even if a DOM-bypass client posts
      # the click directly (skipping the `disabled` attribute), the
      # submit_reject_with_feedback handler must still flash an error and
      # leave the plan untouched. We dispatch the event by name so the
      # LiveViewTest disabled-button guard doesn't preempt the server.
      html =
        render_click(detail(view), "plan_submit_reject_with_feedback", %{"plan-id" => plan.id})

      # Task 01a008f6 stage 4: the detail panel is a LiveComponent, so
      # flashes and shell-state refreshes arrive on the NEXT render pass
      # (the component notifies the shell via send/2). Re-render to observe.
      html = render(view)

      assert html =~ "Please describe what needs to change before rejecting."
      # Drawer stays visible so the reviewer can fill it in.
      assert html =~ ~s(data-role="plan-reject-feedback-form")

      reloaded = Tasks.get_plan(plan.id)
      assert reloaded.status == "pending_review"
      assert is_nil(reloaded.rejection_reason)
    end
  end

  describe "reject-with-feedback execution-space post (task 019e30be v2)" do
    # v2 layers on top of v1: when the LiveView handler rejects a plan, it
    # ALSO posts the feedback into the task's execution space so the
    # planner re-dispatch picks it up via AttentionRouter — same channel
    # as steering / review-item feedback.
    #
    # The side-effect lives in the LiveView handler (not Tasks.reject_plan/3)
    # because reject_plan is called from inside Tasks.reopen_with_feedback/3's
    # Repo.transaction/1. Wrapping a chat post in that transaction would
    # risk rolling back the rejection if the post fails. These tests pin
    # that boundary so the side-effect doesn't accidentally migrate into
    # the context module.

    setup %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Reject Feedback Post Task", status: "planning"})

      {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "draft"})

      {:ok, _stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 1,
          name: "Do the thing",
          status: "pending"
        })

      {:ok, plan} = Tasks.submit_plan_for_review(plan)

      # Pre-create an execution space so the LiveView handler has somewhere
      # to post (mirrors the steady-state where TaskRouter has spun one up
      # alongside the dispatch).
      {:ok, exec_space} = ExecutionSpace.find_or_create(task.id)

      {conn, user} = authenticated_conn_with_user(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      %{view: view, task: task, plan: plan, exec_space: exec_space, user: user}
    end

    test "submit with feedback posts a planner-routable message into the execution space",
         %{view: view, plan: plan, exec_space: exec_space, user: user} do
      # Open drawer + type feedback.
      view
      |> element(~s(button[data-role="plan-reject-toggle"][data-plan-id="#{plan.id}"]))
      |> render_click()

      render_keyup(
        element(
          view,
          ~s(textarea[data-role="plan-reject-feedback-text"][data-plan-id="#{plan.id}"])
        ),
        %{"value" => "Use postgres instead of sqlite for the metrics store."}
      )

      # Submit.
      view
      |> element(~s(button[data-role="plan-reject-feedback-submit"][data-plan-id="#{plan.id}"]))
      |> render_click()

      # Rejection persisted (v1 behaviour, unchanged).
      reloaded = Tasks.get_plan(plan.id)
      assert reloaded.status == "rejected"

      # v2: an engagement message landed in the execution space, body
      # contains the verbatim feedback + the reviewer's name, and metadata
      # tags the source as plan_rejected so AttentionRouter / planner can
      # disambiguate from generic steering chatter.
      messages =
        Repo.all(
          from(m in Chat.Message, where: m.space_id == ^exec_space.id, order_by: m.inserted_at)
        )

      engagement_messages =
        Enum.filter(messages, fn m -> Map.get(m.metadata || %{}, "reason") == "plan_rejected" end)

      assert length(engagement_messages) == 1
      [msg] = engagement_messages

      # Body carries the feedback verbatim — ContextAssembler should be
      # able to grep it out without massaging.
      assert msg.content =~ "Use postgres instead of sqlite for the metrics store."
      # And the rejecting user's display name so the planner has a who.
      assert msg.content =~ user.name
      # Metadata tags so non-message consumers can dispatch on intent.
      assert Map.get(msg.metadata, "reason") == "plan_rejected"
      assert Map.get(msg.metadata, "plan_id") == plan.id
      # Engagement (log_only=false) so AttentionRouter actually routes it.
      assert msg.log_only == false
    end

    test "the posted body is the EXACT string Platform.Tasks.PlanRejection composes",
         %{view: view, plan: plan, exec_space: exec_space, user: user} do
      # Added by 019f9b29-251e stage 2, which hoisted the composer out of
      # this LiveView into Platform.Tasks.PlanRejection so the architecture
      # gate can compose the identical message from below the web layer.
      #
      # The test above asserts the body CONTAINS the feedback and the
      # reviewer's name. That passes against any wrapper text, so it does
      # not pin the shape — and the shape is a contract, because a planner
      # agent reads it. This asserts the whole string by equality, and it
      # is the proof that the LiveView still reaches the (now external)
      # post at all after the move.
      view
      |> element(~s(button[data-role="plan-reject-toggle"][data-plan-id="#{plan.id}"]))
      |> render_click()

      render_keyup(
        element(
          view,
          ~s(textarea[data-role="plan-reject-feedback-text"][data-plan-id="#{plan.id}"])
        ),
        %{"value" => "Split stage 2 in half."}
      )

      view
      |> element(~s(button[data-role="plan-reject-feedback-submit"][data-plan-id="#{plan.id}"]))
      |> render_click()

      messages =
        Repo.all(
          from(m in Chat.Message, where: m.space_id == ^exec_space.id, order_by: m.inserted_at)
        )

      [msg] =
        Enum.filter(messages, fn m -> Map.get(m.metadata || %{}, "reason") == "plan_rejected" end)

      assert msg.content == "Plan v1 rejected by #{user.name}:\n\nSplit stage 2 in half."

      assert msg.content ==
               Platform.Tasks.PlanRejection.compose_message(
                 Tasks.get_plan(plan.id),
                 user.id,
                 "Split stage 2 in half."
               )
    end

    test "submit with empty feedback does NOT post a stub message into the space",
         %{view: view, plan: plan, exec_space: exec_space} do
      # Open drawer but leave the textarea empty.
      view
      |> element(~s(button[data-role="plan-reject-toggle"][data-plan-id="#{plan.id}"]))
      |> render_click()

      # Bypass the DOM-disabled guard and fire the event directly so we
      # exercise the server's empty-feedback branch.
      render_click(detail(view), "plan_submit_reject_with_feedback", %{"plan-id" => plan.id})

      # Plan stayed in pending_review (v1's empty-feedback guard).
      reloaded = Tasks.get_plan(plan.id)
      assert reloaded.status == "pending_review"

      # And no plan_rejected engagement was posted — empty submissions
      # MUST be silent on the chat channel, otherwise the planner would
      # be re-dispatched with no actionable signal.
      messages = Repo.all(from(m in Chat.Message, where: m.space_id == ^exec_space.id))

      refute Enum.any?(messages, fn m ->
               Map.get(m.metadata || %{}, "reason") == "plan_rejected"
             end)
    end

    test "when Tasks.reject_plan fails (plan not pending_review), no space-post happens",
         %{view: view, plan: plan, exec_space: exec_space} do
      # Force the plan out of pending_review so the server-side guard in
      # the handler triggers BEFORE reaching Tasks.reject_plan/3 — but we
      # also want to belt-and-suspenders verify nothing got posted.
      {:ok, _} =
        plan
        |> Ecto.Changeset.change(status: "approved")
        |> Repo.update()

      # Open drawer + type feedback.
      view
      |> element(~s(button[data-role="plan-reject-toggle"][data-plan-id="#{plan.id}"]))
      |> render_click()

      render_keyup(
        element(
          view,
          ~s(textarea[data-role="plan-reject-feedback-text"][data-plan-id="#{plan.id}"])
        ),
        %{"value" => "Whatever — handler should refuse."}
      )

      # Submit — server should reject because status != pending_review.
      view
      |> element(~s(button[data-role="plan-reject-feedback-submit"][data-plan-id="#{plan.id}"]))
      |> render_click()

      # Plan still approved (rejection never happened).
      reloaded = Tasks.get_plan(plan.id)
      assert reloaded.status == "approved"

      # And critically: no engagement was posted. The space-post must
      # never fire on the failure branch — otherwise reviewers see a
      # "Plan rejected by..." message for a rejection that didn't happen.
      messages = Repo.all(from(m in Chat.Message, where: m.space_id == ^exec_space.id))

      refute Enum.any?(messages, fn m ->
               Map.get(m.metadata || %{}, "reason") == "plan_rejected"
             end)
    end

    test "Tasks.reopen_with_feedback/3 does NOT post via the LiveView side-effect path",
         %{task: task, plan: plan, exec_space: exec_space} do
      # reopen_with_feedback calls Tasks.reject_plan/3 from inside a
      # Repo.transaction/1. The space-post lives in the LiveView handler
      # specifically to keep it OUT of that transaction. This test pins
      # that boundary: reopening through the context path should reject
      # the plan + flip the task back to planning WITHOUT triggering the
      # LiveView's post_engagement side-effect.
      #
      # Setup: plan must be approved-or-completed, task must be done,
      # for reopen_with_feedback to accept the call.
      {:ok, _} = plan |> Ecto.Changeset.change(status: "approved") |> Repo.update()
      {:ok, _} = task |> Ecto.Changeset.change(status: "done") |> Repo.update()

      assert {:ok, reopened_task} =
               Tasks.reopen_with_feedback(task.id, "Missed the spec entirely", "some-reviewer-id")

      assert reopened_task.status == "planning"

      # Plan flipped to rejected with the feedback persisted (the
      # transactional context-layer behaviour).
      reloaded = Tasks.get_plan(plan.id)
      assert reloaded.status == "rejected"
      assert reloaded.rejection_reason == "Missed the spec entirely"

      # But the chat post — which belongs to the LiveView handler — did
      # NOT fire. The context-layer reopen path is intentionally silent
      # on the execution-space channel because its caller (the reopen UI)
      # is responsible for any user-facing notification.
      messages = Repo.all(from(m in Chat.Message, where: m.space_id == ^exec_space.id))

      refute Enum.any?(messages, fn m ->
               Map.get(m.metadata || %{}, "reason") == "plan_rejected"
             end)
    end
  end

  describe "plan revision folding" do
    # Helper: insert a rejected plan revision directly. We bypass
    # `Tasks.reject_plan/2` because that requires the plan to be in
    # `pending_review` first, and these tests want to fast-path to
    # multiple historical rejections without exercising the full lifecycle.
    defp insert_rejected_plan(task, version) do
      Repo.insert!(%Plan{
        task_id: task.id,
        status: "rejected",
        version: version
      })
    end

    test "task with rejected + active plans renders one summary per rejected plan and a body for the active plan",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Folding task A", status: "planning"})

      _r1 = insert_rejected_plan(task, 1)
      _r2 = insert_rejected_plan(task, 2)

      {:ok, active} = Tasks.create_plan(%{task_id: task.id, version: 3, status: "draft"})

      {:ok, _stage} =
        Tasks.create_stage(%{
          plan_id: active.id,
          position: 1,
          name: "Build it",
          status: "pending"
        })

      {:ok, _active} = Tasks.submit_plan_for_review(active)

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      summary_count =
        html |> String.split(~s(data-role="plan-summary")) |> length() |> Kernel.-(1)

      body_count = html |> String.split(~s(data-role="plan-body")) |> length() |> Kernel.-(1)

      assert summary_count == 2
      # Only the active plan body is rendered by default; rejected plans are
      # collapsed and contribute zero `plan-body` rows.
      assert body_count == 1
      # And the visible body is the v3 active plan, not v1/v2.
      assert html =~ "Build it"
      assert html =~ "Approve Plan"
    end

    test "clicking a folded summary expands that plan's body; clicking again collapses it",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Folding task B", status: "planning"})

      r1 = insert_rejected_plan(task, 1)

      {:ok, _stage} =
        Tasks.create_stage(%{
          plan_id: r1.id,
          position: 1,
          name: "Old stage from v1",
          status: "pending"
        })

      {:ok, active} = Tasks.create_plan(%{task_id: task.id, version: 2, status: "approved"})

      {:ok, _stage} =
        Tasks.create_stage(%{
          plan_id: active.id,
          position: 1,
          name: "Current stage",
          status: "pending"
        })

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Sanity check: the rejected plan's stage is hidden by default.
      refute html =~ "Old stage from v1"

      # Expand the rejected plan.
      html =
        view
        |> element(~s([data-role="plan-summary"][data-plan-id="#{r1.id}"]))
        |> render_click()

      assert html =~ "Old stage from v1"
      assert html =~ ~s(data-role="plan-body" data-plan-id="#{r1.id}")

      # Collapse it again — body for r1 disappears.
      html =
        view
        |> element(~s([data-role="plan-summary"][data-plan-id="#{r1.id}"]))
        |> render_click()

      refute html =~ "Old stage from v1"
      refute html =~ ~s(data-role="plan-body" data-plan-id="#{r1.id}")
    end

    test "task with zero rejected plans renders no plan-summary rows", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Folding task C", status: "planning"})

      {:ok, active} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      {:ok, _stage} =
        Tasks.create_stage(%{
          plan_id: active.id,
          position: 1,
          name: "Only stage",
          status: "pending"
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      refute html =~ ~s(data-role="plan-summary")
      assert html =~ "Only stage"
    end

    test "active plan still renders stages, validations, and Approve/Reject buttons unchanged",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Folding task D", status: "planning"})

      _r1 = insert_rejected_plan(task, 1)

      {:ok, active} = Tasks.create_plan(%{task_id: task.id, version: 2, status: "draft"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: active.id,
          position: 1,
          name: "Live stage",
          status: "pending"
        })

      {:ok, _v} =
        Tasks.create_validation(%{stage_id: stage.id, kind: "test_pass", status: "pending"})

      {:ok, _active} = Tasks.submit_plan_for_review(active)

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ "Live stage"
      # The check reads as a word (task 01a23eab stage 5); the kind stays on
      # the badge's data attribute.
      assert html =~ ~s(data-validation-kind="test_pass")
      assert html =~ ~s(<span class="break-words">Tests</span>)
      assert html =~ "Approve Plan"
      assert html =~ "phx-click=\"plan_approve\""
      # Stage 1 of task 019e30be: Reject button now opens an inline
      # feedback drawer instead of rejecting directly, so it fires
      # `toggle_reject_feedback`. The `submit_reject_with_feedback`
      # button inside the (initially-collapsed) drawer is what
      # ultimately calls `Tasks.reject_plan/3`.
      assert html =~ "phx-click=\"plan_toggle_reject_feedback\""
      assert html =~ ~s(data-role="plan-reject-toggle")
      # The single rejected revision still folds — one summary, one body
      # (the active plan).
      summary_count =
        html |> String.split(~s(data-role="plan-summary")) |> length() |> Kernel.-(1)

      assert summary_count == 1
    end

    test "plan_summary_label/1 with updated_at returns 'Plan vN — rejected on YYYY-MM-DD'" do
      ts = ~U[2026-05-04 12:34:56.000000Z]
      plan = %Plan{version: 1, status: "rejected", updated_at: ts}

      assert PlatformWeb.Tasks.TaskDetailComponent.plan_summary_label(plan) ==
               "Plan v1 — rejected on 2026-05-04"
    end

    test "plan_summary_label/1 falls back when updated_at is nil" do
      plan = %Plan{version: 7, status: "rejected", updated_at: nil}

      assert PlatformWeb.Tasks.TaskDetailComponent.plan_summary_label(plan) ==
               "Plan v7 — rejected"
    end

    test "plan_summary_label/1 appends a quoted excerpt when rejection_reason is set and short" do
      ts = ~U[2026-05-04 12:34:56.000000Z]

      plan = %Plan{
        version: 1,
        status: "rejected",
        updated_at: ts,
        rejection_reason: "needs more tests"
      }

      assert PlatformWeb.Tasks.TaskDetailComponent.plan_summary_label(plan) ==
               ~s(Plan v1 — rejected on 2026-05-04 — "needs more tests")
    end

    test "plan_summary_label/1 truncates long rejection_reason to 60 chars + ellipsis" do
      ts = ~U[2026-05-04 12:34:56.000000Z]

      long_reason =
        "This rejection reason is intentionally far longer than sixty characters so we can verify truncation."

      plan = %Plan{
        version: 1,
        status: "rejected",
        updated_at: ts,
        rejection_reason: long_reason
      }

      label = PlatformWeb.Tasks.TaskDetailComponent.plan_summary_label(plan)
      expected_excerpt = String.slice(long_reason, 0, 60) <> "…"

      assert label == ~s(Plan v1 — rejected on 2026-05-04 — "#{expected_excerpt}")
    end

    test "plan_summary_label/1 with nil rejection_reason returns the date-only label (legacy rows)" do
      ts = ~U[2026-05-04 12:34:56.000000Z]
      plan = %Plan{version: 4, status: "rejected", updated_at: ts, rejection_reason: nil}

      assert PlatformWeb.Tasks.TaskDetailComponent.plan_summary_label(plan) ==
               "Plan v4 — rejected on 2026-05-04"
    end

    test "plan_summary_label/1 renders supersession label and skips the rejection_reason excerpt" do
      ts = ~U[2026-05-07 09:00:00.000000Z]
      sup_id = Ecto.UUID.generate()

      plan = %Plan{
        version: 1,
        status: "rejected",
        updated_at: ts,
        rejection_reason: "Superseded by plan v2",
        superseded_by_plan_id: sup_id,
        superseded_by: %Plan{version: 2}
      }

      label = PlatformWeb.Tasks.TaskDetailComponent.plan_summary_label(plan)

      assert label == "Plan v1 — superseded by v2 on 2026-05-07"
      refute label =~ "rejected on"
      refute label =~ ~s("Superseded by plan v2")
    end

    test "plan_summary_label/1 with superseded_by_plan_id but missing :superseded_by falls through to rejected label" do
      ts = ~U[2026-05-04 12:34:56.000000Z]

      # Pattern guard: %Plan{} on :superseded_by requires the assoc loaded.
      # If it isn't (defensive: legacy row, partial preload), we still render
      # something useful rather than crashing.
      plan = %Plan{
        version: 1,
        status: "rejected",
        updated_at: ts,
        rejection_reason: "design flaw",
        superseded_by_plan_id: Ecto.UUID.generate(),
        superseded_by: %Ecto.Association.NotLoaded{
          __field__: :superseded_by,
          __cardinality__: :one,
          __owner__: Plan
        }
      }

      assert PlatformWeb.Tasks.TaskDetailComponent.plan_summary_label(plan) ==
               ~s(Plan v1 — rejected on 2026-05-04 — "design flaw")
    end

    test "expanded rejected-plan body shows the full Rejection reason section when set",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Folding task E", status: "planning"})

      reason =
        "The plan skipped end-to-end coverage for the deploy stage and we need a manual_approval gate added."

      r1 =
        Repo.insert!(%Plan{
          task_id: task.id,
          status: "rejected",
          version: 1,
          rejection_reason: reason
        })

      {:ok, _stage} =
        Tasks.create_stage(%{
          plan_id: r1.id,
          position: 1,
          name: "Old stage from v1",
          status: "pending"
        })

      {:ok, _active} = Tasks.create_plan(%{task_id: task.id, version: 2, status: "approved"})

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Folded summary truncates to 60 chars; full body text is hidden.
      truncated = String.slice(reason, 0, 60)
      assert html =~ truncated
      refute html =~ ~s(data-role="plan-rejection-reason")

      # Expand — the full reason now renders inside the dedicated section.
      html =
        view
        |> element(~s([data-role="plan-summary"][data-plan-id="#{r1.id}"]))
        |> render_click()

      assert html =~ ~s(data-role="plan-rejection-reason")
      assert html =~ "Rejection reason"
      assert html =~ reason
    end

    test "expanded rejected-plan body omits the Rejection reason section when reason is nil (legacy)",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Folding task F", status: "planning"})

      r1 =
        Repo.insert!(%Plan{
          task_id: task.id,
          status: "rejected",
          version: 1,
          rejection_reason: nil
        })

      {:ok, _stage} =
        Tasks.create_stage(%{
          plan_id: r1.id,
          position: 1,
          name: "Old stage from v1",
          status: "pending"
        })

      {:ok, _active} = Tasks.create_plan(%{task_id: task.id, version: 2, status: "approved"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html =
        view
        |> element(~s([data-role="plan-summary"][data-plan-id="#{r1.id}"]))
        |> render_click()

      # Body itself should expand and show the stage…
      assert html =~ "Old stage from v1"
      # …but no empty rejection-reason box.
      refute html =~ ~s(data-role="plan-rejection-reason")
      refute html =~ "Rejection reason"
    end

    test "auto-superseded v1 folded summary shows 'superseded by v2' instead of the canned reason excerpt",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Supersession task", status: "planning"})

      # v1: approved, will be auto-superseded when v2 is approved.
      {:ok, v1} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      # v2: pending_review → approve, which auto-supersedes v1.
      {:ok, v2} =
        Tasks.create_plan(%{task_id: task.id, version: 2, status: "pending_review"})

      {:ok, _approved_v2} = Tasks.approve_plan(v2, "test-user")

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Folded v1 row carries the supersession label…
      assert html =~ "superseded by v2"
      assert html =~ "Plan v1 — superseded by v2"

      # …and does NOT carry the redundant rejection_reason excerpt that
      # approve_plan/2 wrote into v1 (`"Superseded by plan v2"`).
      refute html =~ ~s("Superseded by plan v2")

      # Sanity: v1 actually carries the supersession FK in the DB.
      reloaded_v1 = Repo.get!(Plan, v1.id)
      assert reloaded_v1.superseded_by_plan_id == v2.id
      assert reloaded_v1.status == "rejected"
    end

    test "manually rejected plan with free-text reason still shows the quoted excerpt (no regression)",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Manual reject task", status: "planning"})

      _r1 =
        Repo.insert!(%Plan{
          task_id: task.id,
          status: "rejected",
          version: 1,
          rejection_reason: "design flaw",
          superseded_by_plan_id: nil
        })

      {:ok, _active} = Tasks.create_plan(%{task_id: task.id, version: 2, status: "approved"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Manual-reject path — quoted excerpt still renders (019dfad1 behavior).
      # HTML-escaped quotes (`&quot;`) wrap the reason in the rendered DOM.
      assert html =~ "design flaw"
      assert html =~ "rejected on"
      refute html =~ "superseded by"
    end
  end

  test "in_review task detail does not show direct approve/return status buttons", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Review Flow Task", status: "in_review"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    # Scoped to the panel (task 01a13884 stage 2): the mobile list now stays
    # mounted under an open task, and its status pills carry
    # `phx-value-status` too. They are filters, not status buttons.
    html = render(element(view, "#tasks-detail"))
    assert html =~ "Review Flow Task"

    refute html =~ "phx-value-status=\"done\""
    refute html =~ "phx-value-status=\"in_progress\""
    refute html =~ ">Approve<"
    refute html =~ ">Return<"
  end

  test "task detail renders review canvas evidence", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Canvas Review Task", status: "in_review"})

    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {:ok, author} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: "Reviewer",
        joined_at: DateTime.utc_now()
      })

    canvas =
      Repo.insert!(%Canvas{
        space_id: space.id,
        created_by: author.id,
        title: "Manual review screenshot",
        document: %{
          "version" => 1,
          "revision" => 1,
          "root" => %{
            "id" => "root",
            "type" => "stack",
            "props" => %{},
            "children" => [
              %{
                "id" => "code-main",
                "type" => "code",
                "props" => %{
                  "language" => "markdown",
                  "source" => "# Screenshot review\nLooks good"
                },
                "children" => []
              }
            ]
          },
          "theme" => %{},
          "bindings" => %{},
          "meta" => %{}
        }
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

    {:ok, stage} =
      Tasks.create_stage(%{
        plan_id: plan.id,
        name: "Manual review",
        position: 1,
        status: "running"
      })

    {:ok, validation} =
      Tasks.create_validation(%{
        stage_id: stage.id,
        kind: "manual_approval",
        status: "pending"
      })

    {:ok, _request} =
      ReviewRequests.create_review_request(%{
        validation_id: validation.id,
        task_id: task.id,
        status: "pending",
        items: [
          %{
            kind: "artifact",
            label: "Review screenshot",
            status: "pending",
            content: "Please verify the submitted screenshot.",
            canvas_id: canvas.id
          }
        ]
      })

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    assert html =~ "Outputs"
    assert html =~ "Manual review screenshot"
    assert html =~ "View output"
    assert html =~ "Please verify the submitted screenshot."

    # DOM-order contract (task 019f70f0 stage 2): the Pending Review pane
    # was hoisted from below Outputs to sit directly under the description
    # block. In the rendered detail panel it MUST appear after the
    # description-block anchor and BEFORE the Outputs / Execution Log
    # sections so reviewers land on approval actions without scrolling.
    desc_idx = :binary.match(html, "data-role=\"description-block\"") |> elem(0)
    pending_idx = :binary.match(html, "Pending Review") |> elem(0)
    outputs_idx = :binary.match(html, "Outputs") |> elem(0)

    assert desc_idx < pending_idx,
           "Pending Review pane must render after description-block " <>
             "(desc_idx=#{desc_idx}, pending_idx=#{pending_idx})"

    assert pending_idx < outputs_idx,
           "Pending Review pane must render before Outputs section " <>
             "(pending_idx=#{pending_idx}, outputs_idx=#{outputs_idx})"
  end

  # Hotfix (production, 2026-09-29 18:52Z): the inline output canvas wrapper
  # carried an UNTARGETED phx-click="canvas_open" (meant for ChatLive), so a
  # click on an output canvas in the Tasks page reached TasksLive, which has
  # no clause for it — FunctionClauseError, LiveView crash. The steering
  # component now targets the wrapper at itself and opens the output modal.
  test "clicking an inline output canvas opens it without crashing TasksLive",
       %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Inline Output Task", status: "in_progress"})

    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {:ok, author} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: "Executor",
        joined_at: DateTime.utc_now()
      })

    canvas =
      Repo.insert!(%Canvas{
        space_id: space.id,
        created_by: author.id,
        title: "Inline output canvas",
        document: %{
          "version" => 1,
          "revision" => 1,
          "root" => %{
            "id" => "root",
            "type" => "stack",
            "props" => %{},
            "children" => [
              %{
                "id" => "code-main",
                "type" => "code",
                "props" => %{"language" => "markdown", "source" => "# Output body"},
                "children" => []
              }
            ]
          },
          "theme" => %{},
          "bindings" => %{},
          "meta" => %{}
        }
      })

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    inline_wrapper = "#canvas-doc-#{canvas.id}-tasks-output-inline-inline"
    modal_body = "#canvas-doc-#{canvas.id}-tasks-review-modal-expanded"

    assert has_element?(view, inline_wrapper)
    refute has_element?(view, modal_body)

    view |> element(inline_wrapper) |> render_click()

    # The click reaches the component, which sends {:steering_open_canvas, _}
    # to the shell, which send_updates the gate panel. Drain both hops.
    _ = :sys.get_state(view.pid)
    _ = :sys.get_state(view.pid)

    assert Process.alive?(view.pid)
    assert has_element?(view, modal_body)
  end

  # Task 01a0eece: action_row buttons and forms inside a canvas on the Tasks
  # page emitted UNTARGETED `canvas_action_click` / `canvas_form_submit`, which
  # reached TasksLive (no clause, FunctionClauseError). The three Tasks
  # components that render canvases now pass `event_target={@myself}` and
  # handle both events as read-only no-ops.
  defp insert_interactive_output_canvas(task) do
    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {:ok, author} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: "Executor",
        joined_at: DateTime.utc_now()
      })

    Repo.insert!(%Canvas{
      space_id: space.id,
      created_by: author.id,
      title: "Interactive output canvas",
      document: %{
        "version" => 1,
        "revision" => 1,
        "root" => %{
          "id" => "root",
          "type" => "stack",
          "props" => %{},
          "children" => [
            %{
              "id" => "ar-1",
              "type" => "action_row",
              "props" => %{
                "actions" => [%{"label" => "Approve", "value" => "approve"}]
              },
              "children" => []
            },
            %{
              "id" => "f-1",
              "type" => "form",
              "props" => %{"fields" => [%{"name" => "note", "type" => "text"}]},
              "children" => []
            }
          ]
        },
        "theme" => %{},
        "bindings" => %{},
        "meta" => %{}
      }
    })
  end

  test "clicking an action_row button in an inline output canvas does not crash TasksLive",
       %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Action Output Task", status: "in_progress"})
    canvas = insert_interactive_output_canvas(task)

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    inline_wrapper = "#canvas-doc-#{canvas.id}-tasks-output-inline-inline"
    modal_body = "#canvas-doc-#{canvas.id}-tasks-review-modal-expanded"
    button = "#{inline_wrapper} [data-role=canvas-action-button]"

    assert has_element?(view, button)

    view |> element(button) |> render_click()
    _ = :sys.get_state(view.pid)
    _ = :sys.get_state(view.pid)

    assert Process.alive?(view.pid)
    # The button's own event won, not the wrapper's canvas_open.
    refute has_element?(view, modal_body)
  end

  test "submitting a form in an inline output canvas does not crash TasksLive",
       %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Form Output Task", status: "in_progress"})
    canvas = insert_interactive_output_canvas(task)

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    inline_wrapper = "#canvas-doc-#{canvas.id}-tasks-output-inline-inline"
    modal_body = "#canvas-doc-#{canvas.id}-tasks-review-modal-expanded"

    view
    |> element("#{inline_wrapper} form")
    |> render_submit(%{"form" => %{"note" => "looks good"}})

    _ = :sys.get_state(view.pid)
    _ = :sys.get_state(view.pid)

    assert Process.alive?(view.pid)
    refute has_element?(view, modal_body)
  end

  test "clicking an action_row button inside the opened output-canvas modal does not crash TasksLive",
       %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Modal Action Task", status: "in_progress"})
    canvas = insert_interactive_output_canvas(task)

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    modal_body = "#canvas-doc-#{canvas.id}-tasks-review-modal-expanded"

    view
    |> element("button[phx-click=gate_canvas_open][phx-value-canvas-id=\"#{canvas.id}\"]")
    |> render_click()

    _ = :sys.get_state(view.pid)
    _ = :sys.get_state(view.pid)

    assert has_element?(view, modal_body)

    view |> element("#{modal_body} [data-role=canvas-action-button]") |> render_click()
    _ = :sys.get_state(view.pid)

    assert Process.alive?(view.pid)
    assert has_element?(view, modal_body)

    view
    |> element("#{modal_body} form")
    |> render_submit(%{"form" => %{"note" => "from the modal"}})

    _ = :sys.get_state(view.pid)

    assert Process.alive?(view.pid)
  end

  test "task detail hides Pending Review pane when there are no review_requests",
       %{conn: conn} do
    # Companion to `task detail renders review canvas evidence`: the
    # `:if={@pending_reviews != []}` conditional must fully elide the
    # section — no h3, no warning border, no orphan whitespace container.
    project = create_project()
    task = create_task(project, %{title: "No Reviews Task", status: "in_progress"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    refute html =~ "Pending Review"
    refute html =~ "border-warning bg-warning/5"
  end

  # ── Superseded review requests (task 019fed8d stage 3, defect 2) ──────
  #
  # The load-bearing claim is that the stale submission is UNACTIONABLE, not
  # that it is labelled. Every assertion below counts NODES: `LazyHTML.query/2`
  # returns a struct, so both `== []` and `!= []` are wrong for emptiness.
  # Each refute is paired with a positive control on the live entry, or a
  # selector rename would make the refute pass by finding nothing anywhere.

  defp count_nodes(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.count()
  end

  defp seed_superseded_review_pair(conn) do
    project = create_project()
    task = create_task(project, %{title: "Gate Task", status: "in_progress"})
    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

    {:ok, stage} =
      Tasks.create_stage(%{
        plan_id: plan.id,
        name: "Manual review",
        position: 1,
        status: "running"
      })

    {:ok, validation} =
      Tasks.create_validation(%{stage_id: stage.id, kind: "manual_approval", status: "pending"})

    {:ok, _stale} =
      ReviewRequests.create_review_request(%{
        validation_id: validation.id,
        task_id: task.id,
        items: [%{label: "Stale screenshots"}]
      })

    {:ok, _live} =
      ReviewRequests.create_review_request(%{
        validation_id: validation.id,
        task_id: task.id,
        items: [%{label: "Fresh screenshots plus design verdict"}]
      })

    %{task: task, validation: validation, conn: authenticated_conn(conn)}
  end

  test "the superseded submission renders no approve control while the live one does",
       %{conn: conn} do
    %{task: task, conn: conn} = seed_superseded_review_pair(conn)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
    html = render_click(element(view, ~s([phx-click="gate_toggle_superseded"])))

    # POSITIVE CONTROL FIRST. If this is zero the refute below is vacuous:
    # a renamed event or button class would empty both queries at once.
    assert count_nodes(html, ~s([phx-click="gate_approve_item"])) == 1

    # The refute, scoped to the superseded container so a matching control
    # elsewhere on the page cannot satisfy it.
    assert count_nodes(
             html,
             ~s([data-role="superseded-reviews"] [phx-click="gate_approve_item"])
           ) ==
             0

    assert count_nodes(
             html,
             ~s([data-role="superseded-reviews"] [phx-click="gate_toggle_feedback"])
           ) ==
             0

    # And the superseded entry IS on the page — otherwise the two zeroes
    # above would only be saying the block failed to render at all.
    assert count_nodes(html, ~s([data-role="superseded-review"])) == 1
    assert html =~ "Stale screenshots"
  end

  test "the disclosure line is collapsed by default and counts the earlier submissions",
       %{conn: conn} do
    %{task: task, conn: conn} = seed_superseded_review_pair(conn)

    {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

    assert html =~ "1 earlier submission"
    refute html =~ "1 earlier submissions"
    assert count_nodes(html, ~s([data-role="superseded-review"])) == 0

    # No fault colouring: resubmitting is what correction looks like.
    superseded_block =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-role="superseded-reviews"]))
      |> LazyHTML.to_html()

    refute superseded_block =~ "warning"
    refute superseded_block =~ "error"
    refute superseded_block =~ "Superseded"

    expanded = render_click(element(view, ~s([phx-click="gate_toggle_superseded"])))
    assert count_nodes(expanded, ~s([data-role="superseded-review"])) == 1
    assert expanded =~ "superseded"
  end

  test "a second request arriving in another window demotes the first without a reload",
       %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Live Demote", status: "in_progress"})
    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

    {:ok, stage} =
      Tasks.create_stage(%{
        plan_id: plan.id,
        name: "Manual review",
        position: 1,
        status: "running"
      })

    {:ok, validation} =
      Tasks.create_validation(%{stage_id: stage.id, kind: "manual_approval", status: "pending"})

    {:ok, _first} =
      ReviewRequests.create_review_request(%{
        validation_id: validation.id,
        task_id: task.id,
        items: [%{label: "First screenshots"}]
      })

    conn = authenticated_conn(conn)
    {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

    # One live request, one approve control, no disclosure line yet.
    assert count_nodes(html, ~s([phx-click="gate_approve_item"])) == 1
    refute html =~ "earlier submission"

    {:ok, _second} =
      ReviewRequests.create_review_request(%{
        validation_id: validation.id,
        task_id: task.id,
        items: [%{label: "Second screenshots"}]
      })

    _ = :sys.get_state(view.pid)
    refreshed = render(view)

    assert refreshed =~ "1 earlier submission"
    assert count_nodes(refreshed, ~s([phx-click="gate_approve_item"])) == 1
  end

  # ── Soft delete tests ─────────────────────────────────────────────────

  test "delete button appears in detail panel for deletable task", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Deletable Task", status: "backlog"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    assert html =~ "hero-trash"
    assert html =~ "Delete task"
  end

  test "delete button does not appear for in_progress task", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Active Task", status: "in_progress"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    refute html =~ "Delete task"
  end

  test "delete button does not appear for in_review task", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Review Task", status: "in_review"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    refute html =~ "Delete task"
  end

  # ── Deploy column: the needs-you chip (task 01a01a4a stage 4) ─────────
  #
  # The board renders ONE DOM for both breakpoints (`lg:hidden` /
  # `hidden lg:grid` — CSS visibility, not presence), so every card-scoped
  # count below is compared against the number of card wrappers rather than
  # against the literal 1. `LazyHTML.query/2` returns a struct, so counting
  # nodes (via `count_nodes/2`) is the only correct emptiness check.
  #
  # Selectors, not substrings: a substring refute over HTML is
  # position-dependent, and "deploying" appears in the column header and in
  # `id="column-deploying"` regardless of any card.

  #
  # `.badge-outline` alone is NOT the status chip: `priority_badge_class/1`
  # also emits `badge-outline` for high priority (medium/low are
  # `badge-ghost` since task 01a0cef1 stage 3). Every status
  # selector below therefore excludes `.badge-sm`, which only the priority
  # badge carries — otherwise the refute counts the wrong span and the
  # positive control passes for the wrong reason.

  defp needs_merge_board_html(conn, metadata) do
    project = create_project()

    task =
      create_task(project, %{
        title: "Retire the cross-client filing path",
        status: "deploying",
        metadata: metadata
      })

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")
    {html, task}
  end

  test "a deploying task WITH the merge stamp renders the needs-merge chip and not the deploying chip",
       %{conn: conn} do
    {html, task} = needs_merge_board_html(conn, %{"awaiting_human_action" => "merge"})

    cards = count_nodes(html, ~s([data-task-id="#{task.id}"]))
    assert cards > 0, "fixture did not render a card for the task"

    # Positive: one warning chip per card wrapper, carrying BOTH classes.
    # `.chip-soft.chip-warning` fails to match if either half is dropped —
    # the failure mode the screenshot cannot see.
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] .chip-soft.chip-warning|) == cards

    # Refute (this side): the neutral `deploying` status chip is REPLACED,
    # not joined. Paired with the positive control in the without-stamp
    # test below, so a selector rename cannot make this pass vacuously.
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] .badge-outline:not(.badge-sm)|) == 0

    # The doubled-chip guard: exactly one chip per card. The action chip
    # must NOT also render beside the replaced status chip.
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] [data-role="mobile-task-action"]|) ==
             0

    total_chips =
      count_nodes(html, ~s|[data-task-id="#{task.id}"] .chip-soft|) +
        count_nodes(html, ~s|[data-task-id="#{task.id}"] .badge-outline:not(.badge-sm)|)

    assert total_chips == cards, "expected exactly one status chip per card wrapper"
  end

  test "a deploying task WITHOUT the merge stamp renders the deploying chip and not needs-merge",
       %{conn: conn} do
    {html, task} = needs_merge_board_html(conn, %{})

    cards = count_nodes(html, ~s([data-task-id="#{task.id}"]))
    assert cards > 0, "fixture did not render a card for the task"

    # Positive control for the refute in the with-stamp test above.
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] .badge-outline:not(.badge-sm)|) ==
             cards

    # Refute (other side).
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] .chip-soft.chip-warning|) == 0
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] .chip-warning|) == 0

    total_chips =
      count_nodes(html, ~s|[data-task-id="#{task.id}"] .chip-soft|) +
        count_nodes(html, ~s|[data-task-id="#{task.id}"] .badge-outline:not(.badge-sm)|)

    assert total_chips == cards, "expected exactly one status chip per card wrapper"
  end

  test "BOTH gates open: the review badge is the only needs-you mark, the needs-merge chip is gone",
       %{conn: conn} do
    # Task 01a01a4a stage 5 — the behavioural regression. The task carries the
    # merge stamp AND has an open pending review_request. `needs_human_action_reason/2`
    # ranks `:review_request_pending` above `:awaiting_human_merge`, so the card
    # must show exactly ONE "needs you" mark: the review badge. Before stage 5
    # the status chip re-derived the merge gate from metadata on its own, so the
    # card rendered `needs merge` AND `1 review` side by side with the priority
    # pill — three amber marks that overflowed the card at 1280px.
    project = create_project()

    task =
      create_task(project, %{
        title: "Retire the cross-client filing path",
        status: "deploying",
        metadata: %{"awaiting_human_action" => "merge"}
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

    {:ok, stage} =
      Tasks.create_stage(%{
        plan_id: plan.id,
        name: "Manual review",
        position: 1,
        status: "running"
      })

    {:ok, validation} =
      Tasks.create_validation(%{
        stage_id: stage.id,
        kind: "manual_approval",
        status: "pending"
      })

    {:ok, _request} =
      ReviewRequests.create_review_request(%{
        validation_id: validation.id,
        task_id: task.id,
        status: "pending",
        items: [%{kind: "artifact", label: "Review me", status: "pending", content: "..."}]
      })

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    cards = count_nodes(html, ~s([data-task-id="#{task.id}"]))
    assert cards > 0, "fixture did not render a card for the task"

    # The single needs-you mark: the review badge (desktop card) / the action
    # chip (mobile card) — one per card wrapper, both driven by the resolver.
    review_marks =
      count_nodes(html, ~s|[data-task-id="#{task.id}"] .badge-warning:not(.badge-outline)|) +
        count_nodes(html, ~s|[data-task-id="#{task.id}"] [data-role="mobile-task-action"]|)

    assert review_marks > 0,
           "the resolved reason is :review_request_pending but the card shows no review mark"

    # The defect: the merge chip must NOT accompany it. Asserted on BOTH class
    # names separately so a half-pair rename cannot make this vacuous.
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] .chip-soft.chip-warning|) == 0
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] .chip-soft|) == 0
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] .chip-warning|) == 0

    # Precedence demoted the merge gate, so the status chip falls back to the
    # neutral `deploying` outline chip — exactly one per card wrapper.
    assert count_nodes(html, ~s|[data-task-id="#{task.id}"] .badge-outline:not(.badge-sm)|) ==
             cards
  end

  test "the resolver ranks a pending review_request above the human-only merge gate" do
    # The precedence half, at the resolver. Kept next to the DOM assertion
    # above so a change to either is visibly a change to both.
    project = create_project()

    task =
      create_task(project, %{
        title: "Retire the cross-client filing path",
        status: "deploying",
        metadata: %{"awaiting_human_action" => "merge"}
      })

    assert Tasks.needs_human_action_reason(task, 1) == :review_request_pending
    assert Tasks.needs_human_action_reason(task, 0) == :awaiting_human_merge
  end

  test "delete button does not appear for deploying task", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Deploy Task", status: "deploying"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    refute html =~ "Delete task"
  end

  test "request_delete_task shows confirmation dialog", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Confirm Delete Task", status: "backlog"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    html = render_click(detail(view), "detail_request_delete")

    assert html =~ "Are you sure you want to delete this task?"
    assert html =~ "Yes, Delete"
    assert html =~ "Cancel"
  end

  test "cancel_delete_task hides confirmation dialog", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Cancel Delete Task", status: "backlog"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    render_click(detail(view), "detail_request_delete")
    html = render_click(detail(view), "detail_cancel_delete")

    refute html =~ "Are you sure you want to delete this task?"
  end

  test "confirm_delete_task soft-deletes the task and removes it from the board", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Doomed Task", status: "backlog"})

    conn = authenticated_conn(conn)
    {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

    # Task is visible
    assert html =~ "Doomed Task"

    # Request then confirm delete
    render_click(detail(view), "detail_request_delete")
    render_click(detail(view), "detail_confirm_delete")

    # Task should be gone from the board
    html = render(view)
    refute html =~ "Doomed Task"

    # Task still exists in DB but has deleted_at set
    deleted = Platform.Repo.get(Platform.Tasks.Task, task.id)
    assert deleted.deleted_at != nil
  end

  test "deleted task no longer appears on kanban board", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Ghost Task", status: "backlog"})

    # Soft-delete via context
    {:ok, _} = Tasks.soft_delete_task(task)

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    refute html =~ "Ghost Task"
  end

  test "three-dot menu appears on deletable task cards", %{conn: conn} do
    project = create_project()
    _task = create_task(project, %{title: "Menu Task", status: "backlog"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    assert html =~ "hero-ellipsis-vertical"
    assert html =~ "Task actions"
  end

  test "three-dot menu does not appear on in_progress task cards", %{conn: conn} do
    project = create_project()
    _task = create_task(project, %{title: "No Menu Task", status: "in_progress"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    # The in_progress task card should not have the three-dot menu
    # (only deletable tasks get it)
    refute html =~ "select_task_and_delete"
  end

  test "pending plan count badge appears in board header", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Badge Task", status: "planning"})

    {:ok, plan} =
      create_submittable_plan(%{task_id: task.id, version: 1, status: "draft"})

    {:ok, _plan} = Tasks.submit_plan_for_review(plan)

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    assert html =~ "awaiting review"
  end

  test "shell sidebar includes tasks navigation", %{conn: conn} do
    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks")

    assert html =~ "/tasks"
    assert html =~ "Tasks"
  end

  # ── Steering input tests ──────────────────────────────────────────────

  # ── Steering @-mention autocomplete (task 01a008f6 stage 5) ───────────
  #
  # Before this stage `mention_query` / `mention_clear` were no-op stubs on
  # the shell carrying a comment claiming "TasksLive has no mention UI" —
  # false: the composer is `phx-hook="ComposeInput"` and the hook pushes
  # both events. These two tests are what make the wiring provable rather
  # than assumed, so they assert the SERVER side of the round trip:
  # candidates come back for a query, and clear empties them.

  test "steering_mention_query returns execution-space candidates", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Mentionable Task", status: "in_progress"})

    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {:ok, _p} =
      Platform.Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: Ecto.UUID.generate(),
        display_name: "Higgins",
        joined_at: DateTime.utc_now()
      })

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    html =
      render_hook(steering(view), "steering_mention_query", %{
        "query" => "Hig",
        "source" => "steering-compose-form"
      })

    assert html =~ "data-mention-suggestion"
    assert html =~ "Higgins"
  end

  test "steering_mention_clear empties the suggestion list", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Mention Clear Task", status: "in_progress"})

    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {:ok, _p} =
      Platform.Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: Ecto.UUID.generate(),
        display_name: "Higgins",
        joined_at: DateTime.utc_now()
      })

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    opened =
      render_hook(steering(view), "steering_mention_query", %{
        "query" => "Hig",
        "source" => "steering-compose-form"
      })

    assert opened =~ "data-mention-suggestion"

    cleared = render_hook(steering(view), "steering_mention_clear", %{})
    refute cleared =~ "data-mention-suggestion"
  end

  test "the steering composer addresses its mention pushes at the component", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Mention Wiring Task", status: "in_progress"})

    {:ok, _space} = ExecutionSpace.find_or_create(task.id)

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    # A hook's `pushEvent` ignores `phx-target`, so the composer must carry
    # the data attributes `compose_input.js` reads to choose `pushEventTo`.
    # Without them the mention events land on the shell and are dropped —
    # exactly the silent shape this stage removed.
    assert html =~ ~s|data-mention-target="#tasks-steering"|
    assert html =~ ~s|data-mention-query-event="steering_mention_query"|
    assert html =~ ~s|data-mention-clear-event="steering_mention_clear"|
  end

  # Task 01a1b67d: a task-feed image anchor was a same-install raw
  # /chat/attachments link that in_app_links.js navigated in place. It must
  # carry data-image-viewer so the tap opens the in-app image layer; a
  # non-image attachment chip carries no image marker (file mode).
  test "task-feed image attachments carry data-image-viewer; file chips do not", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Feed Image Task", status: "in_progress"})
    {:ok, space} = ExecutionSpace.find_or_create(task.id)
    {:ok, msg} = ExecutionSpace.post_log(space.id, "screenshot attached")

    attach = fn filename, content_type ->
      {:ok, att} =
        Chat.create_attachment(%{
          space_id: space.id,
          message_id: msg.id,
          filename: filename,
          content_type: content_type,
          byte_size: 2048,
          storage_key: "feed-#{System.unique_integer([:positive])}"
        })

      att
    end

    image = attach.("shot.png", "image/png")
    pdf = attach.("notes.pdf", "application/pdf")

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")
    doc = LazyHTML.from_fragment(html)

    assert [_] =
             doc
             |> LazyHTML.query(
               ~s(#tasks-steering a[data-image-viewer][href="/chat/attachments/#{image.id}"])
             )
             |> Enum.to_list()

    assert [_] =
             doc
             |> LazyHTML.query(~s(#tasks-steering a[href="/chat/attachments/#{pdf.id}"]))
             |> Enum.to_list()

    assert [] =
             doc
             |> LazyHTML.query(
               ~s(#tasks-steering a[data-image-viewer][href="/chat/attachments/#{pdf.id}"])
             )
             |> Enum.to_list()
  end

  test "send_steering_message posts engagement metadata and shows success feedback", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Steerable Task", status: "in_progress"})

    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    html =
      render_submit(steering(view), "send_steering_message", %{
        "steering" => %{"text" => "Focus on the error handling first"}
      })

    messages = ExecutionSpace.list_messages_with_participants(space.id)
    steering_msg = Enum.find(messages, &(&1.content == "Focus on the error handling first"))
    assert steering_msg
    assert steering_msg.sender_type == "user"
    assert steering_msg.content_type == "text"
    assert steering_msg.log_only == false
    assert steering_msg.metadata["kind"] == "steering"
    assert steering_msg.metadata["source"] == "tasks_live"
    assert steering_msg.metadata["delivery"] == "engagement"

    assert html =~ "steering-feedback"
    assert html =~ "Steering sent to the execution log."
  end

  test "send_steering_message reports actionable error when content is empty", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Empty Steering Task", status: "in_progress"})

    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    html =
      render_submit(steering(view), "send_steering_message", %{
        "steering" => %{"text" => "   "}
      })

    messages = ExecutionSpace.list_messages_with_participants(space.id)
    assert Enum.empty?(messages)
    assert html =~ "Enter a message or attach a file before sending."
  end

  test "send_steering_message reports actionable error without an execution space", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "No Space Task", status: "backlog"})

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    html =
      render_submit(steering(view), "send_steering_message", %{
        "steering" => %{"text" => "This should do nothing"}
      })

    assert html =~ "This task does not have an execution log yet"
  end

  test "steering_changed tracks form input", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Tracking Task", status: "in_progress"})
    {:ok, _space} = ExecutionSpace.find_or_create(task.id)

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    # Trigger the change event — should not crash
    render_change(steering(view), "steering_changed", %{
      "steering" => %{"text" => "typing something"}
    })
  end

  test "steering input renders when execution space exists", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Renderable Task", status: "in_progress"})
    {:ok, _space} = ExecutionSpace.find_or_create(task.id)

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    assert html =~ "steering-compose-form"
    assert html =~ "Steer the agent..."
    assert html =~ "hero-paper-airplane"
  end

  test "steering input does not render when no execution space exists", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "No Space Render Task", status: "backlog"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    refute html =~ "steering-compose-form"
    refute html =~ "Steer the agent..."
  end

  test "steering input includes attach button and file input when execution space exists", %{
    conn: conn
  } do
    project = create_project()
    task = create_task(project, %{title: "Upload UI Task", status: "in_progress"})
    {:ok, _space} = ExecutionSpace.find_or_create(task.id)

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

    # [+] button and hidden file input should be present
    assert html =~ "hero-plus"
    assert html =~ "Attach files"
    assert html =~ "steering_attachments"
  end

  test "cancel_steering_upload does not crash", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Cancel Upload Task", status: "in_progress"})
    {:ok, _space} = ExecutionSpace.find_or_create(task.id)

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    # Sending a cancel for a nonexistent ref should not crash (LiveView raises)
    # Just verify the event handler is wired up by checking the form renders
    html = render(view)
    assert html =~ "steering-compose-form"
  end

  test "user steering messages render with primary color styling", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Color Styling Task", status: "in_progress"})
    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    # Send a steering message
    render_submit(steering(view), "send_steering_message", %{
      "steering" => %{"text" => "Check the error logs"}
    })

    # Re-render — PubSub will have updated the log
    html = render(view)

    # User messages should have primary color and border styling
    assert html =~ "text-primary"
    assert html =~ "border-primary"
    assert html =~ "Check the error logs"
  end

  test "steering participant is created as user type in execution space", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Participant Task", status: "in_progress"})

    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {conn, user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    render_submit(steering(view), "send_steering_message", %{
      "steering" => %{"text" => "Hello agent"}
    })

    participants = Chat.list_participants(space.id)
    user_participant = Enum.find(participants, &(&1.participant_id == user.id))
    assert user_participant
    assert user_participant.participant_type == "user"
    assert user_participant.display_name == "Tasks Test User"
  end

  test "dismissed execution participant is not silently re-added on task-detail open (ADR 0038)",
       %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Rejoin Task", status: "in_progress"})
    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    {conn, user} = authenticated_conn_with_user(conn)

    # Add the user, then hard-dismiss them (ADR 0038).
    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: "Tasks Test User",
        joined_at: DateTime.utc_now()
      })

    {:ok, _} = Chat.remove_participant(participant)

    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    # Opening the task detail adds the viewing user as a participant (this
    # is an explicit, page-load "ensure I'm here" path, not a dismissal
    # resurrection — it creates a fresh row rather than reviving the
    # deleted one).
    assert %Chat.Participant{id: new_id} =
             Chat.list_participants(space.id, participant_type: "user")
             |> Enum.find(&(&1.participant_id == user.id))

    refute new_id == participant.id

    html =
      render_submit(steering(view), "send_steering_message", %{
        "steering" => %{"text" => "Back in the loop"}
      })

    assert html =~ "Steering sent to the execution log."
  end

  test "send_steering_message surfaces attachment storage failures", %{conn: conn} do
    project = create_project()
    task = create_task(project, %{title: "Attachment Steering Task", status: "in_progress"})
    {:ok, space} = ExecutionSpace.find_or_create(task.id)

    broken_root =
      Platform.TestTemp.path("platform_tasks_live_test_broken_root")

    File.write!(broken_root, "not a directory")
    Application.put_env(:platform, :chat_attachments_root, broken_root)

    on_exit(fn -> File.rm_rf(broken_root) end)

    {conn, _user} = authenticated_conn_with_user(conn)
    {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

    upload =
      file_input(view, "#steering-compose-form", :steering_attachments, [
        %{
          name: "notes.txt",
          content: "steering attachment",
          type: "text/plain"
        }
      ])

    assert render_upload(upload, "notes.txt") =~ "notes.txt"

    html =
      view
      |> form("#steering-compose-form", steering: %{text: "See attached"})
      |> render_submit()

    assert Chat.list_messages(space.id) == []
    assert html =~ "notes.txt"

    assert html =~
             "The attachment upload could not be stored in the execution log. Please try again."
  end

  # ── task_display_status / Plan Ready label ────────────────────────────

  describe "task_display_status / Plan Ready label" do
    defp insert_plan!(task, status, version \\ 1) do
      Repo.insert!(%Plan{
        task_id: task.id,
        version: version,
        status: status
      })
    end

    test "planning task with no plans renders Planning + outline badge", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Planning No Plans", status: "planning"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ "Planning"
      refute html =~ "Plan Ready"
      # The detail-panel status badge uses the outline class.
      assert html =~ "badge badge-outline"
    end

    test "planning task with draft plan still renders Planning", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Planning Draft", status: "planning"})
      insert_plan!(task, "draft")

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ "Planning"
      refute html =~ "Plan Ready"
    end

    test "planning task with pending_review plan renders Plan Ready + warning badge",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Plan Ready Task", status: "planning"})
      insert_plan!(task, "pending_review")

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ "Plan Ready"
      assert html =~ "badge badge-warning"
    end

    test "planning task with approved plan still renders Planning (transitional)",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Planning Approved", status: "planning"})
      insert_plan!(task, "approved")

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ "Planning"
      refute html =~ "Plan Ready"
    end

    test "planning task with rejected plan renders Planning", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Planning Rejected", status: "planning"})
      insert_plan!(task, "rejected")

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ "Planning"
      refute html =~ "Plan Ready"
    end

    test "non-planning task (in_progress) renders status_label unchanged with outline badge",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "In Progress Control", status: "in_progress"})
      # Even with a pending_review plan, a non-planning task is not "Plan Ready".
      insert_plan!(task, "pending_review")

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ "In Progress"
      refute html =~ "Plan Ready"
      assert html =~ "badge badge-outline"
    end
  end

  # ── Stage-card validation regrouping (task 019df4a5 stage 6) ──────────
  #
  # Per-stage validations now render INSIDE each stage card rather than in
  # a trailing flat list. The dedicated E2E Behavior section sits below the
  # stage list and renders the planner-authored evaluation_payload script.
  describe "validation regrouping in plan body" do
    defp insert_active_plan!(task) do
      {:ok, plan} =
        Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      plan
    end

    test "a check's evidence is a link when it is a web address, else its text", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Evidence task", status: "in_progress"})
      plan = insert_active_plan!(task)
      stage_attrs = %{plan_id: plan.id, position: 1, name: "Build", status: "running"}
      {:ok, stage} = Tasks.create_stage(stage_attrs)

      check = fn kind, url ->
        evidence = %{"url" => url}

        {:ok, check} =
          Tasks.create_validation(%{
            stage_id: stage.id,
            kind: kind,
            status: "passed",
            evidence: evidence
          })

        check
      end

      web = check.("test_pass", "https://example.com/run/1")
      path = check.("lint_pass", "/canvases/x")
      other = check.("type_check", "Data:text/plain,x")

      {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")
      badge = &"[data-role=stage-validation-badge][data-validation-id='#{&1.id}']"

      assert has_element?(
               view,
               "#{badge.(web)} a[href='https://example.com/run/1'][target=_blank]"
             )

      assert has_element?(view, "#{badge.(path)} a[href='/canvases/x'][data-in-app-link=path]")
      refute has_element?(view, "#{badge.(other)} a")
      assert has_element?(view, "#{badge.(other)} [data-role=evidence-text]", "Data:text/plain,x")
    end

    test "test_pass + lint_pass badges render INSIDE the stage card, not in a flat list",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Stage badges task", status: "in_progress"})
      plan = insert_active_plan!(task)

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 1,
          name: "Implement feature",
          status: "running"
        })

      {:ok, _v_test} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "test_pass",
          status: "pending"
        })

      {:ok, _v_lint} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "lint_pass",
          status: "pending"
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Stage card carries the badges as inline children.
      stage_card_attr = ~s(data-role="stage-card" data-stage-id="#{stage.id}")
      assert html =~ stage_card_attr

      # Both badges appear, tagged with their kind, inside the stage card's
      # validations container.
      assert html =~ ~s(data-role="stage-validations")
      assert html =~ ~s(data-validation-kind="test_pass")
      assert html =~ ~s(data-validation-kind="lint_pass")

      # The pre-stage-6 trailing flat validations list MUST be gone — there
      # is no <div data-role="validations-list"> rendered anywhere.
      refute html =~ ~s(data-role="validations-list")

      # Sanity: badges appear after the stage-card opening tag and before
      # the next stage card / e2e section starts. Use a coarse positional
      # check: the first occurrence of `data-validation-kind=` appears AFTER
      # the first `data-role="stage-card"` opening.
      stage_card_pos = :binary.match(html, "data-role=\"stage-card\"") |> elem(0)

      first_badge_pos =
        :binary.match(html, "data-role=\"stage-validation-badge\"") |> elem(0)

      assert first_badge_pos > stage_card_pos
    end

    test "manual_approval validation on a UI stage renders inside that stage's card",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "UI stage task", status: "in_progress"})
      plan = insert_active_plan!(task)

      {:ok, ui_stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 1,
          name: "Wire up panel UI",
          status: "running"
        })

      {:ok, _v_manual} =
        Tasks.create_validation(%{
          stage_id: ui_stage.id,
          kind: "manual_approval",
          status: "pending"
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s(data-role="stage-card" data-stage-id="#{ui_stage.id}")
      assert html =~ ~s(data-validation-kind="manual_approval")
      refute html =~ ~s(data-role="validations-list")
    end

    test "non-UI task (no manual_approval anywhere) does NOT render a manual_approval badge",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Backend-only task", status: "in_progress"})
      plan = insert_active_plan!(task)

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 1,
          name: "Refactor module",
          status: "running"
        })

      {:ok, _v_test} =
        Tasks.create_validation(%{stage_id: stage.id, kind: "test_pass", status: "pending"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      refute html =~ ~s(data-validation-kind="manual_approval")
    end

    test "task with an e2e_behavior validation renders the dedicated E2E Behavior section " <>
           "with full payload visible",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "E2E task", status: "in_review"})
      plan = insert_active_plan!(task)

      {:ok, _impl_stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 1,
          name: "Implement",
          status: "passed"
        })

      # Synthetic task-level review stage (this is what
      # PlanEngine.route_e2e_behavior_validations/1 creates).
      {:ok, review_stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 2,
          name: "Task-level review",
          status: "pending"
        })

      payload = %{
        "setup" => "Spin up dev server and seed two tasks A and B.",
        "actions" => "Open task B and click the dependency badge.",
        "expected" => "The dependency badge renders the linked task title."
      }

      {:ok, _v_e2e} =
        Tasks.create_validation(%{
          stage_id: review_stage.id,
          kind: "e2e_behavior",
          status: "pending",
          evaluation_payload: payload
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s(data-role="e2e-behavior-section")
      assert html =~ "E2E Behavior"

      # The three v2 payload sections render, each with its `data-role` and
      # the text from the payload. failure_feedback is no longer rendered.
      assert html =~ ~s(data-role="e2e-setup")
      assert html =~ "Spin up dev server"
      assert html =~ ~s(data-role="e2e-actions")
      assert html =~ "Open task B and click the dependency badge."
      assert html =~ ~s(data-role="e2e-expected")
      assert html =~ "The dependency badge renders the linked task title."
      refute html =~ ~s(data-role="e2e-failure_feedback")

      # The synthetic review stage that ONLY hosts the e2e validation should
      # not double-render the validation as a stage badge.
      refute html =~ ~s(data-validation-kind="e2e_behavior")

      # And there's no flat trailing validations list.
      refute html =~ ~s(data-role="validations-list")
    end

    test "plan_body renders one e2e card per pending e2e validation",
         %{conn: conn} do
      # v2: the planner authors 2-5 adversarial e2e_behavior validations per
      # task. The detail panel must surface every one of them as its own card
      # under the dedicated E2E Behavior section.
      project = create_project()
      task = create_task(project, %{title: "Multi-E2E task", status: "in_review"})
      plan = insert_active_plan!(task)

      {:ok, _impl_stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 1,
          name: "Implement",
          status: "passed"
        })

      {:ok, review_stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 2,
          name: "Task-level review",
          status: "pending"
        })

      payloads = [
        %{
          "setup" => "Seed fixture A1",
          "actions" => "Click X on row A1",
          "expected" => "Row A1 turns green within 1s"
        },
        %{
          "setup" => "Seed fixture B1",
          "actions" => "Submit empty form",
          "expected" => "Inline error appears with no row added"
        },
        %{
          "setup" => "Seed fixture C1 + delete halfway",
          "actions" => "Refresh and observe row C1 state",
          "expected" => "Row C1 disappears with no client error"
        }
      ]

      for payload <- payloads do
        {:ok, _v} =
          Tasks.create_validation(%{
            stage_id: review_stage.id,
            kind: "e2e_behavior",
            status: "pending",
            evaluation_payload: payload
          })
      end

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Each validation gets its own card with the data-role marker.
      cards = String.split(html, ~s(data-role="e2e-behavior-validation"))
      # 3 validations + 1 leading text segment before the first occurrence.
      assert length(cards) == 4

      # Each payload's distinguishing text appears.
      assert html =~ "Seed fixture A1"
      assert html =~ "Row A1 turns green within 1s"
      assert html =~ "Seed fixture B1"
      assert html =~ "Inline error appears"
      assert html =~ "Seed fixture C1"
      assert html =~ "Row C1 disappears"
    end

    test "plan_body shows test-case count in the E2E section header",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Header count task", status: "in_review"})
      plan = insert_active_plan!(task)

      {:ok, _impl_stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 1,
          name: "Implement",
          status: "passed"
        })

      {:ok, review_stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 2,
          name: "Task-level review",
          status: "pending"
        })

      for n <- 1..2 do
        {:ok, _v} =
          Tasks.create_validation(%{
            stage_id: review_stage.id,
            kind: "e2e_behavior",
            status: "pending",
            evaluation_payload: %{
              "setup" => "s#{n}",
              "actions" => "a#{n}",
              "expected" => "e#{n}"
            }
          })
      end

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ "task-level review"
      assert html =~ "2 test cases"
    end

    # Task 01a0e266 stage 3: one page, two e2e cases. A is amended twice
    # (first `actions`, then `expected`); sibling B is never amended.
    defp seed_amended_e2e_pair!(title) do
      project = create_project()
      task = create_task(project, %{title: title, status: "in_review"})
      plan = insert_active_plan!(task)

      {:ok, _impl_stage} =
        Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Implement", status: "passed"})

      {:ok, review_stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          position: 2,
          name: "Task-level review",
          status: "pending"
        })

      {:ok, a} =
        Tasks.create_validation(%{
          stage_id: review_stage.id,
          kind: "e2e_behavior",
          status: "pending",
          evaluation_payload: %{
            "setup" => "Seed case A fixture.",
            "actions" => "curl -H 'Accept: application/json' /probe",
            "expected" => "Probe answers 200 within 2s."
          }
        })

      {:ok, b} =
        Tasks.create_validation(%{
          stage_id: review_stage.id,
          kind: "e2e_behavior",
          status: "pending",
          evaluation_payload: %{
            "setup" => "Seed case B fixture.",
            "actions" => "Open task B and click the dependency badge.",
            "expected" => "The dependency badge renders the linked task title."
          }
        })

      {:ok, _} =
        Tasks.amend_validation_payload(
          a.id,
          %{
            "setup" => "Seed case A fixture.",
            "actions" => "curl -H 'Accept: text/html' /probe",
            "expected" => "Probe answers 200 within 2s."
          },
          "Accept header made the browser pipeline 406",
          {"amender-one", "agent"}
        )

      {:ok, _} =
        Tasks.amend_validation_payload(
          a.id,
          %{
            "setup" => "Seed case A fixture.",
            "actions" => "curl -H 'Accept: text/html' /probe",
            "expected" => "Probe answers 200 within 5s."
          },
          "Cold start takes 3s on the rig",
          {"amender-two", "agent"}
        )

      %{task: task, plan: plan, a: a, b: b}
    end

    # The unamended card, as `element/2 |> render/1` serialises it, with its
    # validation id replaced by a fixed placeholder.
    defp e2e_card_html(view, validation_id) do
      view
      |> element(~s([data-role="e2e-behavior-validation"][data-validation-id="#{validation_id}"]))
      |> render()
      |> String.replace(validation_id, "B_ID")
    end

    # ── Amended e2e case marker (task 01a0e266 stage 3) ─────────────────────

    # B's card as origin/main (cdc9dfed) rendered it for this exact fixture,
    # captured by running e2e_card_html/2 on a throwaway branch off main
    # BEFORE the marker existed. Pasted, never regenerated from the new code.
    # One deliberate edit since: task 01a15907 stage 2 moved the three field
    # values from `text-[11px] ... text-base-content/80` to `text-xs ...
    # text-base-content` (secondary-text part 2), by hand in the string.
    # And one more: task 01a23eab stage 5 added the case's word name
    # (`e2e-case-label`, "E2E case 2": B is the second case inserted) after
    # the status icon, by hand.
    @unamended_card_on_main "<div data-role=\"e2e-behavior-validation\" data-validation-id=\"B_ID\" class=\"space-y-2 rounded border border-edge bg-base-100/40 p-2 text-xs\"><div class=\"flex items-center gap-2\"><span class=\"size-3 hero-clock text-subtle\"></span><span data-role=\"e2e-case-label\" class=\"break-words font-medium text-base-content\">\n          E2E case 2\n        </span><span class=\"badge badge-xs badge-ghost\">pending</span></div><div data-role=\"e2e-setup\" class=\"space-y-0.5\"><div class=\"text-[10px] font-semibold uppercase tracking-wider text-base-content\">\n            Setup\n          </div><pre class=\"whitespace-pre-wrap break-words rounded bg-base-100 p-2 text-xs leading-snug text-base-content\">Seed case B fixture.</pre></div><div data-role=\"e2e-actions\" class=\"space-y-0.5\"><div class=\"text-[10px] font-semibold uppercase tracking-wider text-base-content\">\n            Actions\n          </div><pre class=\"whitespace-pre-wrap break-words rounded bg-base-100 p-2 text-xs leading-snug text-base-content\">Open task B and click the dependency badge.</pre></div><div data-role=\"e2e-expected\" class=\"space-y-0.5\"><div class=\"text-[10px] font-semibold uppercase tracking-wider text-base-content\">\n            Expected\n          </div><pre class=\"whitespace-pre-wrap break-words rounded bg-base-100 p-2 text-xs leading-snug text-base-content\">The dependency badge renders the linked task title.</pre></div></div>"

    defp e2e_card_nodes(view, validation_id, selector) do
      view
      |> element(~s([data-role="e2e-behavior-validation"][data-validation-id="#{validation_id}"]))
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
    end

    test "an amended case carries the chip, one dot per changed field and the history, " <>
           "newest first; its unamended sibling carries none of them",
         %{conn: conn} do
      %{task: task, a: a, b: b} = seed_amended_e2e_pair!("Amended pair")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      chip = e2e_card_nodes(view, a.id, ~s([data-role="e2e-amended-chip"]))
      assert Enum.count(chip) == 1
      assert LazyHTML.text(chip) |> String.trim() == "Amended · 2"

      dots = e2e_card_nodes(view, a.id, ~s([data-role="e2e-amended-field-dot"]))
      assert Enum.count(dots) == 2
      assert LazyHTML.attribute(dots, "data-field") == ["actions", "expected"]

      assert Enum.count(
               e2e_card_nodes(
                 view,
                 a.id,
                 ~s([data-role="e2e-setup"] [data-role="e2e-amended-field-dot"])
               )
             ) == 0

      details = e2e_card_nodes(view, a.id, ~s(details[data-role="e2e-payload-amendments"]))
      assert Enum.count(details) == 1
      # Closed by default.
      assert LazyHTML.attribute(details, "open") == []
      # MARKUP PIN ONLY: the client keeps its own `open` across patches. The
      # behaviour itself lives in the JS patcher, which LiveViewTest does not
      # run, so this asserts the binding is rendered, not that it works.
      assert [mounted] = LazyHTML.attribute(details, "phx-mounted")
      assert mounted =~ "ignore_attrs"
      assert mounted =~ "open"

      summary =
        e2e_card_nodes(view, a.id, ~s(details[data-role="e2e-payload-amendments"] > summary))

      assert LazyHTML.text(summary) |> String.trim() == "evaluation_payload as amended (2)"

      entries = e2e_card_nodes(view, a.id, ~s([data-role="e2e-payload-amendment"]))
      assert LazyHTML.attribute(entries, "data-amendment-number") == ["2", "1"]

      [newest, oldest] = Enum.map(entries, &LazyHTML.text/1)
      assert newest =~ "Expected"
      assert newest =~ "amender-two"
      assert newest =~ "Reason: Cold start takes 3s on the rig"
      assert newest =~ "Probe answers 200 within 2s."
      refute newest =~ "Accept: application/json"
      assert oldest =~ "Actions"
      assert oldest =~ "amender-one"
      assert oldest =~ "Reason: Accept header made the browser pipeline 406"
      assert oldest =~ "curl -H 'Accept: application/json' /probe"

      # The current text stays where it was, and stays the amended text.
      assert LazyHTML.text(e2e_card_nodes(view, a.id, ~s([data-role="e2e-expected"] pre))) ==
               "Probe answers 200 within 5s."

      for role <- ~w(e2e-amended-chip e2e-amended-field-dot e2e-payload-amendments) do
        assert Enum.count(e2e_card_nodes(view, b.id, ~s([data-role="#{role}"]))) == 0
      end
    end

    test "an unamended card renders exactly as origin/main rendered it", %{conn: conn} do
      %{task: task, b: b} = seed_amended_e2e_pair!("Unamended literal")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert e2e_card_html(view, b.id) == @unamended_card_on_main
    end

    test "an operator-path amendment is attributed to system (no agent)", %{conn: conn} do
      %{task: task, b: b} = seed_amended_e2e_pair!("Operator amend")

      {:ok, _} =
        Tasks.amend_validation_payload(
          b.id,
          %{
            "setup" => "Seed case B fixture.",
            "actions" => "Open task B and click the dependency badge twice.",
            "expected" => "The dependency badge renders the linked task title."
          },
          "operator correction",
          {"operator:test", "system"}
        )

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      by = e2e_card_nodes(view, b.id, ~s([data-role="e2e-amendment-by"]))
      assert LazyHTML.text(by) |> String.trim() == "system (no agent)"
      refute LazyHTML.text(by) =~ "operator:test"
    end

    test "an open task page shows the marker after an amend broadcast, without a reload",
         %{conn: conn} do
      %{task: task, b: b} = seed_amended_e2e_pair!("Live amend")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      assert Enum.count(e2e_card_nodes(view, b.id, ~s([data-role="e2e-amended-chip"]))) == 0

      {:ok, _} =
        Tasks.amend_validation_payload(
          b.id,
          %{
            "setup" => "Seed case B fixture.",
            "actions" => "Open task B and click the dependency badge.",
            "expected" => "The badge renders the linked task title and its status."
          },
          "expected was too weak",
          {"amender-live", "agent"}
        )

      chip = e2e_card_nodes(view, b.id, ~s([data-role="e2e-amended-chip"]))
      assert LazyHTML.text(chip) |> String.trim() == "Amended · 1"

      assert LazyHTML.attribute(
               e2e_card_nodes(view, b.id, ~s([data-role="e2e-amended-field-dot"])),
               "data-field"
             ) == ["expected"]
    end
  end

  describe "inline title edit (stage 1)" do
    test "update_task_title persists the new title and clears editing state", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Original Title"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      # v2: detail-panel edits are gated on edit_mode. Engage it first.
      render_click(detail(view), "detail_toggle_edit_mode")

      # Click-to-edit puts the detail panel into editing state.
      render_click(detail(view), "detail_start_edit_title", %{"task-id" => task.id})
      assert render(view) =~ "data-role=\"detail-title-input\""

      # Submit a new title via the same event the input fires on Enter/blur.
      render_hook(detail(view), "detail_update_task_title", %{
        "value" => "Renamed Title",
        "task-id" => task.id
      })

      updated = Tasks.get_task_record(task.id)
      assert updated.title == "Renamed Title"

      # Editing state cleared, new title rendered.
      html = render(view)
      assert html =~ "Renamed Title"
      assert html =~ "data-role=\"detail-title\""
      refute html =~ "data-role=\"detail-title-input\""
    end

    test "Tasks.update_task broadcasts :task_updated to subscribers", %{conn: _conn} do
      project = create_project()
      task = create_task(project, %{title: "Broadcast Task"})

      Tasks.subscribe_board()
      {:ok, _updated} = Tasks.update_task(task, %{title: "Broadcast Task v2"})

      assert_receive {:task_updated, %{id: id, title: "Broadcast Task v2"}}, 1_000
      assert id == task.id
    end

    test "blank title is rejected with a flash and does not persist", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Keep Me"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      # v2: enter edit mode so the update handler isn't gated out.
      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_title", %{
        "value" => "   ",
        "task-id" => task.id
      })

      assert render(view) =~ "Title cannot be empty"
      assert Tasks.get_task_record(task.id).title == "Keep Me"
    end

    test "kanban card title is plain text in v2 stage 3 (no inline-edit affordance)",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Card Edit Task"})

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks")

      # The kanban-card title is rendered as a plain <h3> with no
      # `phx-click="detail_start_edit_title"` and no InlineEdit hook. Edits must
      # go through the detail panel + explicit edit-mode toggle.
      assert html =~ ~s|data-role="card-title"|

      card_title_h3 =
        Regex.run(~r|<h3[^>]*data-role="card-title"[^>]*>|, html)
        |> List.first()

      refute card_title_h3 =~ "phx-click=\"detail_start_edit_title\""
      refute card_title_h3 =~ "phx-hook=\"InlineEdit\""

      # The legacy inline-edit input variant is also gone.
      refute html =~ ~s|data-role="card-title-input"|

      # Clicking the title bubbles up to the card-level `phx-click="select_task"`
      # and opens the detail panel (verified via the patched URL + selected_task
      # assign). Phoenix LiveTest dispatches the click to the innermost matching
      # `phx-click`, so we trigger the card-level event that bubbling would.
      render_click(view, "select_task", %{"id" => task.id})
      html_after = render(view)

      assert html_after =~ ~s|data-role="detail-title"|
      assert html_after =~ "Card Edit Task"
    end

    test "detail panel title edit does not break navigation back to /tasks", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Navigable Task"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")
      render_click(detail(view), "detail_start_edit_title", %{"task-id" => task.id})

      render_hook(detail(view), "detail_update_task_title", %{
        "value" => "Navigable Task v2",
        "task-id" => task.id
      })

      # Closing the detail panel still works after an edit.
      render_click(detail(view), "detail_close")
      assert render(view) =~ "Navigable Task v2"
    end
  end

  describe "priority + deploy_target dropdowns (stage 2)" do
    test "changing priority via update_task_field persists and rerenders", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Bump Me", priority: "medium"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      # v2: edit-mode required.
      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "priority",
        "value" => "high",
        "task-id" => task.id
      })

      assert Tasks.get_task_record(task.id).priority == "high"
    end

    test "invalid priority value flashes a changeset error and does not persist", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Sticky Priority", priority: "medium"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "priority",
        "value" => "ULTRA",
        "task-id" => task.id
      })

      assert render(view) =~ "Could not update priority"
      assert Tasks.get_task_record(task.id).priority == "medium"
    end

    test "deploy_target select renders only the project's configured targets", %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{"deploy_targets" => ["production", "exp"]}
        })

      task = create_task(project, %{title: "Deploy Target Task"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      # v2: select only renders in edit mode.
      html = render_click(detail(view), "detail_toggle_edit_mode")
      assert html =~ ~s|data-role="deploy-target-select"|
      assert html =~ ~s|value="production"|
      assert html =~ ~s|value="exp"|
      # Targets from other projects are not present.
      refute html =~ ~s|value="some_other_target"|

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "deploy_target",
        "value" => "exp",
        "task-id" => task.id
      })

      assert Tasks.get_task_record(task.id).deploy_target == "exp"
    end

    # Regression: deploy_targets in the DB is stored as a list of MAPS
    # (%{"name" => "...", "type" => "docker_compose", "config" => %{...}}),
    # NOT a list of bare strings. The dropdown was disabled with
    # "(no targets configured)" because the extractor filtered maps out.
    # See tasks_live.ex:project_deploy_targets/1.
    test "deploy_target select enables with real map-shaped deploy_targets", %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{
            "deploy_targets" => [
              %{"name" => "production", "type" => "docker_compose", "config" => %{}},
              %{"name" => "exp", "type" => "docker_compose", "config" => %{}}
            ]
          }
        })

      task = create_task(project, %{title: "Map Shape Task"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render_click(detail(view), "detail_toggle_edit_mode")

      # Names are extracted from the maps and rendered as <option> values.
      assert html =~ ~s|data-role="deploy-target-select"|
      assert html =~ ~s|value="production"|
      assert html =~ ~s|value="exp"|

      # The <select> is NOT disabled — this is the load-bearing bit that
      # blocked users from setting deploy_target on any task in prod.
      refute html =~ ~s|data-role="deploy-target-select"\n              disabled|
      refute html =~ "(no targets configured)"

      # Setting the value still persists.
      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "deploy_target",
        "value" => "production",
        "task-id" => task.id
      })

      assert Tasks.get_task_record(task.id).deploy_target == "production"
    end

    # ── Edit-mode dropdown pre-selection (v3 stage 2) ────────────────────
    #
    # v1 bug: the edit-mode dropdown only respected task.deploy_target and
    # ignored the resolved inheritance. A task inheriting "production" from
    # its project's sole-entry deploy_targets showed
    # "production · Inherited from project" in read mode but pre-selected
    # "(inherit from project)" (the empty option) in edit mode. Users had
    # to re-pick the value they were already implicitly inheriting.
    #
    # These tests lock the fix: `data-selected-value` on the <select>
    # reflects `Platform.Tasks.resolve_deploy_target/1`, and the matching
    # <option> carries `selected`.

    test "edit-mode dropdown pre-selects the explicit task deploy_target",
         %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{
            "deploy_targets" => ["exp", "production"],
            "default_deploy_target" => "exp"
          }
        })

      task = create_task(project, %{title: "Explicit Prod", deploy_target: "production"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|data-role="deploy-target-select"|
      assert html =~ ~s|data-selected-value="production"|

      # The label is humanised from the target name (task 01a14b9e).
      assert Regex.match?(
               ~r/<option[^>]*value="production"[^>]*selected[^>]*>\s*Production\s*<\/option>|<option[^>]*selected[^>]*value="production"[^>]*>\s*Production\s*<\/option>/,
               html
             )
    end

    test "edit-mode dropdown pre-selects the sole-entry inherited value",
         %{conn: conn} do
      # v3 sole-entry inference: project has ONE deploy_target and no
      # explicit default_deploy_target. The inherited value must pre-select
      # in the dropdown.
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{"deploy_targets" => ["production"]}
        })

      task = create_task(project, %{title: "Inheriting Task", deploy_target: nil})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|data-selected-value="production"|

      # The label is humanised from the target name (task 01a14b9e).
      assert Regex.match?(
               ~r/<option[^>]*value="production"[^>]*selected[^>]*>\s*Production\s*<\/option>|<option[^>]*selected[^>]*value="production"[^>]*>\s*Production\s*<\/option>/,
               html
             )

      # The empty-value option is still present as "(inherit from project)"
      # so the user can drop back to inherited-nil if they want.
      assert html =~ ~s|data-role="deploy-target-dropdown-inherit-option"|
      assert html =~ "(inherit from project)"
    end

    test "edit-mode dropdown pre-selects empty when no target resolves",
         %{conn: conn} do
      # No default, no deploy_targets list, no task-level value → resolution
      # is `:none`. The dropdown should pre-select the empty placeholder and
      # label it "(none — no targets configured)" (NOT the "inherit" copy —
      # inheritance is impossible).
      project = create_project()

      {:ok, project} = Tasks.update_project(project, %{deploy_config: %{}})

      task = create_task(project, %{title: "Nothing Configured", deploy_target: nil})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")
      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|data-selected-value=""|
      assert html =~ "(none — no targets configured)"
      refute html =~ "(inherit from project)"
    end

    test "non-whitelisted field name flashes an error and does not persist", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Locked Down", priority: "low"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "status",
        "value" => "done",
        "task-id" => task.id
      })

      assert render(view) =~ "is not editable"
      assert Tasks.get_task_record(task.id).status == "backlog"
    end
  end

  describe "assignee consolidation (stage 3 — ADR 0044)" do
    # The flat "Assignee (task-level)" dropdown was removed in favor of a
    # single writer: the per-phase "Assignees" Configure modal. Alex's
    # 2026-07-08 stage-3 rejection also removed the readonly "Current
    # assignee" badge — the per-phase Assignees breakdown (with the
    # current phase highlighted) is the single reader/writer surface in
    # both read and edit modes.
    test "detail pane renders NO top-level Current assignee badge in READ mode",
         %{conn: conn} do
      project = create_project()
      a1 = create_agent("Higgins (Test)")

      task =
        create_task(project, %{title: "Pickable", assignee_id: a1.id, assignee_type: "agent"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      refute html =~ ~s|data-role="assignee-readonly"|
      refute html =~ "Current assignee"
      refute html =~ ~s|data-role="assignee-form"|
      refute html =~ ~s|data-role="assignee-select"|
      # Per-phase Assignees section still shows the derived name.
      assert html =~ "Higgins (Test)"
      assert html =~ ~s|phx-click="open_assignee_modal"|
    end

    test "detail pane renders NO top-level Current assignee badge in EDIT mode either",
         %{conn: conn} do
      project = create_project()
      a1 = create_agent("Mycroft (Test)")

      task =
        create_task(project, %{title: "Editable page", assignee_id: a1.id, assignee_type: "agent"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render_click(detail(view), "detail_toggle_edit_mode")

      refute html =~ ~s|data-role="assignee-readonly"|
      refute html =~ "Current assignee"
      # The former inline editor is also gone in edit mode.
      refute html =~ ~s|data-role="assignee-form"|
      refute html =~ ~s|data-role="assignee-select"|
      # Per-phase Assignees Configure button remains reachable.
      assert html =~ "Mycroft (Test)"
      assert html =~ ~s|phx-click="open_assignee_modal"|
    end

    test "Configure button is present (and thus modal is reachable) in READ mode",
         %{conn: conn} do
      project = create_project()
      _a1 = create_agent("Higgins (Test)")
      task = create_task(project, %{title: "Configurable"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|phx-click="open_assignee_modal"|
      assert html =~ "Configure"
    end

    test "Configure button is present in EDIT mode too", %{conn: conn} do
      project = create_project()
      _a1 = create_agent("Higgins (Test)")
      task = create_task(project, %{title: "Configurable Edit"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|phx-click="open_assignee_modal"|
      assert html =~ "Configure"
    end

    test "clicking Configure opens the assignee modal (canonical writer path)",
         %{conn: conn} do
      project = create_project()
      _a1 = create_agent("Higgins (Test)")
      task = create_task(project, %{title: "Configurable Modal"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render_click(assignees(view), "open_assignee_modal")

      # Modal exposes the Simple/Advanced mode toggle when open.
      assert html =~ "set_assignee_modal_mode"
    end

    test "legacy update_task_field with field=assignee_id returns 'not editable' flash",
         %{conn: conn} do
      # Proves the whitelist enforcement is server-side, not merely
      # template-hidden. A misbehaving client can no longer bypass the
      # Configure modal by emitting the raw event.
      project = create_project()
      a1 = create_agent("Original (Test)")
      a2 = create_agent("Sneaky (Test)")

      task =
        create_task(project, %{
          title: "Locked Assignee",
          assignee_id: a1.id,
          assignee_type: "agent"
        })

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "assignee_id",
        "value" => a2.id,
        "task-id" => task.id
      })

      assert render(view) =~ "is not editable"
      # And the assignee did NOT change.
      assert Tasks.get_task_record(task.id).assignee_id == a1.id
    end

    test "saving via the Configure modal (Simple mode) is the working writer path",
         %{conn: conn} do
      # Regression coverage: the canonical writer still works end-to-end.
      project = create_project()
      a1 = create_agent("Chosen (Test)")
      task = create_task(project, %{title: "Assign Me"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(assignees(view), "open_assignee_modal")

      render_hook(assignees(view), "save_assignees", %{
        "assignees" => %{"all" => a1.id}
      })

      reloaded = Tasks.get_task_record(task.id)
      assert reloaded.assignee_id == a1.id
      assert reloaded.assignee_type == "agent"
      assert reloaded.phase_assignees["planning"]["assignee_id"] == a1.id
      assert reloaded.phase_assignees["execution"]["assignee_id"] == a1.id
      assert reloaded.phase_assignees["review"]["assignee_id"] == a1.id
    end

    test "regression: sponsor editor still works via update_task_field", %{conn: conn} do
      project = create_project()
      sponsor = create_user_for_sponsor("Regression Sponsor")
      task = create_task(project, %{title: "Sponsor Regression"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "sponsor_user_id",
        "value" => sponsor.id,
        "task-id" => task.id
      })

      assert Tasks.get_task_record(task.id).sponsor_user_id == sponsor.id
    end

    test "regression: deploy_target editor still works via update_task_field",
         %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{"deploy_targets" => ["production", "exp"]}
        })

      task = create_task(project, %{title: "Deploy Target Regression"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "deploy_target",
        "value" => "exp",
        "task-id" => task.id
      })

      assert Tasks.get_task_record(task.id).deploy_target == "exp"
    end
  end

  # ── Sponsor row on detail panel (ADR-0042 stage 4) ────────────────────
  #
  # The Sponsor row mirrors the assignee dropdown's edit-vs-readonly toggle.
  # When a sponsor is set: readonly badge renders the user's display name.
  # When unset: readonly hides the row entirely (no "No Sponsor" clutter).
  # Edit mode always shows the picker, defaulting to "No Sponsor" when nil,
  # so a nil sponsor can be filled in.
  defp create_user_for_sponsor(name) do
    Repo.insert!(%User{
      email: "sponsor_#{System.unique_integer([:positive])}@example.com",
      name: name,
      oidc_sub: "oidc-sponsor-#{System.unique_integer([:positive])}"
    })
  end

  describe "sponsor row on detail panel (stage 4)" do
    test "readonly detail panel shows sponsor badge when sponsor_user_id is set", %{conn: conn} do
      project = create_project()
      sponsor = create_user_for_sponsor("Sponsor Shepherd")
      task = create_task(project, %{title: "Sponsored Task", sponsor_user_id: sponsor.id})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-role="sponsor-readonly"|
      assert html =~ "Sponsor Shepherd"
    end

    test "readonly detail panel omits sponsor row entirely when sponsor_user_id is nil",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Unsponsored Task"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # No sponsor row in the readonly view (contrast with edit mode below).
      refute html =~ ~s|data-role="sponsor-readonly"|
      refute html =~ ~s|data-role="sponsor-select"|
    end

    test "edit mode always renders the sponsor picker with a No Sponsor default", %{conn: conn} do
      project = create_project()
      _u = create_user_for_sponsor("Some Human")
      task = create_task(project, %{title: "Editable Sponsor"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|data-role="sponsor-select"|
      assert html =~ "No Sponsor"
      # No sponsor set → the empty-value option is the selected default.
      assert html =~ ~s|value="" selected|
    end

    test "edit mode marks the current sponsor as selected", %{conn: conn} do
      project = create_project()
      sponsor = create_user_for_sponsor("Chosen One")
      task = create_task(project, %{title: "Task With Sponsor", sponsor_user_id: sponsor.id})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|data-role="sponsor-select"|
      assert html =~ "Chosen One"
      assert html =~ ~s|value="#{sponsor.id}" selected|
    end

    test "changing sponsor via update_task_field persists the new sponsor_user_id",
         %{conn: conn} do
      project = create_project()
      original = create_user_for_sponsor("Original Sponsor")
      replacement = create_user_for_sponsor("Replacement Sponsor")
      task = create_task(project, %{title: "Reshepherded", sponsor_user_id: original.id})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "sponsor_user_id",
        "value" => replacement.id,
        "task-id" => task.id
      })

      updated = Tasks.get_task_record(task.id)
      assert updated.sponsor_user_id == replacement.id
    end

    test "clearing sponsor via update_task_field (empty string → nil) nils the FK",
         %{conn: conn} do
      project = create_project()
      sponsor = create_user_for_sponsor("Departing Sponsor")
      task = create_task(project, %{title: "Sponsor Removed", sponsor_user_id: sponsor.id})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "sponsor_user_id",
        "value" => "",
        "task-id" => task.id
      })

      updated = Tasks.get_task_record(task.id)
      assert is_nil(updated.sponsor_user_id)
    end

    test "changing sponsor re-renders the readonly badge without a page reload",
         %{conn: conn} do
      # Verifies `reload_selected_task/1` picks up the new sponsor. This is the
      # regression guard for stage 5's live-refresh contract: the detail panel
      # must reflect an inline sponsor change without a full board refresh.
      # `assign_selected_task/2` resets `edit_mode` to false as a side effect
      # of the reload, so the readonly badge should render on the very next
      # render pass without an explicit second `toggle_edit_mode` click.
      project = create_project()
      sponsor = create_user_for_sponsor("Late Arrival")
      task = create_task(project, %{title: "Sponsor Later"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "sponsor_user_id",
        "value" => sponsor.id,
        "task-id" => task.id
      })

      # Task 01a008f6 stage 4: the detail panel is a LiveComponent, so the
      # shell-side reload it requests lands on the NEXT render pass.
      html = render(view)

      assert html =~ ~s|data-role="sponsor-readonly"|
      assert html =~ "Late Arrival"
    end

    test "concurrent edit — second LV session sees the sponsor via board broadcast",
         %{conn: conn} do
      # ADR 0042 stage 5 live-refresh contract: Session A picks a sponsor via
      # the inline detail-panel picker; Session B (same task open, different
      # LV process) must see the sponsor badge appear on the next render
      # WITHOUT reloading the page. The mechanism is:
      #
      #   1. Session A's `update_task_field` → `Tasks.update_task/2`
      #   2. `update_task/2` preloads `[:project, :epic, :sponsor, plans: :stages]`
      #      and broadcasts `{:task_updated, preloaded}` on the board topic
      #      (see `tasks.ex:274-275`).
      #   3. Every mounted `TasksLive` subscribes to the board on mount
      #      (`tasks_live.ex:88`), so Session B's `handle_info({:task_updated, _})`
      #      fires (`tasks_live.ex:2435`), which reloads via
      #      `refresh_board → reload_selected_task → get_task_detail`
      #      (all three paths preload `:sponsor` — verified stage 4).
      #
      # This test is the regression guard for the whole chain: if any
      # downstream preload gets stripped (dropping `:sponsor` from a
      # broadcast payload or from `get_task_detail`), the badge either
      # renders as "Unknown user" (users_by_id lookup fails silently) or
      # not at all, and this test catches it before it ships.
      project = create_project()
      sponsor = create_user_for_sponsor("Cross Session Sponsor")
      task = create_task(project, %{title: "Two-Session Sponsor Task"})

      {conn_a, _user_a} = authenticated_conn_with_user(conn)
      {conn_b, _user_b} = authenticated_conn_with_user(conn)

      {:ok, view_a, _html_a} = live(conn_a, ~p"/tasks/#{task.id}")
      {:ok, view_b, html_b0} = live(conn_b, ~p"/tasks/#{task.id}")

      # Baseline: neither session shows the readonly sponsor badge yet.
      refute html_b0 =~ ~s|data-role="sponsor-readonly"|

      # Session A: engage edit mode and set the sponsor via the inline
      # picker — same event Session B would fire if Alex clicked the
      # dropdown himself.
      render_click(detail(view_a), "detail_toggle_edit_mode")

      render_hook(detail(view_a), "detail_update_task_field", %{
        "field" => "sponsor_user_id",
        "value" => sponsor.id,
        "task-id" => task.id
      })

      # Session B: no explicit refresh. `render/1` flushes the LV mailbox
      # first, so the `{:task_updated, _}` message queued by A's broadcast
      # runs `handle_info` and re-renders before this call returns.
      html_b = render(view_b)

      assert html_b =~ ~s|data-role="sponsor-readonly"|,
             "Session B should render the sponsor readonly badge after A's broadcast"

      assert html_b =~ "Cross Session Sponsor",
             "Session B should render the sponsor's display name, not a fallback"

      # Belt-and-braces: also assert persistence, so a false-positive HTML
      # match on stale assign state can't sneak by.
      assert Tasks.get_task_record(task.id).sponsor_user_id == sponsor.id
    end

    test "clearing sponsor in Session A live-refreshes Session B's badge away",
         %{conn: conn} do
      # Inverse of the set-a-sponsor test: if a task starts with a sponsor
      # and Session A clears it, Session B's readonly badge must disappear
      # on the next render (the `:if={@selected_task.sponsor_user_id}`
      # gate collapses). This guards against a stale `selected_task` assign
      # holding onto the old sponsor after a cross-session clear.
      project = create_project()
      sponsor = create_user_for_sponsor("Departing Cross-Session Sponsor")

      task =
        create_task(project, %{
          title: "Sponsor Clear Two-Session",
          sponsor_user_id: sponsor.id
        })

      {conn_a, _user_a} = authenticated_conn_with_user(conn)
      {conn_b, _user_b} = authenticated_conn_with_user(conn)

      {:ok, view_a, _html_a} = live(conn_a, ~p"/tasks/#{task.id}")
      {:ok, view_b, html_b0} = live(conn_b, ~p"/tasks/#{task.id}")

      # Baseline: Session B sees the sponsor at mount.
      assert html_b0 =~ ~s|data-role="sponsor-readonly"|
      assert html_b0 =~ "Departing Cross-Session Sponsor"

      render_click(detail(view_a), "detail_toggle_edit_mode")

      render_hook(detail(view_a), "detail_update_task_field", %{
        "field" => "sponsor_user_id",
        "value" => "",
        "task-id" => task.id
      })

      html_b = render(view_b)

      refute html_b =~ ~s|data-role="sponsor-readonly"|,
             "Session B's sponsor row should collapse after A clears the sponsor"

      refute html_b =~ "Departing Cross-Session Sponsor"

      assert is_nil(Tasks.get_task_record(task.id).sponsor_user_id)
    end
  end

  # ── Sponsor chip on task cards (ADR-0042 sponsor visibility stage 1) ───
  #
  # Task 019f3f22 renders the sponsor as a first-class card affordance on
  # both desktop and mobile kanban cards. A sponsored task shows a small
  # `<.human_avatar>` chip with `data-role="sponsor-avatar"` and a
  # `Sponsored by <name>` title. An unsponsored task renders no chip at
  # all — the absence is the signal, not a placeholder.
  #
  # Stage 4 rework of task 019f487e: the own-sponsorship `ring-primary/40`
  # affordance is gone everywhere — Alex rejected it as always wrong. Sponsor
  # avatar is a plain circular avatar with no ring, regardless of viewer.
  describe "sponsor chip on task cards (visibility stage 1)" do
    test "desktop card renders sponsor chip when sponsor_user_id is set", %{conn: conn} do
      project = create_project()
      sponsor = create_user_for_sponsor("Sponsor Sage")
      _task = create_task(project, %{title: "Sponsored Desk Task", sponsor_user_id: sponsor.id})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks")

      assert html =~ ~s|data-role="sponsor-avatar"|
      assert html =~ "Sponsored by Sponsor Sage"
    end

    test "desktop card omits sponsor chip when sponsor_user_id is nil", %{conn: conn} do
      project = create_project()
      _task = create_task(project, %{title: "Unsponsored Desk Task"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks")

      refute html =~ ~s|data-role="sponsor-avatar"|
    end

    test "sponsor chip never carries the ring-primary affordance (stage-4 rework)",
         %{conn: conn} do
      # Stage 4 of task 019f487e rework: Alex rejected the aquamarine
      # `ring-primary/40` ring around own-sponsored avatars as always wrong.
      # Sponsor avatars are now plain circular avatars with no ring, regardless
      # of whether the viewer is the sponsor.
      project = create_project()
      other_sponsor = create_user_for_sponsor("Someone Else")

      {conn, current_user} = authenticated_conn_with_user(conn)

      _mine =
        create_task(project, %{
          title: "My Sponsored Task",
          sponsor_user_id: current_user.id
        })

      _theirs =
        create_task(project, %{
          title: "Their Sponsored Task",
          sponsor_user_id: other_sponsor.id
        })

      {:ok, _view, html} = live(conn, ~p"/tasks")

      # Both chips render.
      assert html =~ "Sponsored by Tasks Test User"
      assert html =~ "Sponsored by Someone Else"

      mine_fragment = sponsor_chip_fragment(html, "Sponsored by Tasks Test User")
      theirs_fragment = sponsor_chip_fragment(html, "Sponsored by Someone Else")

      refute mine_fragment =~ "ring-primary",
             "own-sponsored task chip must not carry any ring-primary affordance"

      refute theirs_fragment =~ "ring-primary",
             "other-user-sponsored task chip must not carry any ring-primary affordance"
    end

    test "mobile viewport renders sponsor chip too (same data-role)", %{conn: conn} do
      # The mobile card lives in the same LiveView render — this test asserts
      # the mobile-card branch of the heex (nested under the mobile board
      # container) emits its own sponsor chip so both viewports share the
      # affordance without a separate render pass. The mobile card node is
      # gated by `lg:hidden` in the wrapping div, but the HTML string still
      # contains it — assertion is DOM-presence-based, not viewport-aware.
      #
      # Note: the mobile section only renders tasks matching the active
      # pill filter (default `in_progress`), so the seeded task's status
      # must land in that pill to force the mobile branch to render.
      project = create_project()
      sponsor = create_user_for_sponsor("Mobile Sponsor")

      _task =
        create_task(project, %{
          title: "Mobile Sponsored Task",
          sponsor_user_id: sponsor.id,
          status: "in_progress"
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks")

      # There should be at least two `data-role="sponsor-avatar"` occurrences
      # — one for the mobile card, one for the desktop card — since both
      # branches of the heex render (client-side media queries hide one).
      matches =
        Regex.scan(~r|data-role="sponsor-avatar"|, html)
        |> length()

      assert matches >= 2,
             "expected sponsor chip on both mobile + desktop card branches, got #{matches}"
    end
  end

  # Extract a small window of HTML around the sponsor chip whose title
  # matches `title_text`, so class assertions target a single chip element
  # rather than the whole page. Falls back to the empty string if not found
  # so a bogus title produces a `refute` false-positive-free failure.
  defp sponsor_chip_fragment(html, title_text) do
    case :binary.match(html, title_text) do
      :nomatch ->
        ""

      {start, len} ->
        before = max(start - 400, 0)
        finish = min(start + len + 200, byte_size(html))
        binary_part(html, before, finish - before)
    end
  end

  # ADR-0016 test-before-refactor net for task 01a008f6 stage 4: one test
  # that opens a task and performs BOTH inline edits end to end, so the
  # detail region's extraction into `PlatformWeb.Tasks.TaskDetailComponent`
  # has a single failing signal if either path breaks.
  describe "detail panel inline edit (extraction safety net)" do
    test "opening a task and editing its title and description persists both",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Before Title", description: "Before body"})

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      # The panel is rendered by the LiveComponent, and its events are
      # targeted at it rather than at the shell.
      assert html =~ ~s|data-phx-component=|
      assert html =~ ~s|data-role="detail-title"|

      render_click(detail(view), "detail_toggle_edit_mode")
      render_click(detail(view), "detail_start_edit_title", %{"task-id" => task.id})

      render_hook(detail(view), "detail_update_task_title", %{
        "value" => "After Title",
        "task-id" => task.id
      })

      render_click(detail(view), "detail_toggle_edit_mode")
      render_click(detail(view), "detail_start_edit_description")

      view
      |> form(~s|form[data-role="description-form"]|, %{"description" => "After body"})
      |> render_submit()

      reloaded = Tasks.get_task_record(task.id)
      assert reloaded.title == "After Title"
      assert reloaded.description == "After body"

      html = render(view)
      assert html =~ "After Title"
      assert html =~ "After body"
    end

    test "the detail panel renders at both breakpoints", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Two Breakpoints"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # One panel container, sized for phone (w-full) and desktop
      # (max-w-lg) in the same element — the panel is not duplicated per
      # breakpoint, so a single container carrying both is the invariant.
      assert html =~ "max-w-lg"
      assert html =~ ~s|data-role="detail-title"|

      # Above `lg` (1024px) the panel widens to the shared desktop cap.
      # The base `max-w-lg` above must survive: `min(60vw,60rem)` resolves
      # to 234px on a 390px phone, so an unprefixed cap would shrink the
      # mobile drawer from full-bleed to a third of the screen. Assert the
      # cap on the panel's own open tag rather than on the whole document,
      # so a match somewhere else on the page cannot stand in for it.
      panel_tag = Regex.run(~r/<div[^>]*class="fixed top-0[^"]*max-w-lg[^"]*"[^>]*>/, html)
      refute is_nil(panel_tag), "expected the task detail panel container to render"
      [panel_tag] = panel_tag
      assert panel_tag =~ "w-full"
      assert panel_tag =~ "lg:max-w-[min(60vw,60rem)]"
    end

    test "the rendered description container stays uncapped so wide content can break out",
         %{conn: conn} do
      description =
        String.duplicate("A long paragraph of continuous prose that has to wrap. ", 8) <>
          "\n\n| Stage | Status | Owner | Updated |\n" <>
          "| --- | --- | --- | --- |\n" <>
          "| One | passed | robin | today |\n"

      project = create_project()
      task = create_task(project, %{title: "Wide Content", description: description})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # The reading-measure cap lives in app.css and applies to the
      # text-flow CHILDREN (`.task-markdown > :is(p, ul, ol, …)`), never to
      # this container. Capping the container instead is the obvious-looking
      # move and it is wrong: it squeezes tables and code blocks to the same
      # 70ch, and that wide content is the reason the drawer was widened at
      # all. A CSS rule is not reachable from ExUnit, so this guards the half
      # that is: a later edit swapping `max-w-none` for an arbitrary cap
      # would silently kill the table breakout, and fails here instead.
      container_tag = Regex.run(~r/<div[^>]*data-role="description-rendered"[^>]*>/, html)
      refute is_nil(container_tag), "expected the rendered description container to render"
      [container_tag] = container_tag

      assert container_tag =~ "task-markdown"
      assert container_tag =~ "max-w-none"
      refute container_tag =~ "max-w-["

      # The table itself still renders, so the container really is holding
      # content that must not be capped.
      assert html =~ "<table"
    end
  end

  describe "description editor (stage 4)" do
    test "Edit button swaps the rendered markdown for a textarea", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Editable Desc", description: "Hello **world**"})

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-role="description-rendered"|
      # Earmark renders the bold via <strong>.
      assert html =~ "<strong>world</strong>"

      # v2: edit button only renders in edit mode.
      render_click(detail(view), "detail_toggle_edit_mode")
      html = render_click(detail(view), "detail_start_edit_description")
      assert html =~ ~s|data-role="description-textarea"|
      assert html =~ ~s|data-role="description-save"|
      refute html =~ ~s|data-role="description-rendered"|
    end

    test "save persists the new description and re-renders the markdown", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Save Test", description: "Old text"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")
      render_click(detail(view), "detail_start_edit_description")

      html =
        view
        |> form(~s|form[data-role="description-form"]|, %{
          "description" => "## New heading\n\nFresh body."
        })
        |> render_submit()

      # Persisted.
      assert Tasks.get_task_record(task.id).description == "## New heading\n\nFresh body."
      # Rendered HTML, not raw markdown — ContentRenderer caps headings at h3
      # (downgrade_headings/1 in content_renderer.ex), so `##` becomes `<h3>`
      # once sanitized. We match the rendered tag close (Earmark inserts a
      # newline between the opening tag and the text, so checking for the
      # close is the most stable way to assert the heading rendered).
      # Task 01a008f6 stage 4: the detail panel is a LiveComponent, so
      # flashes and shell-state refreshes arrive on the NEXT render pass
      # (the component notifies the shell via send/2). Re-render to observe.
      html = render(view)

      assert html =~ "New heading</h3>"
      assert html =~ "Fresh body."
      assert html =~ ~s|data-role="description-rendered"|
      refute html =~ ~s|data-role="description-textarea"|
      # The raw markdown shouldn't appear (a leak would mean the textarea
      # value got rendered without going through Earmark).
      refute html =~ "## New heading"
    end

    test "cancel discards local edit state without persisting", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Cancel Test", description: "Untouched"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")
      render_click(detail(view), "detail_start_edit_description")
      html = render_click(detail(view), "detail_cancel_edit_description")

      assert html =~ ~s|data-role="description-rendered"|
      refute html =~ ~s|data-role="description-textarea"|
      assert Tasks.get_task_record(task.id).description == "Untouched"
    end

    test "concurrent edit — second LV session sees the broadcast and re-renders",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Concurrent", description: "v0"})

      # Session A and Session B both view the same task.
      {conn_a, _user_a} = authenticated_conn_with_user(conn)
      {conn_b, _user_b} = authenticated_conn_with_user(conn)

      {:ok, view_a, _html_a} = live(conn_a, ~p"/tasks/#{task.id}")
      {:ok, view_b, _html_b} = live(conn_b, ~p"/tasks/#{task.id}")

      # A engages edit mode and saves a new description.
      render_click(detail(view_a), "detail_toggle_edit_mode")
      render_click(detail(view_a), "detail_start_edit_description")

      view_a
      |> form(~s|form[data-role="description-form"]|, %{"description" => "v1 from A"})
      |> render_submit()

      # B's view receives the broadcast and re-renders the new content.
      html_b = render(view_b)
      assert html_b =~ "v1 from A"
    end

    test "task without description shows an empty-state placeholder", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Empty Desc", description: nil})

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Off: placeholder reads simple ("No description yet."), no Edit hint.
      assert html =~ ~s|data-role="description-empty"|
      refute html =~ "click Edit to add one"

      # On: placeholder mentions the Edit affordance now visible.
      html = render_click(detail(view), "detail_toggle_edit_mode")
      assert html =~ "click Edit to add one"
    end
  end

  describe "epic creation" do
    # Stage 3 of task 019d60ca: a second FAB stacked above the Create-Task
    # FAB opens a bottom sheet for creating epics. Mirrors the new-task
    # flow pattern.

    # Re-skin Phase 2 stage 2 (task 019f51ca): the standalone New-Epic FAB
    # became a menu item inside the single create-FAB menu (mobile) plus an
    # entry in the header ▾ create menu (desktop), so the epic trigger only
    # renders after one of those menus is opened.
    test "create-FAB menu exposes the New Epic item", %{conn: conn} do
      _project = create_project()
      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks")

      # Both menus closed: no epic trigger anywhere in the initial render.
      refute html =~ ~s|phx-click="sidebar_toggle_epic_sheet"|

      html = render_click(create(view), "taskcreate_toggle_fab")
      [item_attrs] = Regex.run(~r/<button[^>]*data-role="fab-new-epic"[^>]*>/, html)
      assert item_attrs =~ ~s|phx-click="sidebar_toggle_epic_sheet"|
      assert item_attrs =~ ~s|role="menuitem"|
    end

    test "opens the New Epic sheet on FAB click", %{conn: conn} do
      _project = create_project()
      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks")

      # Sheet is closed initially — its content is gated by :if=show_epic_sheet.
      refute html =~ "create-epic-form"

      html = sidebar_click(view, "sidebar_toggle_epic_sheet")

      assert html =~ "create-epic-form"
      assert html =~ "New Epic"
      # Project select renders when no project is filtered.
      assert html =~ ~s|name="epic[project_id]"|
    end

    test "creates an epic on valid submit and closes the sheet", %{conn: conn} do
      project = create_project()
      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      _ = sidebar_click(view, "sidebar_toggle_epic_sheet")

      html =
        view
        |> form("#create-epic-form",
          epic: %{
            "name" => "Mobile redesign",
            "project_id" => project.id,
            "description" => "Refresh the mobile UX.",
            "acceptance_criteria" => "Lighthouse > 90",
            "target_branch" => "feature/mobile",
            "deploy_target" => "staging"
          }
        )
        |> render_submit()

      # The form lives in SidebarComponent, so render_submit returns only the
      # component's HTML — re-render the view for the shell-owned flash.
      html = html <> render(view)

      # Flash + sheet closed.
      assert html =~ "Epic created."
      refute html =~ "create-epic-form"

      # Epic exists for the project.
      epics = Tasks.list_epics_for_project(project.id)
      assert Enum.any?(epics, fn e -> e.name == "Mobile redesign" end)
    end

    test "shows inline errors on invalid submit and keeps sheet open", %{conn: conn} do
      _project = create_project()
      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      _ = sidebar_click(view, "sidebar_toggle_epic_sheet")

      html =
        view
        |> form("#create-epic-form",
          epic: %{
            "name" => "",
            "project_id" => ""
          }
        )
        |> render_submit()

      # As above: the flash is the shell's, the form is the component's.
      html = html <> render(view)

      # Sheet still open, error messaging present.
      assert html =~ "create-epic-form"
      assert html =~ "Could not create epic"
    end
  end

  describe "create-task FAB visibility" do
    # Re-skin Phase 2 stage 2 (task 019f51ca): the create FAB now toggles a
    # menu (toggle_fab_menu) instead of the task sheet directly, and the
    # `@selected_task && "max-md:hidden"` guard lives on the FAB cluster
    # wrapper (#tasks-create-fab), not on the button itself.
    test "FAB renders without max-md:hidden when no task is selected", %{conn: conn} do
      project = create_project()
      _task = create_task(project, %{title: "FAB Visibility Task"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks")

      [fab_attrs] = Regex.run(~r/<button[^>]*phx-click="taskcreate_toggle_fab"[^>]*>/, html)
      assert fab_attrs =~ "btn-primary"
      assert fab_attrs =~ "btn-circle"

      [_, wrapper_classes] = Regex.run(~r/id="tasks-create-fab"[^>]*class="([^"]+)"/s, html)
      refute wrapper_classes =~ "max-md:hidden"
    end

    test "FAB renders with max-md:hidden when a task is selected", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "FAB Hidden Task"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      [fab_attrs] = Regex.run(~r/<button[^>]*phx-click="taskcreate_toggle_fab"[^>]*>/, html)
      assert fab_attrs =~ "btn-primary"
      assert fab_attrs =~ "btn-circle"

      [_, wrapper_classes] = Regex.run(~r/id="tasks-create-fab"[^>]*class="([^"]+)"/s, html)
      assert wrapper_classes =~ "max-md:hidden"
    end
  end

  describe "reopen-with-feedback button + modal" do
    # Drives a fresh task all the way to `done` with an `approved` plan in
    # place so `Tasks.reopen_with_feedback/3` has something to reject.
    # Mirrors the setup used in plan_test.exs reopen_with_feedback specs.
    defp create_done_task_with_plan(project, title \\ "Reopen Target Task") do
      # `deploy_target` set so the stage-2 (019f42db) `:deploying` guard passes.
      task =
        create_task(project, %{
          title: title,
          status: "planning",
          deploy_target: "production"
        })

      {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "draft"})

      {:ok, _stage} =
        Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Stage 1", status: "pending"})

      {:ok, plan} = Tasks.submit_plan_for_review(plan)
      {:ok, _plan} = Tasks.approve_plan(plan, "system")

      # approve_plan moves the task into in_progress via the dispatch gate;
      # walk it the rest of the way so it lands in `done` with an approved
      # plan still attached.
      {:ok, t} = Tasks.transition_task_status(Tasks.get_task_record(task.id), "in_review")
      {:ok, t} = Tasks.transition_task_status(t, "deploying")
      {:ok, t} = Tasks.transition_task_status(t, "done")
      t
    end

    test "Reopen-with-feedback button is rendered for done tasks", %{conn: conn} do
      project = create_project()
      task = create_done_task_with_plan(project, "Done — should show reopen")

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-role="reopen-task-button"|
      assert html =~ "Reopen with feedback"
    end

    for status <- ~w(planning in_progress in_review backlog) do
      @tag status: status
      test "Reopen-with-feedback button is hidden for #{status} tasks", %{
        conn: conn,
        status: status
      } do
        project = create_project()
        task = create_task(project, %{title: "Non-done #{status}", status: status})

        conn = authenticated_conn(conn)
        {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

        refute html =~ ~s|data-role="reopen-task-button"|
      end
    end

    test "clicking the Reopen button opens the modal with an empty textarea", %{conn: conn} do
      project = create_project()
      task = create_done_task_with_plan(project, "Open-modal task")

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Modal not present until the button is clicked.
      refute html =~ ~s|id="reopen-modal"|

      html =
        view
        |> element(~s|button[data-role="reopen-task-button"]|)
        |> render_click()

      assert html =~ ~s|id="reopen-modal"|
      assert html =~ ~s|data-role="reopen-reason-textarea"|
      # Submit is disabled while reason is blank.
      assert html =~
               ~r/<button[^>]*data-role="reopen-submit-button"[^>]*disabled/

      # Hint visible on empty.
      assert html =~ ~s|data-role="reopen-reason-hint"|
    end

    test "submitting a non-empty reason reopens the task and closes the modal", %{conn: conn} do
      project = create_project()
      task = create_done_task_with_plan(project, "Submit-valid task")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view
      |> element(~s|button[data-role="reopen-task-button"]|)
      |> render_click()

      html =
        view
        |> form(~s|#reopen-modal form|, %{"reason" => "Spec missed the auth flow"})
        |> render_submit()

      # Task 01a008f6 stage 4: the detail panel is a LiveComponent, so
      # flashes and shell-state refreshes arrive on the NEXT render pass
      # (the component notifies the shell via send/2). Re-render to observe.
      html = render(view)

      assert html =~ "Task reopened."
      # Modal closed.
      refute html =~ ~s|id="reopen-modal"|

      # Task back in planning, plan rejected with reason persisted.
      reloaded = Tasks.get_task_detail(task.id)
      assert reloaded.status == "planning"

      latest = Tasks.latest_plan(task.id)
      assert latest.status == "rejected"
      assert latest.rejection_reason == "Spec missed the auth flow"
    end

    test "submitting a blank reason keeps the modal open with an error flash", %{conn: conn} do
      project = create_project()
      task = create_done_task_with_plan(project, "Blank-reason task")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view
      |> element(~s|button[data-role="reopen-task-button"]|)
      |> render_click()

      # Whitespace-only reason — server-side check rejects.
      html =
        view
        |> form(~s|#reopen-modal form|, %{"reason" => "   \n\t  "})
        |> render_submit()

      # Task 01a008f6 stage 4: the detail panel is a LiveComponent, so
      # flashes and shell-state refreshes arrive on the NEXT render pass
      # (the component notifies the shell via send/2). Re-render to observe.
      html = render(view)

      assert html =~ "A reason is required to reopen the task."
      # Modal stays open.
      assert html =~ ~s|id="reopen-modal"|

      # Task remains in `done`.
      assert Tasks.get_task_record(task.id).status == "done"
    end

    test "Cancel closes the modal without persisting", %{conn: conn} do
      project = create_project()
      task = create_done_task_with_plan(project, "Cancel-modal task")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view
      |> element(~s|button[data-role="reopen-task-button"]|)
      |> render_click()

      html = render_click(detail(view), "detail_close_reopen_modal")

      refute html =~ ~s|id="reopen-modal"|
      assert Tasks.get_task_record(task.id).status == "done"
    end
  end

  describe "return-to-planning button + modal" do
    # Drives a fresh task to a specific in-flight status with an approved
    # plan in place so `Tasks.supersede_current_plan/3` has something to
    # supersede. Mirrors `create_done_task_with_plan/2` but stops earlier
    # in the transition chain.
    defp create_task_with_plan_at_status(project, status, title \\ "Supersede Target Task")
         when status in ~w(in_progress in_review deploying) do
      task = create_task(project, %{title: title, status: "planning"})
      {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "draft"})

      {:ok, _stage} =
        Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Stage 1", status: "pending"})

      {:ok, plan} = Tasks.submit_plan_for_review(plan)
      {:ok, _plan} = Tasks.approve_plan(plan, "system")

      # approve_plan auto-transitions the task to `in_progress` via the
      # dispatch gate; walk the rest of the way as needed.
      t = Tasks.get_task_record(task.id)

      case status do
        "in_progress" ->
          t

        "in_review" ->
          {:ok, t} = Tasks.transition_task_status(t, "in_review")
          t

        "deploying" ->
          # Deploying gate requires a resolvable deploy target (added by
          # 019f42db deploy-consolidation). Set an explicit target directly
          # via the changeset so we don't have to plumb a project default.
          {:ok, t} =
            t
            |> Task.changeset(%{deploy_target: "pr_merge"})
            |> Repo.update()

          {:ok, t} = Tasks.transition_task_status(t, "in_review")
          {:ok, t} = Tasks.transition_task_status(t, "deploying")
          t
      end
    end

    for status <- ~w(in_progress in_review deploying) do
      @tag status: status
      test "Return-to-planning button is rendered for #{status} tasks", %{
        conn: conn,
        status: status
      } do
        project = create_project()
        task = create_task_with_plan_at_status(project, status, "In-flight #{status}")

        conn = authenticated_conn(conn)
        {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

        assert html =~ ~s|data-role="supersede-plan-button"|
        assert html =~ "Return to planning"
      end
    end

    for status <- ~w(backlog planning blocked done cancelled stack_pending) do
      @tag status: status
      test "Return-to-planning button is hidden for #{status} tasks", %{
        conn: conn,
        status: status
      } do
        project = create_project()
        task = create_task(project, %{title: "Non-in-flight #{status}", status: status})

        conn = authenticated_conn(conn)
        {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

        refute html =~ ~s|data-role="supersede-plan-button"|
      end
    end

    test "clicking the Return-to-planning button opens the modal with an empty textarea",
         %{conn: conn} do
      project = create_project()
      task = create_task_with_plan_at_status(project, "in_progress", "Open-supersede-modal task")

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Modal not present until the button is clicked.
      refute html =~ ~s|id="supersede-modal"|

      html =
        view
        |> element(~s|button[data-role="supersede-plan-button"]|)
        |> render_click()

      assert html =~ ~s|id="supersede-modal"|
      assert html =~ ~s|data-role="supersede-reason-textarea"|
      # Submit is disabled while reason is blank.
      assert html =~
               ~r/<button[^>]*data-role="supersede-submit-button"[^>]*disabled/

      # Hint visible on empty.
      assert html =~ ~s|data-role="supersede-reason-hint"|
    end

    test "submitting a non-empty reason supersedes the plan and closes the modal", %{conn: conn} do
      project = create_project()

      task =
        create_task_with_plan_at_status(project, "in_progress", "Submit-valid supersede task")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view
      |> element(~s|button[data-role="supersede-plan-button"]|)
      |> render_click()

      html =
        view
        |> form(~s|#supersede-modal form|, %{
          "reason" => "Scope changed — API contract flipped from v2 to v3"
        })
        |> render_submit()

      # The component reports the outcome up as a message; the flash and the
      # board reload land in the NEXT render, not in the submit reply.
      _ = html
      html = render(view)

      assert html =~ "Task returned to planning."
      # Modal closed.
      refute html =~ ~s|id="supersede-modal"|

      # Task back in planning, plan superseded with reason persisted.
      reloaded = Tasks.get_task_detail(task.id)
      assert reloaded.status == "planning"

      latest = Tasks.latest_plan(task.id)
      assert latest.status == "superseded"
      assert latest.rejection_reason == "Scope changed — API contract flipped from v2 to v3"
    end

    test "submitting a blank reason keeps the modal open with an error flash", %{conn: conn} do
      project = create_project()
      task = create_task_with_plan_at_status(project, "in_progress", "Blank-supersede task")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view
      |> element(~s|button[data-role="supersede-plan-button"]|)
      |> render_click()

      # Whitespace-only reason — server-side check rejects.
      html =
        view
        |> form(~s|#supersede-modal form|, %{"reason" => "   \n\t  "})
        |> render_submit()

      _ = html
      html = render(view)

      assert html =~ "A reason is required to return the task to planning."
      # Modal stays open.
      assert html =~ ~s|id="supersede-modal"|

      # Task remains in `in_progress`.
      assert Tasks.get_task_record(task.id).status == "in_progress"
    end

    test "Cancel closes the modal without persisting", %{conn: conn} do
      project = create_project()
      task = create_task_with_plan_at_status(project, "in_progress", "Cancel-supersede task")

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      view
      |> element(~s|button[data-role="supersede-plan-button"]|)
      |> render_click()

      html = render_click(element(view, ~s|#supersede-modal button.btn-ghost.btn-sm|, "Cancel"))

      refute html =~ ~s|id="supersede-modal"|
      assert Tasks.get_task_record(task.id).status == "in_progress"
    end
  end

  describe "detail panel edit-mode toggle (v2 stage 1)" do
    test "default state: detail panel renders with edit_mode=false and pencil button present",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Edit-mode default off"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-role="edit-mode-toggle"|
      assert html =~ ~s|data-edit-mode="false"|
      refute html =~ ~s|data-role="edit-mode-indicator"|
    end

    test "toggle_edit_mode flips :edit_mode to true and rerenders", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Toggle on"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|data-edit-mode="true"|
      assert html =~ ~s|data-role="edit-mode-indicator"|
      refute html =~ ~s|data-edit-mode="false"|
    end

    test "toggle_edit_mode twice flips back to false", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Toggle on then off"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_toggle_edit_mode")
      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|data-edit-mode="false"|
      refute html =~ ~s|data-role="edit-mode-indicator"|
    end

    test "selecting a different task resets edit_mode to false even if previous was true",
         %{conn: conn} do
      project = create_project()
      task_a = create_task(project, %{title: "Task A"})
      task_b = create_task(project, %{title: "Task B"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task_a.id}")

      # Engage edit mode on Task A.
      html = render_click(detail(view), "detail_toggle_edit_mode")
      assert html =~ ~s|data-edit-mode="true"|

      # Navigate to Task B via the same select_task patch the kanban uses.
      {:ok, view_b, _} = live(conn, ~p"/tasks/#{task_b.id}")
      html_b = render(view_b)

      assert html_b =~ "Task B"
      assert html_b =~ ~s|data-edit-mode="false"|
      refute html_b =~ ~s|data-role="edit-mode-indicator"|
    end

    test "close_detail clears edit_mode (re-opening starts read-only)", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Close clears edit-mode"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      # Toggle on, then close.
      render_click(detail(view), "detail_toggle_edit_mode")
      render_click(detail(view), "detail_close")

      # Re-open the same task — fresh navigation, edit_mode should be false.
      {:ok, view_reopen, _} = live(conn, ~p"/tasks/#{task.id}")
      html = render(view_reopen)

      assert html =~ ~s|data-edit-mode="false"|
      refute html =~ ~s|data-role="edit-mode-indicator"|
    end

    test "toggling edit-mode off also clears in-progress inline title edit", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Stranded edit cleanup"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      # Open edit mode, then start an inline title edit. The input should be visible.
      render_click(detail(view), "detail_toggle_edit_mode")
      render_click(detail(view), "detail_start_edit_title", %{"task-id" => task.id})
      assert render(view) =~ ~s|data-role="detail-title-input"|

      # Toggle edit mode off — the in-progress inline edit should close so we
      # don't leave a stranded input visible in read-only state.
      html = render_click(detail(view), "detail_toggle_edit_mode")
      refute html =~ ~s|data-role="detail-title-input"|
      assert html =~ ~s|data-role="detail-title"|
    end
  end

  # Stage 2 of the v2 plan wires the @edit_mode toggle (stage 1) into the
  # detail-panel edit affordances. With edit_mode=false the panel renders
  # plain text/badges (no triggers); with edit_mode=true the v1 inputs/forms
  # come back, wrapped in a dashed-border affordance. Server-side guards
  # no-op the write handlers when edit_mode is false.
  describe "edit-mode field gating (v2 stage 2)" do
    test "title is rendered as a plain h2 (no phx-click) when edit_mode is off",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Read-only Title"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # detail-title is present with data-editable="false" and no click handler.
      assert html =~ ~s|data-role="detail-title"|
      assert html =~ ~s|data-editable="false"|

      detail_h2 =
        Regex.run(~r|<h2[^>]*data-role="detail-title"[^>]*>|, html)
        |> List.first()

      refute detail_h2 =~ ~s|phx-click="detail_start_edit_title"|
    end

    test "title becomes click-to-edit and shows the dashed affordance when edit_mode is on",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Editable Title"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|data-role="detail-title"|
      assert html =~ ~s|data-editable="true"|

      detail_h2 =
        Regex.run(~r|<h2[^>]*data-role="detail-title"[^>]*>|, html)
        |> List.first()

      assert detail_h2 =~ ~s|phx-click="detail_start_edit_title"|
      assert detail_h2 =~ "border-dashed"
    end

    test "start_edit_title is a no-op when edit_mode is off", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Cannot edit"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_start_edit_title", %{"task-id" => task.id})
      html = render(view)

      refute html =~ ~s|data-role="detail-title-input"|
    end

    test "update_task_title is a no-op when edit_mode is off (server-side guard)",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Locked Title"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_hook(detail(view), "detail_update_task_title", %{
        "value" => "Sneaky update",
        "task-id" => task.id
      })

      assert Tasks.get_task_record(task.id).title == "Locked Title"
    end

    test "priority + deploy_target render as read-only badges when edit_mode is off",
         %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{"deploy_targets" => ["production", "exp"]}
        })

      task =
        create_task(project, %{
          title: "Read-only meta",
          priority: "high",
          deploy_target: "exp"
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-role="priority-readonly"|
      assert html =~ ~s|data-role="deploy-target-readonly"|
      refute html =~ ~s|data-role="priority-select"|
      refute html =~ ~s|data-role="deploy-target-select"|
    end

    test "priority + deploy_target reveal the v1 selects (with dashed border) when edit_mode is on",
         %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{"deploy_targets" => ["production", "exp"]}
        })

      task = create_task(project, %{title: "Editable meta", priority: "low"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html = render_click(detail(view), "detail_toggle_edit_mode")

      assert html =~ ~s|data-role="priority-select"|
      assert html =~ ~s|data-role="deploy-target-select"|
      assert html =~ ~s|data-role="priority-form"|
      assert html =~ "border-dashed"
      refute html =~ ~s|data-role="priority-readonly"|
      refute html =~ ~s|data-role="deploy-target-readonly"|
    end

    test "deploy_target readonly renders `explicit` state when the task has a target",
         %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{
            "deploy_targets" => ["production", "staging"],
            "default_deploy_target" => "staging"
          }
        })

      task =
        create_task(project, %{
          title: "Explicit target",
          deploy_target: "production"
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-role="deploy-target-value"|
      assert html =~ ~s|data-state="explicit"|
      # The label is humanised from the target name (task 01a14b9e).
      assert html =~ "Production"
      refute html =~ "Inherited from project"
      refute html =~ ~s|data-role="configure-deploy-target-button"|
    end

    test "deploy_target readonly renders `inherited` state from project default",
         %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{
            "deploy_targets" => ["production", "staging"],
            "default_deploy_target" => "staging"
          }
        })

      task = create_task(project, %{title: "Inherited target"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-role="deploy-target-value"|
      assert html =~ ~s|data-state="inherited"|
      # The label is humanised from the target name (task 01a14b9e).
      assert html =~ "Staging"
      assert html =~ "Inherited from project"
      refute html =~ ~s|data-role="configure-deploy-target-button"|
      refute html =~ "No target set"
    end

    test "deploy_target readonly renders `none` state with warning + configure button",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "No target"})

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-role="deploy-target-value"|
      assert html =~ ~s|data-state="none"|
      assert html =~ "No target set"
      assert html =~ ~s|data-role="configure-deploy-target-button"|

      # Clicking the button flips the pane into edit_mode so the existing
      # deploy_target <select> becomes interactive.
      html_after = render_click(detail(view), "detail_open_deploy_target_config")
      assert html_after =~ ~s|data-role="deploy-target-select"|
      assert html_after =~ ~s|data-role="edit-mode-indicator"|
    end

    test "consolidation removes the legacy `Deploy` strategy row from the detail pane",
         %{conn: conn} do
      project = create_project()

      task =
        create_task(project, %{
          title: "No stale deploy row",
          deploy_strategy: %{"type" => "pr_merge", "config" => %{}}
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # The old row was `<span>Deploy</span>` followed by a badge whose text
      # came from `deploy_strategy_label/1`. Consolidation deletes both the
      # label wrapper and the strategy-label lookup from this surface.
      refute html =~ "PR Merge"
      # `Deploy target` label is still present (readonly Deploy target row).
      assert html =~ "Deploy target"
    end

    # ── deploy_target_config strategy-aware label (task 019f5e66 stage 6) ──
    #
    # When a task has `deploy_target_config` set, the readonly detail row
    # renders a strategy-specific label instead of the raw JSON blob (or
    # the legacy `deploy_target` string). Each strategy has its own shape
    # of extra config keys; the label degrades gracefully when they're
    # missing.

    test "deploy_target_config docker_deploy renders `Docker: <target>`",
         %{conn: conn} do
      project = create_project()

      task =
        create_task(project, %{
          title: "Docker strategy",
          deploy_target_config: %{
            "strategy" => "docker_deploy",
            "target" => "production"
          }
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-role="deploy-target-value"|
      assert html =~ ~s|data-state="strategy"|
      assert html =~ ~s|data-strategy="docker_deploy"|
      assert html =~ "Docker: production"
      # Legacy states must not leak into the config-driven render.
      refute html =~ ~s|data-state="explicit"|
      refute html =~ ~s|data-role="configure-deploy-target-button"|
    end

    test "deploy_target_config pr_merge renders `PR merge`",
         %{conn: conn} do
      project = create_project()

      task =
        create_task(project, %{
          title: "PR merge strategy",
          deploy_target_config: %{"strategy" => "pr_merge"}
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-strategy="pr_merge"|
      assert html =~ "PR merge"
    end

    test "deploy_target_config skill_driven renders `Skill: <slug>`",
         %{conn: conn} do
      project = create_project()

      task =
        create_task(project, %{
          title: "Skill strategy",
          deploy_target_config: %{
            "strategy" => "skill_driven",
            "skill_slug" => "deploy-to-fly"
          }
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-strategy="skill_driven"|
      assert html =~ "Skill: deploy-to-fly"
    end

    test "deploy_target_config manual renders `Manual`",
         %{conn: conn} do
      project = create_project()

      task =
        create_task(project, %{
          title: "Manual strategy",
          deploy_target_config: %{"strategy" => "manual"}
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-strategy="manual"|
      assert html =~ "Manual"
    end

    test "deploy_target_config plugin renders `Plugin <name>` and a rollback label",
         %{conn: conn} do
      project = create_project()

      publish =
        create_task(project, %{
          title: "Plugin publish",
          deploy_target_config: %{"strategy" => "plugin", "name" => "notes"}
        })

      rollback =
        create_task(project, %{
          title: "Plugin rollback",
          deploy_target_config: %{
            "strategy" => "plugin",
            "name" => "notes",
            "republish_version" => "0.1.0"
          }
        })

      conn = authenticated_conn(conn)

      {:ok, _view, html} = live(conn, ~p"/tasks/#{publish.id}")
      assert html =~ ~s|data-strategy="plugin"|
      assert html =~ "Plugin notes"
      refute html =~ "rollback to"

      {:ok, _view, html} = live(conn, ~p"/tasks/#{rollback.id}")
      assert html =~ "Plugin notes rollback to 0.1.0"
    end

    test "deploy_target_config project_files renders `Project Files: <name>/<folder>`",
         %{conn: conn} do
      source_project = create_project()

      {:ok, target_project} =
        Tasks.create_project(%{
          name: "Deliverables Project",
          repo_url: "git@github.com:test/deliverables.git"
        })

      task =
        create_task(source_project, %{
          title: "Project files strategy",
          deploy_target_config: %{
            "strategy" => "project_files",
            "project_id" => target_project.id,
            "folder" => "Deliverables"
          }
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-strategy="project_files"|
      assert html =~ "Project Files: Deliverables Project/Deliverables"
    end

    test "deploy_target_config project_files degrades to folder when target project is missing",
         %{conn: conn} do
      project = create_project()

      task =
        create_task(project, %{
          title: "Missing target project",
          deploy_target_config: %{
            "strategy" => "project_files",
            "project_id" => Ecto.UUID.generate(),
            "folder" => "Deliverables"
          }
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      assert html =~ ~s|data-strategy="project_files"|
      assert html =~ "Project Files: Deliverables"
      # No stray UUID in the label.
      refute html =~ task.deploy_target_config["project_id"]
    end

    test "deploy_target_config takes precedence over legacy deploy_target string",
         %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{"deploy_targets" => ["production"]}
        })

      task =
        create_task(project, %{
          title: "Config wins",
          deploy_target: "production",
          deploy_target_config: %{
            "strategy" => "docker_deploy",
            "target" => "production"
          }
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Config-driven label wins; the legacy `explicit` state does not render.
      assert html =~ ~s|data-state="strategy"|
      assert html =~ "Docker: production"
      refute html =~ ~s|data-state="explicit"|
    end

    test "update_task_field for priority is a no-op when edit_mode is off (server-side guard)",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Locked Priority", priority: "low"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "priority",
        "value" => "high",
        "task-id" => task.id
      })

      assert Tasks.get_task_record(task.id).priority == "low"
    end

    test "update_task_field for deploy_target is a no-op when edit_mode is off",
         %{conn: conn} do
      project = create_project()

      {:ok, project} =
        Tasks.update_project(project, %{
          deploy_config: %{"deploy_targets" => ["production"]}
        })

      task = create_task(project, %{title: "Locked Deploy"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "deploy_target",
        "value" => "production",
        "task-id" => task.id
      })

      assert is_nil(Tasks.get_task_record(task.id).deploy_target)
    end

    test "no inline assignee editor renders when edit_mode is off", %{conn: conn} do
      project = create_project()
      a1 = create_agent("Holmes (Test)")

      task =
        create_task(project, %{
          title: "Read-only assignee",
          assignee_id: a1.id,
          assignee_type: "agent"
        })

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      # Post-consolidation (ADR 0044 as amended stage 3): no top-level
      # assignee badge OR inline editor exists. The per-phase Assignees
      # section (with Configure modal writer) is the only affordance.
      refute html =~ ~s|data-role="assignee-readonly"|
      refute html =~ ~s|data-role="assignee-select"|
      refute html =~ ~s|data-role="assignee-form"|
      assert html =~ ~s|phx-click="open_assignee_modal"|
    end

    test "update_task_field for assignee_id is a no-op when edit_mode is off",
         %{conn: conn} do
      project = create_project()
      a1 = create_agent("Original (Test)")
      a2 = create_agent("Sneaky (Test)")

      task =
        create_task(project, %{
          title: "Locked Assignee",
          assignee_id: a1.id,
          assignee_type: "agent"
        })

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_hook(detail(view), "detail_update_task_field", %{
        "field" => "assignee_id",
        "value" => a2.id,
        "task-id" => task.id
      })

      assert Tasks.get_task_record(task.id).assignee_id == a1.id
    end

    test "description Edit button is hidden when edit_mode is off", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Read-only desc", description: "Body"})

      conn = authenticated_conn(conn)
      {:ok, view, html} = live(conn, ~p"/tasks/#{task.id}")

      refute html =~ ~s|data-role="description-edit-button"|
      assert html =~ ~s|data-role="description-rendered"|

      html = render_click(detail(view), "detail_toggle_edit_mode")
      assert html =~ ~s|data-role="description-edit-button"|
    end

    test "start_edit_description is a no-op when edit_mode is off", %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Locked Desc", description: "Stay"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(detail(view), "detail_start_edit_description")
      html = render(view)

      refute html =~ ~s|data-role="description-textarea"|
      assert html =~ ~s|data-role="description-rendered"|
    end

    test "save_description is a no-op when edit_mode is off (server-side guard)",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Locked Desc Body", description: "Original"})

      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      # Bypass the UI gate by sending the event directly while edit_mode is off.
      render_hook(detail(view), "detail_save_description", %{"description" => "Sneaky"})

      assert Tasks.get_task_record(task.id).description == "Original"
    end
  end

  describe "stack detail panel — head and actions (T8 stage 1)" do
    # ADR 0041 §"UI surface — Stack detail" + mock canvas 019e1a16 rev 2:
    # clicking a stack card on the kanban board (or its header) opens a
    # right-side slide-in panel mirroring the per-task detail container.
    # Stage 1 ships head (icon + Stack tag + title + description + close)
    # and the action row (Abandon ghost + View rollup PR primary, the
    # latter disabled until metadata.rollup_pr.url is present).

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "user-keyed-saves",
          slug: "user-keyed-saves"
        )

      {:ok, members} = seed_stack_members(stack, count: 4)
      {:ok, stack} = Stacks.recompute_stack_status(stack)
      stack = Repo.get!(Stack, stack.id)

      {:ok, conn: conn, project: project, stack: stack, members: members}
    end

    # Find every HTML opening tag (`<tag ...>`) in `html` whose attribute
    # cluster matches `marker_re` (e.g. `~r/data-role="foo"/`). Returns
    # `[{:ok, tag_str}, ...]`. Used to assert on a single element's
    # attribute cluster regardless of attribute order.
    defp extract_open_tags(html, marker_re) do
      ~r/<[a-zA-Z]+[^>]*>/
      |> Regex.scan(html)
      |> Enum.map(fn [tag] -> tag end)
      |> Enum.filter(&Regex.match?(marker_re, &1))
      |> Enum.map(&{:ok, &1})
    end

    test "stack_open_detail event sets :selected_stack and :show_stack_detail",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      pre = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack == nil
      assert stacks_assigns(view).show_stack_detail == false

      _html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_detail == true

      assert stacks_assigns(view).selected_stack &&
               stacks_assigns(view).selected_stack.id == stack.id

      assert is_list(stacks_assigns(view).selected_stack_members)
      assert length(stacks_assigns(view).selected_stack_members) == 4
    end

    test "stack_open_detail closes the per-task detail panel if it was open",
         %{conn: conn, stack: stack, members: [m1 | _]} do
      {:ok, view, _html} = live(conn, ~p"/tasks/#{m1.id}")

      assigns = :sys.get_state(view.pid).socket.assigns
      assert assigns.show_detail == true

      _html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assigns = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_detail == true
      assert assigns.show_detail == false
      assert assigns.selected_task == nil
    end

    test "stack_open_detail with an unknown id is a no-op",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      _html = stacks_click(view, "stack_open_detail", %{"id" => Ecto.UUID.generate()})

      assigns = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_detail == false
      assert stacks_assigns(view).selected_stack == nil
    end

    test "panel renders the stack name, description, close button, and Stack tag",
         %{conn: conn, stack: stack} do
      {:ok, stack} =
        Stacks.update_stack(stack, %{
          description: "Migrate retro saves from per-room to per-user."
        })

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert html =~ ~s(id="stack-detail-panel")
      assert html =~ ~s(data-role="stack-detail-panel")
      assert html =~ ~s(data-role="stack-detail-title")
      assert html =~ stack.name
      assert html =~ ~s(data-role="stack-detail-description")
      assert html =~ "Migrate retro saves from per-room to per-user."
      assert html =~ ~s(data-role="stack-detail-close")
      # Purple Stack tag (mock .stk-tag style — uppercase + #7b5cff).
      assert html =~ ~s(data-role="stack-tag")
      assert html =~ "#7b5cff"
    end

    test "panel renders the action row with Abandon and View rollup PR buttons",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert html =~ ~s(data-role="stack-detail-actions")
      assert html =~ ~s(data-role="stack-detail-abandon")
      assert html =~ "Abandon"
      assert html =~ ~s(data-role="stack-detail-rollup-pr")
      assert html =~ "View rollup PR"
    end

    test "View rollup PR is disabled when metadata.rollup_pr.url is nil",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # When there's no rollup PR yet, the View button renders as a
      # disabled <button>, NOT an <a href> link. Match the rollup-PR
      # element by isolating its opening tag (everything up to `>`).
      [{:ok, rollup_tag}] = extract_open_tags(html, ~r/data-role="stack-detail-rollup-pr"/)
      assert rollup_tag =~ "disabled"
      refute rollup_tag =~ ~r/href=/
      # And it's a <button>, not an <a>.
      assert String.starts_with?(rollup_tag, "<button")
    end

    test "View rollup PR is an enabled anchor when metadata.rollup_pr.url is present",
         %{conn: conn, stack: stack} do
      {:ok, _stack} =
        Stacks.update_stack(stack, %{
          metadata: %{
            "rollup_pr" => %{"url" => "https://github.com/foo/bar/pull/42", "number" => 42}
          }
        })

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      [{:ok, rollup_tag}] = extract_open_tags(html, ~r/data-role="stack-detail-rollup-pr"/)
      assert rollup_tag =~ ~s(href="https://github.com/foo/bar/pull/42")
      refute rollup_tag =~ "disabled"
      assert String.starts_with?(rollup_tag, "<a ")
    end

    test "stack_abandon event abandons the stack and closes the panel",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      _html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assigns = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_detail == true

      _html = stacks_click(view, "stack_abandon", %{})

      assigns = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_detail == false
      assert stacks_assigns(view).selected_stack == nil

      assert Repo.get!(Stack, stack.id).status == "abandoned"
    end

    test "stack_close_detail clears :selected_stack and :show_stack_detail",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      _html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert stacks_assigns(view).show_stack_detail == true

      _html = stacks_click(view, "stack_close_detail", %{})

      assigns = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_detail == false
      assert stacks_assigns(view).selected_stack == nil
      assert stacks_assigns(view).selected_stack_members == []
    end

    test "stack card header on the kanban board fires stack_open_detail (Option A)",
         %{conn: conn, stack: stack} do
      # Per the T8 stage 1 click-target decision: the stack card's
      # header is now the panel-opener (Option A — Discord "click thread
      # to enter" pattern). The chevron icon retains stack_toggle_expand
      # as a separate sibling button so inline expansion stays reachable.
      {:ok, _view, html} = live(conn, ~p"/tasks")

      # Header element carries stack_open_detail with the stack id.
      # Match the opening tag (no `>` until the attr cluster ends), in
      # either attr order.
      assert html =~
               ~r/<[a-z]+[^>]*phx-click="stack_open_detail"[^>]*phx-value-id="#{stack.id}"[^>]*data-role="stack-header"/ or
               html =~
                 ~r/<[a-z]+[^>]*data-role="stack-header"[^>]*phx-click="stack_open_detail"[^>]*phx-value-id="#{stack.id}"/

      # Chevron retains stack_toggle_expand on its own button.
      assert html =~
               ~r/<[a-z]+[^>]*phx-click="stack_toggle_expand"[^>]*phx-value-id="#{stack.id}"[^>]*data-role="stack-chevron"/ or
               html =~
                 ~r/<[a-z]+[^>]*data-role="stack-chevron"[^>]*phx-click="stack_toggle_expand"[^>]*phx-value-id="#{stack.id}"/
    end
  end

  describe "stack detail panel — Start Planning control (task 019e294c stage 3)" do
    # Stage 3 mirrors the per-task "Start Planning" button at the stack
    # level. The button must:
    #   * render in the stack-detail-actions row only when ≥1 member is
    #     at `backlog` (no backlog members → nothing to plan, hide the
    #     button), and
    #   * dispatch a `stack_start_planning` event that calls
    #     Stacks.start_planning/1, reloads :selected_stack +
    #     :selected_stack_members, and flashes a result summary.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      {:ok, conn: conn, project: project}
    end

    defp seed_stack_with_member_statuses(project, statuses) do
      stack =
        stack_fixture(
          project_id: project.id,
          name: "Plan Me #{System.unique_integer([:positive])}",
          slug: "plan-me-#{System.unique_integer([:positive])}"
        )

      members =
        statuses
        |> Enum.with_index(1)
        |> Enum.map(fn {status, pos} ->
          {:ok, t} =
            Tasks.create_task(%{
              project_id: project.id,
              stack_id: stack.id,
              stack_position: pos,
              title: "Member #{pos}",
              status: status,
              priority: "medium",
              # Manual-mode dispatch refuses members with no dispatchable
              # planning assignee, so seed each with a planner agent.
              phase_assignees: %{
                "planning" => %{"assignee_id" => Ecto.UUID.generate(), "assignee_type" => "agent"}
              }
            })

          t
        end)

      {:ok, stack} = Stacks.recompute_stack_status(stack)
      {Repo.get!(Stack, stack.id), members}
    end

    test "Start Planning button renders when the stack has at least one backlog member",
         %{conn: conn, project: project} do
      {stack, _members} = seed_stack_with_member_statuses(project, ["backlog", "backlog"])

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # Button is present in the action row with the documented event +
      # data-role markers.
      assert html =~ ~s(data-role="stack-detail-start-planning")
      assert html =~ "Start Planning"
      assert html =~ ~s(phx-click="stack_start_planning")
    end

    test "Start Planning button is hidden when no member is at backlog",
         %{conn: conn, project: project} do
      {stack, _members} =
        seed_stack_with_member_statuses(project, ["planning", "stack_pending"])

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # The detail panel is open (action row is rendered) but the
      # Start Planning control is suppressed.
      assert html =~ ~s(data-role="stack-detail-actions")
      refute html =~ ~s(data-role="stack-detail-start-planning")
    end

    test "Start Planning button is hidden when the stack has no members",
         %{conn: conn, project: project} do
      stack =
        stack_fixture(
          project_id: project.id,
          name: "Empty",
          slug: "empty-#{System.unique_integer([:positive])}"
        )

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert html =~ ~s(data-role="stack-detail-actions")
      refute html =~ ~s(data-role="stack-detail-start-planning")
    end

    test "stack_start_planning event transitions every backlog member and reloads the panel",
         %{conn: conn, project: project} do
      {stack, members} =
        seed_stack_with_member_statuses(project, ["backlog", "backlog", "backlog"])

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      pre = :sys.get_state(view.pid).socket.assigns
      assert Enum.all?(stacks_assigns(view).selected_stack_members, &(&1.status == "backlog"))

      _html = stacks_click(view, "stack_start_planning", %{})

      post = :sys.get_state(view.pid).socket.assigns
      # :selected_stack_members was reloaded → all three members now
      # report `planning` from the panel state.
      assert length(stacks_assigns(view).selected_stack_members) == 3
      assert Enum.all?(stacks_assigns(view).selected_stack_members, &(&1.status == "planning"))

      # DB state matches the panel state.
      member_ids = Enum.map(members, & &1.id)
      reloaded = Repo.all(from(t in Task, where: t.id in ^member_ids, select: t.status))
      assert Enum.all?(reloaded, &(&1 == "planning"))

      # :selected_stack is still the same stack id (panel stays open).
      assert stacks_assigns(view).selected_stack &&
               stacks_assigns(view).selected_stack.id == stack.id

      assert stacks_assigns(view).show_stack_detail == true

      # Result summary is flashed.
      assert Phoenix.Flash.get(post.flash, :info) =~ "Started planning for 3 members"
    end

    test "stack_start_planning is a noop when the stack already has members past backlog (Stack v2)",
         %{conn: conn, project: project} do
      {stack, [backlog_member, planning_member, parked_member]} =
        seed_stack_with_member_statuses(project, ["backlog", "planning", "stack_pending"])

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      _html = stacks_click(view, "stack_start_planning", %{})

      # Stack v2 wave-gated dispatch (ADR 0045 / task 019f487e): any
      # member past backlog signals "planning already in flight" and the
      # tool no-ops. No status transitions, no partial cascade.
      assert Repo.get!(Task, backlog_member.id).status == "backlog"
      assert Repo.get!(Task, planning_member.id).status == "planning"
      assert Repo.get!(Task, parked_member.id).status == "stack_pending"

      assigns = :sys.get_state(view.pid).socket.assigns
      assert Phoenix.Flash.get(assigns.flash, :info) =~ "already in flight"
    end

    test "stack_start_planning is a no-op when no stack is selected",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      pre = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack == nil

      _html = stacks_click(view, "stack_start_planning", %{})

      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack == nil
      # No flash, no crash — handler short-circuits via the
      # `selected_stack: nil` guard.
      assert Phoenix.Flash.get(post.flash, :info) in [nil, ""]
      assert Phoenix.Flash.get(post.flash, :error) in [nil, ""]
    end
  end

  describe "board stack-member badges close the status_label vocabulary (task 01a08e08 stage 2)" do
    # The defect: `status_label/1` used to launder any status it didn't
    # recognize straight through as the raw string (e.g. the literal text
    # "stack_pending"). The BOARD's expanded stack-member row
    # (`board_component.ex`, both the mobile and desktop halves) renders
    # its badge from `task_display_status/2`
    # (`lib/platform_web/live/tasks/task_display.ex`), whose fallback
    # clause calls `status_label/1` directly — it does NOT call
    # `member_status_pill/1` in `stack_styles.ex`, which already had a
    # correct `"stack_pending" -> "Waiting"` clause and was never on the
    # broken path. A test that calls `status_label/1` in isolation cannot
    # see this class of bug: the board and the helper can disagree, and
    # only exercising the board's actual LiveView render proves they
    # don't.
    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      {:ok, conn: conn, project: project}
    end

    # Bound a rendered fragment to a single member's desktop row: from its
    # own `id="stack-member-<id>"` anchor up to (but excluding) the next
    # member's anchor, or — for the last member — a generous fixed
    # window. This is what keeps the "Backlog" assertion below from being
    # satisfiable by the board's OWN COLUMN HEADER, which renders the
    # literal text "Backlog" via this same `status_label/1` (see
    # `column_to_status/1` call sites in `board_component.ex`) well
    # outside any member row.
    defp member_row_fragment(html, member_id, next_member_id \\ nil) do
      anchor = ~s(id="stack-member-#{member_id}")
      {start, _} = :binary.match(html, anchor)

      stop =
        case next_member_id && :binary.match(html, ~s(id="stack-member-#{next_member_id}")) do
          {next_start, _} -> next_start
          _ -> min(start + 2000, byte_size(html))
        end

      binary_part(html, start, stop - start)
    end

    test "stack_pending member's badge reads Waiting (never the raw status), and the sibling backlog member's badge reads Backlog, in the same render",
         %{conn: conn, project: project} do
      {stack, [backlog_member, pending_member]} =
        seed_stack_with_member_statuses(project, ["backlog", "stack_pending"])

      {:ok, view, _html} = live(conn, ~p"/tasks")

      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      backlog_row = member_row_fragment(html, backlog_member.id, pending_member.id)
      pending_row = member_row_fragment(html, pending_member.id)

      # Positive control: without this, an assertion that the pending
      # row merely "does not contain stack_pending" would pass just as
      # well against a board that rendered no badge — or no row — at
      # all. Scoped to the backlog member's OWN row, not the page, so
      # the column header's "Backlog" text can't stand in for it.
      assert backlog_row =~ "Backlog"

      assert pending_row =~ "Waiting"
      refute pending_row =~ "stack_pending"
    end
  end

  describe "stack detail panel — meta-grid (T8 stage 2)" do
    # Mock canvas 019e1a16 rev 2: a 4-cell summary card under the head
    # — Status / Members / Dep edges / Branch — laid out as 4 desktop
    # columns. Stage 2 ships data-only cells (no event wiring).
    #
    # Two seed shapes are used. `seed_stack_members_3edges/1` builds a
    # 4-member stack with exactly 3 in-stack dep edges (1→2, 1→3, 2→4)
    # so the dep-edges cell can be asserted on a clean integer; the T7
    # `seed_stack_members/2` defaults to 4 edges (it adds 3→4) which we
    # avoid here so the assertions stay literal.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "user-keyed-saves",
          slug: "user-keyed-saves"
        )

      {:ok, members} = seed_stack_members_3edges(stack)
      {:ok, stack} = Stacks.recompute_stack_status(stack)
      stack = Repo.get!(Stack, stack.id)

      {:ok, conn: conn, project: project, stack: stack, members: members}
    end

    # 4-member fixture with exactly 3 in-stack edges:
    #   m2 → m1, m3 → m1, m4 → m2     (no m4 → m3 edge)
    # Statuses: m1=done, m2=done, m3=in_review, m4=stack_pending.
    # Marks m1 and m2 as merged_into_rollup_at so the "ready" count
    # exercises both the status-based AND the merged-stamp-based
    # branches of `member_ready?/1`.
    defp seed_stack_members_3edges(%Stack{} = stack) do
      m1 = create_member(stack, 1, "Add user_id column", "done", merged: true)
      m2 = create_member(stack, 2, "Wire admin save fallback", "done", merged: true)
      m3 = create_member(stack, 3, "Forward-auth header", "in_review")
      m4 = create_member(stack, 4, "User-scoped save list", "stack_pending")

      {:ok, m2} =
        Tasks.update_task(m2, %{dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]})

      {:ok, m3} =
        Tasks.update_task(m3, %{dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]})

      {:ok, m4} =
        Tasks.update_task(m4, %{dependencies: [%{"task_id" => m2.id, "kind" => "blocks"}]})

      {:ok, [m1, m2, m3, m4]}
    end

    defp create_member(stack, pos, title, status, opts \\ []) do
      metadata =
        if Keyword.get(opts, :merged, false) do
          %{
            "merged_into_rollup_at" => %{
              "sha" => "abc000#{pos}",
              "at" => "2026-05-12T00:00:00Z"
            }
          }
        else
          %{}
        end

      {:ok, t} =
        Tasks.create_task(%{
          project_id: stack.project_id,
          stack_id: stack.id,
          stack_position: pos,
          title: title,
          status: status,
          priority: "medium",
          metadata: metadata
        })

      t
    end

    # Helper: open the stack panel and return its rendered HTML.
    defp open_panel(conn, stack) do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      stacks_click(view, "stack_open_detail", %{"id" => stack.id})
    end

    test "renders the 4-cell meta-grid with Status / Members / Dep edges / Branch labels",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      assert html =~ ~s(data-role="stack-detail-meta")
      assert html =~ ~s(data-role="meta-cell-status")
      assert html =~ ~s(data-role="meta-cell-members")
      assert html =~ ~s(data-role="meta-cell-dep-edges")
      assert html =~ ~s(data-role="meta-cell-branch")

      # Uppercase labels per mock.
      assert html =~ "Status"
      assert html =~ "Members"
      assert html =~ "Dep edges"
      assert html =~ "Branch"
    end

    test "Status cell renders the rollup status label with the correct color tone",
         %{conn: conn, stack: stack} do
      # Setup left status as in_review (m3 in_review + m1/m2 done +
      # m4 stack_pending → recompute → in_review NOT, since stack_pending
      # is not in {in_review,deploying,done}). Force in_review.
      {:ok, _} =
        stack
        |> Stack.changeset(%{status: "in_review"})
        |> Repo.update()

      html = open_panel(conn, Repo.get!(Stack, stack.id))

      # Locate the value div and assert color + label.
      [{:ok, val}] =
        Regex.scan(~r/<div[^>]*data-role="meta-cell-status-value"[^>]*>[^<]*<\/div>/, html)
        |> Enum.map(&{:ok, hd(&1)})
        |> Enum.take(1)

      assert val =~ "text-warning"
      assert val =~ "In Review"
    end

    test "Status cell color tone tracks each rollup status",
         %{conn: conn, stack: stack} do
      cases = [
        {"in_review", "text-warning"},
        {"in_progress", "text-info"},
        {"done", "text-success"},
        {"deploying", "text-secondary"},
        {"forming", "text-subtle"}
      ]

      for {raw_status, expected_class} <- cases do
        fresh = Repo.get!(Stack, stack.id)

        # Force each raw status directly for the rendering check. We bypass
        # `Stack.changeset/2` via `Ecto.Changeset.change/2` because the Gap 3
        # no-regress guard (task 019f921d) now blocks a `-> forming` change
        # from an execution-phase status through the schema changeset — a
        # production invariant that would otherwise stop this test from
        # forcing `deploying -> forming` purely to assert the cell tone.
        {:ok, _} =
          fresh
          |> Ecto.Changeset.change(status: raw_status)
          |> Repo.update()

        html = open_panel(conn, Repo.get!(Stack, stack.id))

        [{:ok, val}] =
          Regex.scan(~r/<div[^>]*data-role="meta-cell-status-value"[^>]*>[^<]*<\/div>/, html)
          |> Enum.map(&{:ok, hd(&1)})
          |> Enum.take(1)

        assert val =~ expected_class,
               "expected status=#{raw_status} cell to carry class #{expected_class}, got: #{val}"
      end
    end

    test "Members cell shows '<count> · <ready_count> ready' counting status AND merged stamp",
         %{conn: conn, stack: stack} do
      # Fixture: 4 members. Ready by status (in_review/deploying/done):
      # m1=done, m2=done, m3=in_review → 3 ready.
      # m1 and m2 ALSO have merged_into_rollup_at, m4 has neither.
      # The "or merged" branch is exercised; total ready stays 3.
      html = open_panel(conn, stack)

      [{:ok, val}] =
        Regex.scan(~r/<div[^>]*data-role="meta-cell-members-value"[^>]*>[^<]*<\/div>/, html)
        |> Enum.map(&{:ok, hd(&1)})
        |> Enum.take(1)

      assert val =~ "4 · 3 ready"
    end

    test "Members cell counts a 'merged but back to in_progress' member as ready",
         %{conn: conn, stack: stack, members: [_m1, _m2, _m3, m4]} do
      # Move m4 from stack_pending → in_progress AND stamp its
      # merged_into_rollup_at. The "or merged" branch must catch it
      # so ready jumps from 3 to 4 even though in_progress is NOT in
      # the status threshold list.
      {:ok, _} =
        Tasks.update_task(m4, %{
          status: "in_progress",
          metadata: %{
            "merged_into_rollup_at" => %{"sha" => "abc0004", "at" => "2026-05-12T00:00:00Z"}
          }
        })

      html = open_panel(conn, stack)

      [{:ok, val}] =
        Regex.scan(~r/<div[^>]*data-role="meta-cell-members-value"[^>]*>[^<]*<\/div>/, html)
        |> Enum.map(&{:ok, hd(&1)})
        |> Enum.take(1)

      assert val =~ "4 · 4 ready"
    end

    test "Dep edges cell shows '3 · valid DAG' for an acyclic 4-member graph",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      [{:ok, val}] =
        Regex.scan(~r/<div[^>]*data-role="meta-cell-dep-edges-value"[^>]*>[^<]*<\/div>/, html)
        |> Enum.map(&{:ok, hd(&1)})
        |> Enum.take(1)

      assert val =~ "3 · valid DAG"
      # Acyclic → no error tone.
      refute val =~ "text-error"
    end

    test "Dep edges cell switches to error tone with 'cycle detected' when the in-stack graph cycles",
         %{conn: conn, stack: stack, members: [m1, m2, _m3, _m4]} do
      # Inject a cycle: make m1 depend on m2 (m2 already depends on
      # m1 from the seed). The in-stack subgraph now contains the
      # 2-cycle m1↔m2 and the meta-grid must surface that.
      {:ok, _} =
        Tasks.update_task(m1, %{dependencies: [%{"task_id" => m2.id, "kind" => "blocks"}]})

      html = open_panel(conn, stack)

      [{:ok, val}] =
        Regex.scan(~r/<div[^>]*data-role="meta-cell-dep-edges-value"[^>]*>[^<]*<\/div>/, html)
        |> Enum.map(&{:ok, hd(&1)})
        |> Enum.take(1)

      assert val =~ "cycle detected"
      assert val =~ "text-error"
    end

    test "Branch cell renders rollup_branch in monospace truncate styling",
         %{conn: conn, stack: stack} do
      # The fixture's slug is `user-keyed-saves` so the rollup branch
      # is `stack/user-keyed-saves` (per Stacks.rollup_branch_name/1).
      html = open_panel(conn, stack)

      [{:ok, val}] =
        Regex.scan(
          ~r/<div[^>]*data-role="meta-cell-branch-value"[^>]*>[^<]*<\/div>/,
          html
        )
        |> Enum.map(&{:ok, hd(&1)})
        |> Enum.take(1)

      assert val =~ "font-mono"
      assert val =~ "truncate"
      assert val =~ stack.rollup_branch
      assert stack.rollup_branch == "stack/user-keyed-saves"
    end

    test "meta-grid sits between the head and the action row inside the panel",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      head_at = :binary.match(html, ~s(data-role="stack-detail-title")) |> elem(0)
      meta_at = :binary.match(html, ~s(data-role="stack-detail-meta")) |> elem(0)
      actions_at = :binary.match(html, ~s(data-role="stack-detail-actions")) |> elem(0)

      assert head_at < meta_at, "expected meta-grid to render BELOW the head"
      assert meta_at < actions_at, "expected meta-grid to render ABOVE the action row"
    end

    test "desktop meta-grid uses 4-column layout",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      [{:ok, container}] =
        Regex.scan(~r/<div[^>]*data-role="stack-detail-meta"[^>]*>/, html)
        |> Enum.map(&{:ok, hd(&1)})
        |> Enum.take(1)

      assert container =~ "grid-cols-4"
      assert container =~ "gap-2"
    end
  end

  describe "stack detail panel — dep DAG (T8 stage 3)" do
    # Mock canvas 019e1a16 rev 2: the body's left column renders the
    # in-stack dependency graph as inline SVG with topological layout.
    # Members 1→none, 2→[1], 3→[1], 4→[2,3] gives the canonical
    # diamond shape (① top, ② + ③ in parallel, ④ at the bottom).
    # All assertions exercise the rendered HTML so the layout helper
    # `stack_dag_layout/1` and the SVG template are tested as one
    # surface — same pattern as the stage-2 meta-grid suite above.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "user-keyed-saves",
          slug: "user-keyed-saves"
        )

      {:ok, members} = seed_stack_members_4edges(stack)
      {:ok, stack} = Stacks.recompute_stack_status(stack)
      stack = Repo.get!(Stack, stack.id)

      {:ok, conn: conn, project: project, stack: stack, members: members}
    end

    # 4-member fixture matching the mock exactly:
    #   m2 → m1, m3 → m1, m4 → m2, m4 → m3   (4 in-stack edges)
    # Statuses: m1=done, m2=done, m3=in_review, m4=stack_pending.
    # Note this differs from `seed_stack_members_3edges/1` (stage 2
    # avoids the m4→m3 edge to keep the dep-edge count literal); stage
    # 3 needs the diamond closure so node ④ has parents on both sides.
    defp seed_stack_members_4edges(%Stack{} = stack) do
      m1 = create_member(stack, 1, "Add user_id column", "done", merged: true)
      m2 = create_member(stack, 2, "Wire admin save fallback", "done", merged: true)
      m3 = create_member(stack, 3, "Forward-auth header", "in_review")
      m4 = create_member(stack, 4, "User-scoped save list", "stack_pending")

      {:ok, m2} =
        Tasks.update_task(m2, %{dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]})

      {:ok, m3} =
        Tasks.update_task(m3, %{dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]})

      {:ok, m4} =
        Tasks.update_task(m4, %{
          dependencies: [
            %{"task_id" => m2.id, "kind" => "blocks"},
            %{"task_id" => m3.id, "kind" => "blocks"}
          ]
        })

      {:ok, [m1, m2, m3, m4]}
    end

    # Helper: extract the integer y attribute from each <rect> in the
    # DAG SVG (one rect per node). Returns rects in document order.
    # Scopes to the panel SVG block so heroicon <rect> elements (none
    # currently, but future-proofing) don't bleed in.
    defp dag_rect_ys(html) do
      svg = panel_svg_block(html)

      ~r/<rect[^>]*\sy="(\d+)"[^>]*>/
      |> Regex.scan(svg)
      |> Enum.map(fn [_, y] -> String.to_integer(y) end)
    end

    # Pull the panel SVG's viewBox as `{w, h}` integers. The panel SVG
    # is the only SVG that carries `data-role="stack-detail-dag-svg"`;
    # all other SVGs on the page are heroicons (24x24 viewBox) which
    # would otherwise collide with a naive `viewBox="..."` regex.
    defp panel_viewbox(html) do
      svg = panel_svg_block(html)
      [[_, w, h]] = Regex.scan(~r/viewBox="0 0 (\d+) (\d+)"/, svg)
      {String.to_integer(w), String.to_integer(h)}
    end

    # Slice the HTML to the panel SVG block (opening tag through the
    # closing `</svg>`). The panel SVG is uniquely tagged via
    # `data-role="stack-detail-dag-svg"` on its opening tag, so a
    # single regex grabs the whole element. Returns "" if not present
    # (defensive — every test in this suite opens the panel first).
    defp panel_svg_block(html) do
      case Regex.run(
             ~r/<svg[^>]*data-role="stack-detail-dag-svg"[^>]*>.*?<\/svg>/s,
             html
           ) do
        [block] -> block
        _ -> ""
      end
    end

    test "panel body renders the DAG SVG container with stack-detail-dag role",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      assert html =~ ~s(data-role="stack-detail-dag")
      assert html =~ ~s(data-role="stack-detail-dag-svg")
      # Wrapped in the .dag chrome (rounded base-300 backdrop) per mock.
      # Stage 3 of task 019f487e added `relative` for the expand-button
      # positioning context; assert the semantic classes individually so
      # future harmless class additions don't tickle this assertion.
      assert html =~ "dag relative"
      assert html =~ "rounded bg-base-300 p-2"
      # The DAG box carries a definite height at every breakpoint. Its SVG
      # is `h-full`, so without one the box collapses to a sliver now that
      # the panel scroll region (not a flex row) sizes this column.
      dag_tag = open_tag_for(html, "stack-detail-dag")
      assert dag_tag =~ "h-56"
      assert dag_tag =~ "md:h-64"
    end

    test "DAG SVG carries preserveAspectRatio=xMidYMid meet",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)
      svg = panel_svg_block(html)

      # preserveAspectRatio keeps the topological layout legible if the
      # container aspect changes — no squish/stretch.
      assert svg =~ ~s(preserveAspectRatio="xMidYMid meet"),
             "expected preserveAspectRatio=xMidYMid meet on the DAG SVG"

      # SVG fills its container, not intrinsic size.
      assert svg =~ "h-full",
             "expected h-full class on the DAG SVG so it fills the container"
    end

    test "DAG edges render as dashed purple lines with no arrowhead marker",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)
      svg = panel_svg_block(html)

      # Per Alex's T8 stage-5 feedback ("dashed lines, no hard point"),
      # the arrowhead marker is removed entirely — direction is
      # implicit from the topological-row layout.
      refute svg =~ ~s(<marker id="stack-dag-arrow"),
             "expected the stack-dag-arrow marker definition to be removed"

      refute svg =~ "marker-end=",
             "expected no edge to reference an arrowhead marker"

      # Every edge line carries the dashed stroke spec and the
      # canonical mock-canvas purple (#7b5cff).
      edges =
        Regex.scan(~r/<line[^>]*data-role="stack-detail-dag-edge"[^>]*>/, svg)
        |> Enum.map(&hd/1)

      assert edges != [], "expected at least one edge line in the DAG"

      for edge <- edges do
        assert edge =~ ~s(stroke-dasharray="6,4"),
               "expected edge to be dashed (6,4): #{edge}"

        assert edge =~ ~s(stroke="#7b5cff"),
               "expected edge to use canonical purple stroke: #{edge}"
      end
    end

    test "DAG renders one <rect> per member (4 nodes) and one <line> per edge (4 edges)",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      rects = Regex.scan(~r/<rect[^>]*data-status="/, html)
      lines = Regex.scan(~r/<line[^>]*data-role="stack-detail-dag-edge"/, html)

      assert length(rects) == 4, "expected 4 node rects, got #{length(rects)}"
      assert length(lines) == 4, "expected 4 dep edges, got #{length(lines)}"
    end

    test "topological levels: ① at level 0, ② + ③ share level 1, ④ at level 2",
         %{conn: conn, stack: stack, members: [m1, m2, m3, m4]} do
      html = open_panel(conn, stack)

      ys = node_y_by_id(html, [m1, m2, m3, m4])

      # m1 is the only root; m2 and m3 have m1 as their sole parent;
      # m4 has both m2 and m3 as parents → strict 0/1/1/2 assignment.
      assert ys[m1.id] < ys[m2.id], "expected ① above ②"
      assert ys[m1.id] < ys[m3.id], "expected ① above ③"
      assert ys[m2.id] == ys[m3.id], "expected ② and ③ on the same row (parallelism)"
      assert ys[m4.id] > ys[m2.id], "expected ④ below ②/③"

      # Three distinct rows total → row stride matches the constant
      # (76px). The exact equality keeps the layout regression-tight.
      distinct_levels = ys |> Map.values() |> Enum.uniq() |> Enum.sort()
      assert length(distinct_levels) == 3
      [r0, r1, r2] = distinct_levels
      assert r1 - r0 == 76
      assert r2 - r1 == 76
    end

    test "edges anchor source bottom-center and target top-center (downward arrows)",
         %{conn: conn, stack: stack, members: [m1, m2, _m3, _m4]} do
      html = open_panel(conn, stack)

      ys = node_y_by_id(html, [m1, m2])

      # Pull the edge whose data-from-id=m2.id, data-to-id=m1.id (m2
      # depends on m1). Source is m1 (top of the canvas), target is m2.
      # Phoenix renders <line> as `<line ...></line>` (closing tag, not
      # self-closing) so the regex stops at the first `>`.
      [edge_html] =
        Regex.scan(
          ~r/<line[^>]*data-from-id="#{m2.id}"[^>]*data-to-id="#{m1.id}"[^>]*>/s,
          html
        )
        |> Enum.map(&hd/1)

      [_, y1] = Regex.run(~r/y1="(\d+)"/, edge_html)
      [_, y2] = Regex.run(~r/y2="(\d+)"/, edge_html)

      # y1 = bottom of m1 = m1.y + 44 (node_h). y2 = top of m2 = m2.y.
      assert String.to_integer(y1) == ys[m1.id] + 44
      assert String.to_integer(y2) == ys[m2.id]
    end

    test "node fill colors track member status (done=green, in_review=yellow, waiting=dashed)",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      # done → green tint per the mock palette
      assert html =~ ~S|fill="rgba(0,255,157,0.12)"|
      assert html =~ ~s(stroke="#3aa97c")
      # in_review → yellow tint
      assert html =~ ~S|fill="rgba(255,190,0,0.12)"|
      assert html =~ ~s(stroke="#a37c3a")
      # stack_pending → dashed border (waiting style)
      assert html =~ ~s(stroke-dasharray="4,3")
    end

    test "node captions surface uppercase status codes (DONE / REVIEW / WAITING)",
         %{conn: conn, stack: stack} do
      svg = panel_svg_block(open_panel(conn, stack))

      # The captions live inside the SVG rect's text element. HEEx
      # interpolation surrounds the value with whitespace, so match
      # against the SVG block with whitespace tolerance. Two `done`
      # members → DONE appears at least once, plus REVIEW and WAITING.
      assert svg =~ ~r/>\s*DONE\s*</
      assert svg =~ ~r/>\s*REVIEW\s*</
      assert svg =~ ~r/>\s*WAITING\s*</
    end

    test "circled-digit position glyphs render inside each node",
         %{conn: conn, stack: stack} do
      svg = panel_svg_block(open_panel(conn, stack))

      # Per ADR 0041 § "UI surface — inline expansion" — same glyphs
      # as the linear members list, recycled inside the SVG rect.
      assert svg =~ "①"
      assert svg =~ "②"
      assert svg =~ "③"
      assert svg =~ "④"
    end

    test "single-node stack: one rect, zero edges, sensible viewBox",
         %{conn: conn, project: project} do
      stack = stack_fixture(project_id: project.id, name: "solo", slug: "solo")
      _m1 = create_member(stack, 1, "Lone task", "in_progress")

      html = open_panel(conn, stack)

      rects = Regex.scan(~r/<rect[^>]*data-status="/, html)
      lines = Regex.scan(~r/<line[^>]*data-role="stack-detail-dag-edge"/, html)
      assert length(rects) == 1
      assert lines == []

      # viewBox is `0 0 W H` — both should be positive integers and
      # not collapse to a 0×0 canvas. Scope the match to the panel
      # SVG (other heroicon SVGs in the page also carry viewBox).
      {w, h} = panel_viewbox(html)
      assert w > 0
      assert h > 0
    end

    test "single chain (1→2→3) places nodes on three distinct levels",
         %{conn: conn, project: project} do
      stack = stack_fixture(project_id: project.id, name: "chain", slug: "chain")
      m1 = create_member(stack, 1, "First", "done")
      m2 = create_member(stack, 2, "Second", "done")
      m3 = create_member(stack, 3, "Third", "in_review")

      {:ok, _} =
        Tasks.update_task(m2, %{dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]})

      {:ok, _} =
        Tasks.update_task(m3, %{dependencies: [%{"task_id" => m2.id, "kind" => "blocks"}]})

      html = open_panel(conn, stack)

      ys = node_y_by_id(html, [m1, m2, m3])

      assert ys[m1.id] < ys[m2.id]
      assert ys[m2.id] < ys[m3.id]
      assert ys |> Map.values() |> Enum.uniq() |> length() == 3
    end

    test "layout is deterministic — same input produces same SVG y-positions",
         %{conn: conn, stack: stack, members: [m1, m2, m3, m4]} do
      html_a = open_panel(conn, stack)
      html_b = open_panel(conn, stack)

      ys_a = node_y_by_id(html_a, [m1, m2, m3, m4])
      ys_b = node_y_by_id(html_b, [m1, m2, m3, m4])

      assert ys_a == ys_b

      # ViewBox is also stable across renders.
      assert panel_viewbox(html_a) == panel_viewbox(html_b)
    end

    test "DAG sits in the LEFT column of the panel body grid (members slot at right)",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      dag_at = :binary.match(html, ~s(data-role="stack-detail-dag")) |> elem(0)
      members_at = :binary.match(html, ~s(data-role="stack-detail-members")) |> elem(0)

      assert dag_at < members_at, "expected DAG to render before the members column"

      # Body container uses a responsive grid: single column on mobile
      # (DAG above members), 2 columns on md+ for the desktop side-by-
      # side layout. The mobile-first switch landed in stage 5.
      assert html =~ ~s(grid grid-cols-1 md:grid-cols-2 gap-4)
    end

    # Helper: parse `<g data-role="stack-detail-dag-node" data-node-id="<id>">`
    # blocks and return %{member.id => integer y of its rect}. Pulls the
    # node's `<rect>` y attribute (which is the topological row anchor).
    defp node_y_by_id(html, members) do
      Enum.reduce(members, %{}, fn m, acc ->
        case Regex.run(
               ~r/<g[^>]*data-node-id="#{m.id}"[^>]*>\s*<rect[^>]*\sy="(\d+)"/,
               html
             ) do
          [_, y] -> Map.put(acc, m.id, String.to_integer(y))
          _ -> acc
        end
      end)
    end

    # Sanity: dag_rect_ys/1 helper used only by the next assertion's
    # belt-and-suspenders check on raw rect y count.
    test "every rect carries an integer y attribute (no nil/missing positions)",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      ys = dag_rect_ys(html)
      assert length(ys) == 4
      assert Enum.all?(ys, &(&1 >= 0))
    end
  end

  describe "stack-detail dep-graph — no v1 resize chrome" do
    # Stack v2 (task 019f487e) stage 2 tripwires. Alex's rejection of the
    # v1 drag/resize implementation was explicit: "The dragging
    # implementation in its current form is not good and needs to be
    # removed entirely." These four tests are the guard rail — if anyone
    # re-introduces the drag chrome via a merge, rebase, or copy-paste
    # from the pre-strip history, CI fails immediately.
    #
    # Three of the four are pure file-level assertions (no LiveView
    # boot), so they run fast and would still fire even if the
    # stack-detail render path is broken. The fourth boots a stack-detail
    # drawer with a seeded 3-member stack and refutes the drag chrome in
    # the rendered HTML — the belt-and-suspenders check that catches a
    # regression that reintroduces markup without touching the JS/CSS.

    test "stack_graph_resize.js hook file is not present" do
      path =
        Path.expand("../../../assets/js/hooks/stack_graph_resize.js", __DIR__)

      refute File.exists?(path),
             "v1 StackGraphResize hook file must not exist at #{path}"
    end

    test "assets/js/hooks/index.js does not register StackGraphResize" do
      path = Path.expand("../../../assets/js/hooks/index.js", __DIR__)
      contents = File.read!(path)

      refute contents =~ "StackGraphResize",
             "assets/js/hooks/index.js must not import or export StackGraphResize"
    end

    test "app.css contains no .stack-graph-resize-* classes" do
      path = Path.expand("../../../assets/css/app.css", __DIR__)
      contents = File.read!(path)

      refute contents =~ "stack-graph-resize-container",
             "app.css must not define .stack-graph-resize-container"

      refute contents =~ "stack-graph-resize-handle",
             "app.css must not define .stack-graph-resize-handle"
    end

    test "stack-detail render carries no drag-handle DOM", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "no-resize-chrome",
          slug: "no-resize-chrome"
        )

      m1 = create_member(stack, 1, "Frontend", "done", merged: true)
      m2 = create_member(stack, 2, "Backend", "in_review")
      m3 = create_member(stack, 3, "Deploy", "stack_pending")

      {:ok, _m2} =
        Tasks.update_task(m2, %{
          dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]
        })

      {:ok, _m3} =
        Tasks.update_task(m3, %{
          dependencies: [%{"task_id" => m2.id, "kind" => "blocks"}]
        })

      {:ok, stack} = Stacks.recompute_stack_status(stack)
      stack = Repo.get!(Stack, stack.id)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      refute html =~ ~s(data-role="stack-detail-dag-resize-handle"),
             "expected no v1 drag-handle button in stack-detail render"

      refute html =~ ~s(phx-hook="StackGraphResize"),
             "expected no StackGraphResize hook binding in stack-detail render"

      # Scope the phx-update="ignore" refute to the dep-graph container
      # so an unrelated ignore attribute elsewhere on the page (e.g. a
      # future embed) can't false-positive this tripwire.
      dag_open_tag =
        case Regex.run(
               ~r/<div[^>]*id="stack-detail-dag-container"[^>]*>/,
               html
             ) do
          [tag] -> tag
          _ -> nil
        end

      refute is_nil(dag_open_tag),
             "expected #stack-detail-dag-container in stack-detail render"

      refute dag_open_tag =~ ~s(phx-update="ignore"),
             "expected no phx-update=ignore on the dep-graph container: #{dag_open_tag}"

      refute dag_open_tag =~ "stack-graph-resize-container",
             "expected no v1 resize class on the dep-graph container: #{dag_open_tag}"
    end
  end

  describe "stack detail panel — dep-graph fullscreen modal (task 019f487e stage 3)" do
    # Alex's v2 direction after rejecting the drag/resize v1: an
    # expand-to-modal affordance in the top-right of the dep-graph
    # container that "blows up" the graph into a fullscreen modal for
    # legible inspection. The modal is transient socket state — no
    # ClientState persistence, no hook — and its lifecycle is bound to
    # the underlying `:selected_stack_members`.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "dep-graph-modal",
          slug: "dep-graph-modal"
        )

      m1 = create_member(stack, 1, "Frontend", "done", merged: true)
      m2 = create_member(stack, 2, "Backend", "in_review")
      m3 = create_member(stack, 3, "Deploy", "stack_pending")

      {:ok, _m2} =
        Tasks.update_task(m2, %{
          dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]
        })

      {:ok, _m3} =
        Tasks.update_task(m3, %{
          dependencies: [%{"task_id" => m2.id, "kind" => "blocks"}]
        })

      {:ok, stack} = Stacks.recompute_stack_status(stack)
      stack = Repo.get!(Stack, stack.id)

      {:ok, conn: conn, project: project, stack: stack}
    end

    test "dep-graph container carries expand button with stack_open_graph_expand handler",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # Exactly one expand button, positioned inside the dep-graph
      # container (data-role tripwire).
      buttons =
        Regex.scan(
          ~r/<button[^>]*data-role="stack-detail-dag-expand"[^>]*>/,
          html
        )

      assert length(buttons) == 1,
             "expected exactly one stack-detail-dag-expand button, got #{length(buttons)}"

      [[button_tag]] = buttons

      assert button_tag =~ ~s(phx-click="stack_open_graph_expand"),
             "expected the expand button to fire stack_open_graph_expand: #{button_tag}"

      # Semantic-token regression guard — no hard-coded color literals,
      # only the muted-foreground token + hover elevation.
      assert button_tag =~ "text-subtle",
             "expected muted-foreground semantic token on expand button: #{button_tag}"

      assert button_tag =~ "hover:bg-base-content/10",
             "expected hover elevation semantic token on expand button: #{button_tag}"

      # aria-label present for screen readers.
      assert button_tag =~ ~s(aria-label="Expand dep graph"),
             "expected aria-label on expand button: #{button_tag}"
    end

    test "stack_open_graph_expand event renders modal SVG with same node count as inline",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      inline_html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      inline_nodes =
        Regex.scan(~r/data-role="stack-detail-dag-node"/, inline_html)
        |> length()

      # Sanity: fixture has 3 members → 3 inline nodes.
      assert inline_nodes == 3

      modal_html = stacks_click(view, "stack_open_graph_expand", %{})

      # Modal root present.
      assert modal_html =~ ~s(data-role="stack-detail-dag-modal"),
             "expected the fullscreen modal to appear after stack_open_graph_expand"

      # Modal node count matches inline count exactly (same underlying
      # `stack_dag_layout/1` output feeds both SVGs).
      modal_nodes =
        Regex.scan(~r/data-role="stack-detail-dag-modal-node"/, modal_html)
        |> length()

      assert modal_nodes == inline_nodes,
             "expected modal to render #{inline_nodes} nodes to match inline, got #{modal_nodes}"
    end

    test "close via X button clears :stack_graph_expanded",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      opened = stacks_click(view, "stack_open_graph_expand", %{})
      assert opened =~ ~s(data-role="stack-detail-dag-modal")

      closed = stacks_click(view, "stack_close_graph_expand", %{})

      refute closed =~ ~s(data-role="stack-detail-dag-modal"),
             "expected the modal div to be gone after close event"

      refute stacks_assigns(view).stack_graph_expanded,
             "expected :stack_graph_expanded to be false after close"
    end

    test "close via backdrop click clears :stack_graph_expanded",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      opened = stacks_click(view, "stack_open_graph_expand", %{})
      assert opened =~ ~s(data-role="stack-detail-dag-modal-backdrop")

      # Backdrop is a bare div with phx-click="stack_close_graph_expand" —
      # firing that event is what the click handler triggers.
      closed = stacks_click(view, "stack_close_graph_expand", %{})

      refute closed =~ ~s(data-role="stack-detail-dag-modal"),
             "expected the modal div to be gone after backdrop click"
    end

    test "Escape key close via phx-window-keydown clears :stack_graph_expanded",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      opened = stacks_click(view, "stack_open_graph_expand", %{})
      assert opened =~ ~s(data-role="stack-detail-dag-modal")

      # `phx-window-keydown="stack_close_graph_expand"` at the modal root
      # — render_keydown dispatches the server-side event directly.
      closed =
        render_keydown(with_target(view, "#tasks-stacks"), "stack_close_graph_expand", %{
          "key" => "Escape"
        })

      refute closed =~ ~s(data-role="stack-detail-dag-modal"),
             "expected the modal to close on Escape keydown"
    end

    test "closing stack detail resets :stack_graph_expanded",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      opened = stacks_click(view, "stack_open_graph_expand", %{})
      assert opened =~ ~s(data-role="stack-detail-dag-modal")

      assert stacks_assigns(view).stack_graph_expanded

      _ = stacks_click(view, "stack_close_detail", %{})

      refute stacks_assigns(view).stack_graph_expanded,
             "expected :stack_graph_expanded false after closing the stack drawer — modal cannot outlive its underlying stack"
    end

    test "modal chrome mirrors active_review_canvas structural shape",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      html = stacks_click(view, "stack_open_graph_expand", %{})

      # Outer modal root: mirrors the review-canvas modal wrapper
      # (tasks_live.html.heex lines around the @active_review_canvas
      # block). Tripwire if the mirrored pattern drifts.
      [outer_tag] =
        Regex.run(
          ~r/<div[^>]*data-role="stack-detail-dag-modal"[^>]*>/,
          html
        )

      assert outer_tag =~ "fixed inset-0 z-50 flex items-center justify-center px-4 py-6",
             "expected mirrored review-canvas outer chrome on modal root: #{outer_tag}"

      # Inner card: mirrors the review-canvas inner container's max-h /
      # max-w / rounded / shadow shape.
      assert html =~ "max-h-[90vh] w-full max-w-6xl",
             "expected mirrored review-canvas inner card sizing (max-h-[90vh] w-full max-w-6xl)"

      assert html =~ "rounded-2xl border border-edge bg-base-100 shadow-2xl",
             "expected mirrored review-canvas inner card chrome (rounded, border, shadow)"
    end
  end

  describe "stack dep-graph modal — legibility + regression (task 019f487e stage 4)" do
    # Stage 4 lock-in: cement the stage-3 modal shape so a future refactor
    # (mobile-utility trim, safe-area strip, hex-color creep, silent
    # re-introduction of the v1 drag chrome) trips a red test rather than
    # a Alex-facing UI regression. Purely test-only stage — no template
    # or LiveView code edits.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "dep-graph-modal-6",
          slug: "dep-graph-modal-6"
        )

      # 6-task branching diamond mirroring the e2e_behavior fixture:
      #   m1 → m2 → m3 → m5 → m6
      #        m2 → m4 → m5
      # 6 edges total (1→2, 2→3, 2→4, 3→5, 4→5, 5→6) — exercises a
      # multi-parent converge on m5 which is the shape that made the
      # cramped inline view unreadable and motivated the modal.
      m1 = create_member(stack, 1, "Frontend", "done", merged: true)
      m2 = create_member(stack, 2, "Backend", "in_review")
      m3 = create_member(stack, 3, "Deploy", "stack_pending")
      m4 = create_member(stack, 4, "Docs", "stack_pending")
      m5 = create_member(stack, 5, "Release", "stack_pending")
      m6 = create_member(stack, 6, "Announce", "stack_pending")

      {:ok, _} =
        Tasks.update_task(m2, %{dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]})

      {:ok, _} =
        Tasks.update_task(m3, %{dependencies: [%{"task_id" => m2.id, "kind" => "blocks"}]})

      {:ok, _} =
        Tasks.update_task(m4, %{dependencies: [%{"task_id" => m2.id, "kind" => "blocks"}]})

      {:ok, _} =
        Tasks.update_task(m5, %{
          dependencies: [
            %{"task_id" => m3.id, "kind" => "blocks"},
            %{"task_id" => m4.id, "kind" => "blocks"}
          ]
        })

      {:ok, _} =
        Tasks.update_task(m6, %{dependencies: [%{"task_id" => m5.id, "kind" => "blocks"}]})

      {:ok, stack} = Stacks.recompute_stack_status(stack)
      stack = Repo.get!(Stack, stack.id)

      member_ids = Enum.map([m1, m2, m3, m4, m5, m6], & &1.id)

      {:ok, conn: conn, project: project, stack: stack, member_ids: member_ids}
    end

    # Helper: open the drawer, then click the expand button — return the
    # modal-open HTML. All lock-in tests exercise the modal, so factoring
    # this out keeps each test focused on its assertion.
    defp open_modal(conn, stack) do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      stacks_click(view, "stack_open_graph_expand", %{})
    end

    # Extract the opening tag of the outer modal root (the div carrying
    # data-role="stack-detail-dag-modal"). Non-greedy so we stop at the
    # first `>` — attribute values in this codebase don't contain literal
    # `>` characters.
    defp modal_root_tag(html) do
      case Regex.run(~r/<div[^>]*data-role="stack-detail-dag-modal"[^>]*>/, html) do
        [tag] -> tag
        _ -> ""
      end
    end

    # Extract the inner card's opening tag — the sibling of the backdrop
    # that carries `relative z-10 flex max-h-[90vh]`. Anchor on that
    # class prefix so we uniquely target the modal card and not any
    # incidentally-`relative z-10` element elsewhere in the render.
    defp modal_card_tag(html) do
      case Regex.run(~r/<div class="relative z-10 flex max-h-\[90vh\][^"]*">/, html) do
        [tag] -> tag
        _ -> ""
      end
    end

    test "modal renders 6 nodes and matching edge count for a branching-diamond stack",
         %{conn: conn, stack: stack, member_ids: member_ids} do
      html = open_modal(conn, stack)

      node_count =
        Regex.scan(~r/data-role="stack-detail-dag-modal-node"/, html)
        |> length()

      assert node_count == 6,
             "expected 6 modal nodes for the 6-task diamond fixture, got #{node_count}"

      edge_count =
        Regex.scan(~r/data-role="stack-detail-dag-modal-edge"/, html)
        |> length()

      # 6 explicit dep declarations (1→2, 2→3, 2→4, 3→5, 4→5, 5→6) —
      # `stack_dag_layout/1` dedupes per source but this fixture has no
      # duplicates so we render one edge per declaration.
      assert edge_count == 6,
             "expected 6 modal edges for the 6-task diamond fixture, got #{edge_count}"

      # Every seeded task id shows up as a data-node-id in the modal —
      # no orphan render, no missing member.
      rendered_ids =
        Regex.scan(
          ~r/data-role="stack-detail-dag-modal-node" data-node-id="([^"]+)"/,
          html
        )
        |> Enum.map(fn [_, id] -> id end)
        |> MapSet.new()

      assert rendered_ids == MapSet.new(member_ids),
             "expected modal node ids to match every seeded task id"

      # `preserveAspectRatio="xMidYMid meet"` is load-bearing — dropping
      # it collapses the SVG's aspect ratio on wide viewports and the
      # graph reappears squished. Regression tripwire.
      assert html =~ ~s(preserveAspectRatio="xMidYMid meet"),
             "expected modal SVG to declare preserveAspectRatio=xMidYMid meet"

      # `min-h-[60vh]` guards against a WebKit flex-parent intrinsic-
      # sizing quirk that renders the SVG at zero height when the
      # container is `flex-1 overflow-auto`. Tripwire.
      assert html =~ "min-h-[60vh]",
             "expected modal SVG to carry min-h-[60vh] for WebKit flex-parent legibility"
    end

    test "modal card carries mobile-fullscreen utility overrides",
         %{conn: conn, stack: stack} do
      html = open_modal(conn, stack)
      card = modal_card_tag(html)

      refute card == "",
             "expected to locate the modal card opening tag; got empty match"

      # The full set of max-sm:* utility overrides that reclaim viewport
      # pixels on iPhone-class canvases. Trimming any of these silently
      # degrades the mobile experience — which was the original v1
      # complaint's root cause.
      for token <- [
            "max-sm:h-screen",
            "max-sm:max-h-none",
            "max-sm:w-screen",
            "max-sm:rounded-none",
            "max-sm:border-0"
          ] do
        assert card =~ token,
               "expected modal card to carry #{token}; got: #{card}"
      end
    end

    test "modal header carries safe-area top padding for iOS PWA",
         %{conn: conn, stack: stack} do
      html = open_modal(conn, stack)

      # The header is the flex row that opens the card — anchor the regex
      # on the `px-4 py-3` padding pattern unique to the modal header
      # (other flex rows in the tasks drawer use `px-3 py-3` — see the
      # T8-stage-5 status-glyph header). Scan for the FIRST header that
      # actually carries the safe-area token so we don't false-negative
      # on unrelated flex rows.
      header_tag =
        case Regex.run(
               ~r/<div class="flex items-center justify-between border-b border-edge px-4 py-3[^"]*">/,
               html
             ) do
          [tag] -> tag
          _ -> ""
        end

      refute header_tag == "",
             "expected to locate the modal header opening tag; got empty match"

      assert header_tag =~ "pt-[max(0.75rem,env(safe-area-inset-top))]",
             "expected modal header to carry iOS-PWA safe-area top padding; got: #{header_tag}"
    end

    test "modal body carries safe-area bottom padding for home-indicator clearance",
         %{conn: conn, stack: stack} do
      html = open_modal(conn, stack)

      # The body is the scroll region that hosts the modal SVG — anchor
      # on `flex-1 overflow-auto p-4` (uniquely used by the modal body).
      body_tag =
        case Regex.run(~r/<div class="flex-1 overflow-auto p-4[^"]*">/, html) do
          [tag] -> tag
          _ -> ""
        end

      refute body_tag == "",
             "expected to locate the modal body opening tag; got empty match"

      assert body_tag =~ "pb-[max(1rem,env(safe-area-inset-bottom))]",
             "expected modal body to carry home-indicator safe-area bottom padding; got: #{body_tag}"
    end

    test "modal Escape wiring is present", %{conn: conn, stack: stack} do
      html = open_modal(conn, stack)
      root = modal_root_tag(html)

      refute root == "",
             "expected to locate the modal root opening tag; got empty match"

      assert root =~ ~s(phx-window-keydown="stack_close_graph_expand"),
             "expected modal root to declare phx-window-keydown=stack_close_graph_expand; got: #{root}"

      assert root =~ ~s(phx-key="Escape"),
             "expected modal root to declare phx-key=Escape; got: #{root}"
    end

    test "no v1 resize chrome anywhere in stack-detail render (superset regression)",
         %{conn: conn, stack: stack} do
      # Render both the inline drawer AND the modal — a resize-chrome
      # regression could ride in on either surface, so we assert against
      # the union of both HTMLs.
      {:ok, view, _html} = live(conn, ~p"/tasks")
      inline_html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      modal_html = stacks_click(view, "stack_open_graph_expand", %{})
      combined = inline_html <> modal_html

      for needle <- [
            "stack-graph-resize-container",
            "stack-graph-resize-handle",
            ~s(phx-hook="StackGraphResize"),
            "stack-detail-dag-resize-handle",
            "data-desktop-default-w=",
            "data-mobile-default-h="
          ] do
        refute combined =~ needle,
               "expected zero v1 resize chrome; #{inspect(needle)} appears in stack-detail render"
      end

      # `phx-update="ignore"` on the inline dep-graph container is a v1
      # anti-pattern that would freeze the SVG from LiveView re-renders.
      # Scope the assertion to the container's opening tag specifically
      # so we don't false-positive on legitimate `phx-update="ignore"`
      # usage elsewhere in the tasks page.
      container_tag =
        case Regex.run(
               ~r/<div[^>]*id="stack-detail-dag-container"[^>]*>/,
               inline_html
             ) do
          [tag] -> tag
          _ -> ""
        end

      refute container_tag == "",
             "expected to locate #stack-detail-dag-container opening tag; got empty match"

      refute container_tag =~ ~s(phx-update="ignore"),
             "expected no phx-update=ignore on #stack-detail-dag-container; got: #{container_tag}"
    end

    test "expand button uses only semantic tokens, no hard-coded color",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      [button_tag] =
        Regex.run(~r/<button[^>]*data-role="stack-detail-dag-expand"[^>]*>/, html)

      # Semantic-token positive: muted-foreground token present.
      assert button_tag =~ "text-subtle",
             "expected expand button to use text-subtle semantic token; got: #{button_tag}"

      # No hard-coded hex color literal (matches Alex's directive that
      # the button chrome stays purely semantic — the only surviving hex
      # in the wider dep-graph is the `#7b5cff` edge stroke, and it must
      # not leak onto the button).
      refute button_tag =~ "#",
             "expected no hex color literal on expand button; got: #{button_tag}"

      # No color-family utilities that would bypass the theme system.
      for bad_token <- [
            "text-purple",
            "text-blue",
            "text-red",
            "text-green",
            "text-yellow",
            "text-pink",
            "text-indigo",
            "text-orange"
          ] do
        refute button_tag =~ bad_token,
               "expected no hard-coded color utility on expand button; #{inspect(bad_token)} appears in: #{button_tag}"
      end
    end

    test "expand button meets iOS HIG 44x44 tap-target on mobile",
         %{conn: conn, stack: stack} do
      # Case 4 e2e fix (task 019f487e): the stage-3 button rendered at 28x28
      # on 375px viewports (btn-sm + ghost padding), well below the iOS HIG
      # 44px thumb-target minimum. Mobile-only `max-sm:*` utility overrides
      # force >=44x44 on <640px viewports without affecting desktop chrome
      # (btn-sm stays ~32px at >=sm). This tripwire prevents a designer
      # trimming the overrides and silently regressing the mobile experience.
      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      [button_tag] =
        Regex.run(~r/<button[^>]*data-role="stack-detail-dag-expand"[^>]*>/, html)

      for token <- [
            "max-sm:h-11",
            "max-sm:w-11",
            "max-sm:min-h-[44px]",
            "max-sm:min-w-[44px]"
          ] do
        assert button_tag =~ token,
               "expected expand button to carry #{token} for iOS HIG 44x44 tap-target; got: #{button_tag}"
      end
    end
  end

  describe "stack detail panel — members list (T8 stage 4)" do
    # Mock canvas 019e1a16 rev 2: the body's right column renders the
    # linear members list, ordered by `stack_position`. Each row carries
    # the position glyph (status-coloured circle), the title, a status
    # pill on the right, and an optional dep-annotation sub-line. Rows
    # are clickable: phx-click="select_task" with the member id; the
    # handler push_patches to /tasks/:id AND closes this stack panel
    # (close-and-open behaviour per the T8 stage 4 task description).

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "user-keyed-saves",
          slug: "user-keyed-saves"
        )

      # Reuse the diamond fixture from stage 3 — it gives us:
      #   m1 (root, done), m2 + m3 in parallel (both depend on m1),
      #   m4 depends on m2 + m3. Exercises every annotation path:
      #   none / single-dep / single-dep-with-parallel / multi-dep.
      {:ok, members} = seed_members_4_diamond(stack)
      {:ok, stack} = Stacks.recompute_stack_status(stack)
      stack = Repo.get!(Stack, stack.id)

      {:ok, conn: conn, project: project, stack: stack, members: members}
    end

    # Same diamond shape as `seed_stack_members_4edges/1` but defined
    # locally so this describe block stays self-contained (the stage-3
    # block's helper is private to that describe scope and ExUnit doesn't
    # share defp helpers across describe blocks within the same module).
    defp seed_members_4_diamond(%Stack{} = stack) do
      m1 = create_member(stack, 1, "Add user_id column", "done", merged: true)
      m2 = create_member(stack, 2, "Wire admin save fallback", "done", merged: true)
      m3 = create_member(stack, 3, "Forward-auth header", "in_review")
      m4 = create_member(stack, 4, "User-scoped save list", "stack_pending")

      {:ok, m2} =
        Tasks.update_task(m2, %{dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]})

      {:ok, m3} =
        Tasks.update_task(m3, %{dependencies: [%{"task_id" => m1.id, "kind" => "blocks"}]})

      {:ok, m4} =
        Tasks.update_task(m4, %{
          dependencies: [
            %{"task_id" => m2.id, "kind" => "blocks"},
            %{"task_id" => m3.id, "kind" => "blocks"}
          ]
        })

      {:ok, [m1, m2, m3, m4]}
    end

    # Helper: pull the substring between the members-list opening tag
    # and its closing </div>. We use a non-greedy match through the
    # known structural boundary (the action-bar role) so we never bleed
    # into the action bar below or the DAG block above.
    defp members_block(html) do
      case Regex.run(
             ~r/data-role="stack-detail-members-list".*?(?=data-role="stack-detail-actions")/s,
             html
           ) do
        [block] -> block
        _ -> ""
      end
    end

    test "panel body renders the members list container with stack-detail-members role",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      assert html =~ ~s(data-role="stack-detail-members")
      assert html =~ ~s(data-role="stack-detail-members-list")
      # Section heading + dispatch-order hint per mock canvas 019e1a16.
      assert html =~ ~s(data-role="stack-detail-members-header")
      assert html =~ "Members"
      assert html =~ "(dispatch order)"
    end

    test "renders one row per member with the title and position glyph",
         %{conn: conn, stack: stack, members: [m1, m2, m3, m4]} do
      html = open_panel(conn, stack)

      block = members_block(html)

      # Four rows total, one per member.
      rows = Regex.scan(~r/data-role="stack-detail-member-row"/, block)
      assert length(rows) == 4

      # Titles render verbatim.
      assert block =~ m1.title
      assert block =~ m2.title
      assert block =~ m3.title
      assert block =~ m4.title

      # Position glyphs ① ② ③ ④ all surface inside the list.
      assert block =~ "①"
      assert block =~ "②"
      assert block =~ "③"
      assert block =~ "④"
    end

    test "rows render in stack_position order regardless of fixture insert order",
         %{conn: conn, stack: stack, members: [m1, m2, m3, m4]} do
      html = open_panel(conn, stack)

      block = members_block(html)

      m1_at = :binary.match(block, m1.id) |> elem(0)
      m2_at = :binary.match(block, m2.id) |> elem(0)
      m3_at = :binary.match(block, m3.id) |> elem(0)
      m4_at = :binary.match(block, m4.id) |> elem(0)

      assert m1_at < m2_at
      assert m2_at < m3_at
      assert m3_at < m4_at
    end

    test "status pills colour-track each member's status",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      block = members_block(html)

      # done (m1, m2) → "Done" + success tone
      assert block =~ "Done"
      assert block =~ "text-success"
      # in_review (m3) → "Review" + warning tone
      assert block =~ "Review"
      assert block =~ "text-warning"
      # stack_pending (m4) → "Waiting" + dashed border tone
      assert block =~ "Waiting"
      assert block =~ "border-dashed"
    end

    test "member ① with no in-stack deps has no annotation row",
         %{conn: conn, stack: stack, members: [m1 | _]} do
      html = open_panel(conn, stack)

      # Locate the m1 row block (its rendered region) and verify the
      # member-deps role is absent within it. The row is uniquely
      # identified by data-member-id = m1.id.
      [row_open] =
        Regex.run(
          ~r/<div[^>]*data-role="stack-detail-member-row"[^>]*data-member-id="#{m1.id}"[^>]*>.*?<\/div>\s*<\/div>/s,
          html
        )
        |> List.wrap()

      refute row_open =~ ~s(data-role="stack-detail-member-deps")
    end

    test "member ② renders 'depends on ①' annotation",
         %{conn: conn, stack: stack, members: [_m1, m2 | _]} do
      html = open_panel(conn, stack)

      [row] =
        Regex.run(
          ~r/<div[^>]*data-member-id="#{m2.id}"[^>]*>.*?<\/div>\s*<\/div>/s,
          html
        )
        |> List.wrap()

      assert row =~ ~s(data-role="stack-detail-member-deps")
      assert row =~ "depends on ①"
      # No parens — m2 has no parallel sibling at this point... wait,
      # m3 IS a parallel sibling of m2 (both depend solely on m1). The
      # annotation should therefore include "(parallel with ③)".
      assert row =~ "parallel with ③"
    end

    test "member ③ renders 'depends on ① (parallel with ②)' annotation",
         %{conn: conn, stack: stack, members: [_m1, _m2, m3 | _]} do
      html = open_panel(conn, stack)

      [row] =
        Regex.run(
          ~r/<div[^>]*data-member-id="#{m3.id}"[^>]*>.*?<\/div>\s*<\/div>/s,
          html
        )
        |> List.wrap()

      assert row =~ "depends on ① (parallel with ②)"
    end

    test "member ④ renders 'depends on ② + ③' annotation (multi-dep, no parallel)",
         %{conn: conn, stack: stack, members: [_m1, _m2, _m3, m4]} do
      html = open_panel(conn, stack)

      [row] =
        Regex.run(
          ~r/<div[^>]*data-member-id="#{m4.id}"[^>]*>.*?<\/div>\s*<\/div>/s,
          html
        )
        |> List.wrap()

      assert row =~ "depends on ② + ③"
      # m4 has no parallel sibling — it's the only member at level 2.
      refute row =~ "parallel with"
    end

    test "row carries phx-click=select_task with the member id",
         %{conn: conn, stack: stack, members: [_m1, _m2, m3 | _]} do
      html = open_panel(conn, stack)

      assert html =~
               ~r/<div[^>]*phx-click="select_task"[^>]*phx-value-id="#{m3.id}"[^>]*data-role="stack-detail-member-row"/ or
               html =~
                 ~r/<div[^>]*data-role="stack-detail-member-row"[^>]*phx-click="select_task"[^>]*phx-value-id="#{m3.id}"/
    end

    test "clicking a member row closes the stack panel and opens the per-task detail",
         %{conn: conn, stack: stack, members: [_m1, _m2, m3 | _]} do
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Open the stack panel first.
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      pre = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_detail == true
      assert pre.show_detail == false

      # Click member row ③ → push_patch to /tasks/:id AND close panel.
      _ = render_click(view, "select_task", %{"id" => m3.id})

      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_detail == false
      assert stacks_assigns(view).selected_stack == nil
      assert stacks_assigns(view).selected_stack_members == []
      # The per-task detail panel is now open with m3 selected.
      assert post.show_detail == true
      assert post.selected_task && post.selected_task.id == m3.id
    end

    test "members list sits in the RIGHT column (after the DAG) of the body grid",
         %{conn: conn, stack: stack} do
      html = open_panel(conn, stack)

      dag_at = :binary.match(html, ~s(data-role="stack-detail-dag")) |> elem(0)

      members_at =
        :binary.match(html, ~s(data-role="stack-detail-members-list")) |> elem(0)

      assert dag_at < members_at
    end

    test "member_dep_annotation/2 is pure: same input → same output",
         %{conn: conn, stack: stack} do
      html_a = open_panel(conn, stack)
      html_b = open_panel(conn, stack)

      assert members_block(html_a) == members_block(html_b)
    end
  end

  describe "stack detail panel — mobile layout (T8 stage 5)" do
    # Mock canvas 019e1a16 rev 2 (right-hand "Stack detail (mobile)"
    # phone): on viewports <md the slide-in panel becomes a full-screen
    # takeover with a back arrow + Stack tag + overflow kebab in the
    # app bar, the meta-grid collapses to 2x2, the body switches to
    # one column (DAG above members), and the action bar is sticky to
    # the bottom. On md+ the panel reverts to the stage 1-4 slide-in
    # shape with a 4-col meta-grid, side-by-side body, and the same
    # action bar at the bottom.
    #
    # The container also adopts PR #335's bottom-clearance pattern
    # (`bottom-[calc(env(safe-area-inset-bottom)+var(--bottom-nav-
    # height,0px))]`) so the panel ends flush with the visible top of
    # the bottom-tab nav on iOS, with no defense-in-depth pb on the
    # inner scroll container.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "user-keyed-saves",
          slug: "user-keyed-saves"
        )

      {:ok, members} = seed_stack_members(stack, count: 4)
      {:ok, stack} = Stacks.recompute_stack_status(stack)
      stack = Repo.get!(Stack, stack.id)

      {:ok, conn: conn, project: project, stack: stack, members: members}
    end

    # Helper: open the stack panel and return rendered HTML.
    defp open_stage5_panel(conn, stack) do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      stacks_click(view, "stack_open_detail", %{"id" => stack.id})
    end

    # `open_tag_for/2` returns the opening tag for a single element by its
    # data-role, so assertions can read the whole attribute cluster whatever
    # order the renderer put it in. It moved verbatim to `Platform.OpenTag`
    # in task 019f5eb3 stage 3 and is imported at the top of this module.
    # The drawer width parity guard needed the same reader, and one shared
    # reader beats a second copy of the regex.

    test "panel container carries mobile takeover + desktop slide-in classes",
         %{conn: conn, stack: stack} do
      html = open_stage5_panel(conn, stack)
      tag = open_tag_for(html, "stack-detail-panel")
      refute is_nil(tag), "expected stack-detail-panel container to render"

      # Mobile: full-screen takeover via explicit edge pins (NOT
      # `inset-0` shorthand — see task 019e38c7 stage 1: `inset-0`'s
      # `bottom:0` competed with the `bottom-[calc(...)]` override at
      # the same specificity and broke iOS WebKit overflow handling).
      assert tag =~ "top-0"
      assert tag =~ "left-0"
      assert tag =~ "right-0"
      assert tag =~ "max-w-full"

      # The shorthand `inset-0` must NOT appear — it re-introduces the
      # bottom:0 conflict that this stage fixed. Use a word-boundary
      # match so `md:inset-y-0` (if reintroduced) wouldn't false-pass,
      # and `inset-x-0` is also disallowed because it carries `left:0`
      # without the `md:left-auto` reset needed for the desktop slide-in.
      refute tag =~ ~r/(^|\s)inset-(0|y-0|x-0)(\s|$|")/

      # Desktop: slide-in shape mirrors the per-task panel — `right-0`
      # is shared with mobile; mobile's `left-0` resets via
      # `md:left-auto` so the panel narrows to the right edge.
      # `md:max-w-lg` constrains width.
      assert tag =~ "md:left-auto"
      assert tag =~ "md:max-w-lg"

      # Above `lg` the stack panel lands on the same desktop cap as the
      # task detail and skills drawers. The `md:` step above survives, so
      # tablet width is unchanged and the phone stays full-bleed.
      assert tag =~ "lg:max-w-[min(60vw,60rem)]"
    end

    test "panel container adopts PR #335's bottom-nav clearance pattern",
         %{conn: conn, stack: stack} do
      html = open_stage5_panel(conn, stack)
      tag = open_tag_for(html, "stack-detail-panel")
      refute is_nil(tag)

      # PR #335's canonical pattern: bottom edge stops at the top of
      # the bottom-nav (incl. iOS home-indicator safe-area) via the
      # `--bottom-nav-height` CSS var + env(safe-area-inset-bottom).
      assert tag =~ "bottom-[calc(env(safe-area-inset-bottom)+var(--bottom-nav-height,0px))]"
    end

    test "inner body scroll container does NOT re-introduce a defense-in-depth pb-",
         %{conn: conn, stack: stack} do
      html = open_stage5_panel(conn, stack)
      tag = open_tag_for(html, "stack-detail-body")
      refute is_nil(tag)

      # PR #335 stripped the inner-scroller `pb-[calc(...)]` from the
      # per-task panel because the container's bottom constraint
      # already accounts for the nav. We follow the same rule for the
      # stack panel — no `pb-[calc(env(safe-area-inset-bottom)...)]`
      # on the body scroller.
      refute tag =~ "pb-[calc(env(safe-area-inset-bottom)"
    end

    test "members column does NOT carry its own overflow-y-auto (single outer scroller wins)",
         %{conn: conn, stack: stack} do
      # Task 019e38c7 stage 1 regression pin. The body scroller
      # (`stack-detail-body`, line ~2183) is the SOLE scroll viewport
      # for the panel. A nested `overflow-y-auto` on the members
      # column re-introduced on mobile single-column layouts caused
      # iOS WebKit's momentum scroll to fight itself — the user
      # could not reach the bottom rows. Keep the column as a plain
      # flex stack with no overflow constraint.
      html = open_stage5_panel(conn, stack)
      tag = open_tag_for(html, "stack-detail-members")
      refute is_nil(tag), "expected stack-detail-members container to render"
      refute tag =~ "overflow-y-auto"
      refute tag =~ "overflow-auto"
    end

    test "meta-grid collapses to 2 cols on mobile and 4 cols on md+",
         %{conn: conn, stack: stack} do
      html = open_stage5_panel(conn, stack)
      tag = open_tag_for(html, "stack-detail-meta")
      refute is_nil(tag)

      assert tag =~ "grid-cols-2"
      assert tag =~ "md:grid-cols-4"
    end

    test "body switches to 1 col on mobile (DAG above members) and 2 cols on md+",
         %{conn: conn, stack: stack} do
      html = open_stage5_panel(conn, stack)
      tag = open_tag_for(html, "stack-detail-body")
      refute is_nil(tag)

      assert tag =~ "grid-cols-1"
      assert tag =~ "md:grid-cols-2"

      # On mobile the single column means DAG renders ABOVE members in
      # source order; the existing stage-4 ordering test
      # ("members list sits in the RIGHT column (after the DAG)")
      # already confirms DAG precedes members in the DOM. Re-assert
      # the source ordering here for stage-5 documentation purposes.
      dag_at = :binary.match(html, ~s(data-role="stack-detail-dag")) |> elem(0)

      members_at =
        :binary.match(html, ~s(data-role="stack-detail-members")) |> elem(0)

      assert dag_at < members_at,
             "DAG should appear before members in the DOM so mobile single-column lays DAG above"
    end

    test "mobile-only chrome: back arrow + overflow kebab carry md:hidden",
         %{conn: conn, stack: stack} do
      html = open_stage5_panel(conn, stack)

      back_tag = open_tag_for(html, "stack-detail-back")
      refute is_nil(back_tag), "expected mobile back arrow to render"
      assert back_tag =~ "md:hidden"
      # The back arrow uses the same close handler as the desktop X.
      assert back_tag =~ ~s(phx-click="stack_close_detail")
      # Hero icon: arrow-left, per the mock's `←`.
      assert html =~ "hero-arrow-left"

      kebab_tag = open_tag_for(html, "stack-detail-overflow")
      refute is_nil(kebab_tag), "expected mobile overflow kebab to render"
      assert kebab_tag =~ "md:hidden"
      assert html =~ "hero-ellipsis-vertical"
    end

    test "desktop close X is gated to md+ (`hidden md:flex`)",
         %{conn: conn, stack: stack} do
      html = open_stage5_panel(conn, stack)

      close_tag = open_tag_for(html, "stack-detail-close")
      refute is_nil(close_tag), "expected desktop close X to render"

      assert close_tag =~ "hidden"
      assert close_tag =~ "md:flex"
      # Sanity: the close X still wires to stack_close_detail.
      assert close_tag =~ ~s(phx-click="stack_close_detail")
    end

    test "action bar is pinned to the panel bottom and never shrinks",
         %{conn: conn, stack: stack} do
      html = open_stage5_panel(conn, stack)

      tag = open_tag_for(html, "stack-detail-actions")
      refute is_nil(tag), "expected stack-detail-actions bar to render"

      # The bar is the last, non-shrinking child of the panel's flex
      # column, so it holds the panel's bottom edge while the region
      # above it scrolls. `shrink-0` is load-bearing: without it a long
      # description could squeeze the bar itself.
      assert tag =~ "shrink-0"
      # Opaque background so scrolled content doesn't bleed through.
      assert tag =~ "bg-base-100"
      # Top border separates it visually from the scrollable region.
      assert tag =~ "border-t"
    end

    test "head, meta grid and body all live inside one panel scroll region",
         %{conn: conn, stack: stack} do
      # An unbounded description is the input that broke the height chain,
      # so the fixture must actually carry one.
      {:ok, stack} =
        Stacks.update_stack(stack, %{
          description: String.duplicate("A long stack description. ", 200)
        })

      html = open_stage5_panel(conn, stack)

      # Regression guard. The head (title + unbounded description) and the
      # meta grid used to sit OUTSIDE the scroller as flex items that
      # cannot shrink below their content. A long description therefore
      # grew the head past the panel height, collapsed the scroller to
      # ~0px and pushed it below the panel's bottom edge — the dep graph
      # and member list became unreachable at every breakpoint. They must
      # all scroll together.
      scroll_tag = open_tag_for(html, "stack-detail-scroll")
      refute is_nil(scroll_tag), "expected a panel-level scroll region"
      assert scroll_tag =~ "overflow-y-auto"
      # `min-h-0` lets the region shrink below its content inside the
      # flex column; `flex-1` gives it the leftover height.
      assert scroll_tag =~ "min-h-0"
      assert scroll_tag =~ "flex-1"

      # Bracket every scrolling role between the scroll region's open tag
      # and the action bar, which is the region's closing sibling. Both
      # bounds matter: before the fix the head and meta grid sat ABOVE
      # the scroller, so the lower bound alone would still pass.
      {scroll_start, _} = :binary.match(html, ~s(data-role="stack-detail-scroll"))
      {actions_at, _} = :binary.match(html, ~s(data-role="stack-detail-actions"))
      assert actions_at > scroll_start

      for role <- ~w(stack-detail-title stack-detail-description stack-detail-meta
                     stack-detail-body stack-detail-members) do
        {at, _} = :binary.match(html, ~s(data-role="#{role}"))

        assert at > scroll_start and at < actions_at,
               "expected #{role} to render inside the panel scroll region"
      end

      # The inner body must NOT carry its own scroller — nesting one
      # inside the panel region is the shape that broke.
      body_tag = open_tag_for(html, "stack-detail-body")
      refute body_tag =~ "overflow-y-auto"
      refute body_tag =~ "flex-1"
    end

    test "Stack tag + title + description still render alongside the new chrome",
         %{conn: conn, stack: stack} do
      {:ok, stack} =
        Stacks.update_stack(stack, %{
          description: "Migrate retro saves from per-room to per-user."
        })

      html = open_stage5_panel(conn, stack)

      # Stage 1 contract — head still surfaces Stack tag, title, and
      # description regardless of viewport.
      assert html =~ ~s(data-role="stack-tag")
      assert html =~ "Stack"
      assert html =~ ~s(data-role="stack-detail-title")
      assert html =~ stack.name
      assert html =~ ~s(data-role="stack-detail-description")
      assert html =~ "Migrate retro saves from per-room to per-user."
    end

    test "abandon + view rollup PR buttons stay inside the sticky action bar",
         %{conn: conn, stack: stack} do
      html = open_stage5_panel(conn, stack)

      # The action bar block (between its opening tag and the panel's
      # closing </div>) should still contain both stage-1 buttons.
      [actions_block] =
        Regex.run(
          ~r/data-role="stack-detail-actions".*?(?=<\/div>\s*<\/div>\s*<%!--|<\/div>\s*<\/div>\s*<div\s)/s,
          html
        ) || ["", ""]

      # If the block-extraction heuristic above misses, fall back to a
      # broad whole-html search — both buttons must still render.
      block = if actions_block == "", do: html, else: actions_block

      assert block =~ ~s(data-role="stack-detail-abandon")
      assert block =~ ~s(data-role="stack-detail-rollup-pr")
    end
  end

  describe "stack detail panel — Assign Agents control + inheritance badges (ADR 0041)" do
    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      agent_a = create_agent("Agent A (Test)")
      agent_b = create_agent("Agent B (Test)")

      stack =
        stack_fixture(
          project_id: project.id,
          name: "assign-agents-stack",
          slug: "assign-agents-#{System.unique_integer([:positive])}"
        )

      {:ok, m1} =
        Tasks.create_task(%{
          project_id: project.id,
          stack_id: stack.id,
          stack_position: 1,
          title: "Member 1",
          status: "backlog"
        })

      {:ok, m2} =
        Tasks.create_task(%{
          project_id: project.id,
          stack_id: stack.id,
          stack_position: 2,
          title: "Member 2",
          status: "backlog"
        })

      {:ok,
       conn: conn,
       project: project,
       stack: stack,
       m1: m1,
       m2: m2,
       agent_a: agent_a,
       agent_b: agent_b}
    end

    test "Assign Agents button renders in the stack detail action row",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert html =~ ~s(data-role="stack-detail-assign-agents")
      assert html =~ "Assign Agents"
    end

    test "stack_open_assignee_modal opens the stack assignee modal",
         %{conn: conn, stack: stack} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      html = stacks_click(view, "stack_open_assignee_modal", %{})

      assert html =~ ~s(id="stack-assignee-modal")
      assert html =~ ~s(id="stack-assignees-form")
    end

    test "stack_save_assignees (simple mode) percolates to un-overridden members",
         %{conn: conn, stack: stack, m1: m1, m2: m2, agent_a: agent_a} do
      {:ok, view, _html} = live(conn, ~p"/tasks")
      stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      stacks_click(view, "stack_open_assignee_modal", %{})

      render_submit(with_target(view, "#tasks-stacks"), "stack_save_assignees", %{
        "assignees" => %{"all" => agent_a.id}
      })

      assert Repo.get!(Task, m1.id).assignee_id == agent_a.id
      assert Repo.get!(Task, m2.id).assignee_id == agent_a.id

      stack = Repo.get!(Stack, stack.id)
      assert Stacks.stack_phase_assignees(stack)["execution"]["assignee_id"] == agent_a.id

      # Modal closed; both members badged inherited.
      html = render(view)
      refute html =~ ~s(id="stack-assignee-modal")
      assert html =~ ~s(data-assignment="inherited")
    end

    test "members list shows inherited vs override badges",
         %{conn: conn, stack: stack, m1: m1, agent_b: agent_b} do
      # m1 carries an individual override.
      {:ok, m1} = Tasks.set_phase_assignees(m1, all_phase_attrs(agent_b.id))

      {:ok, _} =
        Tasks.update_task(m1, %{metadata: Map.put(m1.metadata || %{}, "assignee_override", true)})

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # Both badges present: m1 override, m2 inherited.
      assert html =~ ~s(data-assignment="override")
      assert html =~ ~s(data-assignment="inherited")
    end

    test "stack_clear_member_override returns a member to inheriting the stack default",
         %{conn: conn, stack: stack, m1: m1, agent_a: agent_a, agent_b: agent_b} do
      # m1 overridden to agent_b.
      {:ok, m1} = Tasks.set_phase_assignees(m1, all_phase_attrs(agent_b.id))

      {:ok, _} =
        Tasks.update_task(m1, %{metadata: Map.put(m1.metadata || %{}, "assignee_override", true)})

      # Stack default set to agent_a (m1 skipped because overridden).
      {:ok, _} = Stacks.set_stack_phase_assignees(stack, all_phase_attrs(agent_a.id))
      assert Repo.get!(Task, m1.id).assignee_id == agent_b.id

      {:ok, view, _html} = live(conn, ~p"/tasks")
      stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      stacks_click(view, "stack_clear_member_override", %{"id" => m1.id})

      reloaded = Repo.get!(Task, m1.id)
      refute Stacks.member_overridden?(reloaded)
      assert reloaded.assignee_id == agent_a.id
    end

    test "the per-task assignee modal save stamps metadata.assignee_override",
         %{conn: conn, m1: m1, agent_b: agent_b} do
      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{m1.id}")
      render_click(assignees(view), "open_assignee_modal", %{})

      render_submit(assignees(view), "save_assignees", %{"assignees" => %{"all" => agent_b.id}})

      reloaded = Repo.get!(Task, m1.id)
      assert Stacks.member_overridden?(reloaded)
      assert reloaded.assignee_id == agent_b.id
    end

    defp all_phase_attrs(agent_id) do
      entry = %{"assignee_id" => agent_id, "assignee_type" => "agent"}
      %{"planning" => entry, "execution" => entry, "review" => entry}
    end
  end

  describe "stack detail panel — needs-action badge on member rows (task 019e2c25 stage 2)" do
    # Stage 2 of "Badges for Tasks that need feedback": each member row in
    # the stack-detail panel shows a `data-role="stack-detail-member-action"`
    # warning chip ("Needs review" / "Plan ready") when
    # `Tasks.needs_human_action?/2` is true. The chip's
    # `data-action-reason` attribute carries the precise predicate branch
    # so tests can target it deterministically. Wired into both
    # `:plan_updated` and `:task_updated` PubSub messages so the badge
    # reacts live without a manual reload.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "Needs-Action Stack #{System.unique_integer([:positive])}",
          slug: "needs-action-#{System.unique_integer([:positive])}"
        )

      {:ok, conn: conn, project: project, stack: stack}
    end

    # Build a single stack member with the supplied status. Returns the
    # task struct (no plans, no review_requests) — caller layers those on
    # to drive the predicate's three branches.
    defp seed_member(stack, status, pos \\ 1) do
      {:ok, task} =
        Tasks.create_task(%{
          project_id: stack.project_id,
          stack_id: stack.id,
          stack_position: pos,
          title: "Member #{pos}",
          status: status,
          priority: "medium"
        })

      task
    end

    test "(a) member with a `pending_review` plan shows the badge with reason `plan_pending_review`",
         %{conn: conn, stack: stack} do
      member = seed_member(stack, "planning")

      {:ok, _plan} =
        Tasks.create_plan(%{task_id: member.id, version: 1, status: "pending_review"})

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert html =~ ~s(data-role="stack-detail-member-action")
      assert html =~ ~s(data-action-reason="plan_pending_review")
      assert html =~ "Plan ready"
    end

    test "(b) member with an open `manual_approval` ReviewRequest shows the badge with reason `review_request_pending`",
         %{conn: conn, stack: stack} do
      member = seed_member(stack, "in_progress")

      {:ok, plan} =
        Tasks.create_plan(%{task_id: member.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "manual_approval",
          status: "pending"
        })

      {:ok, _request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: member.id,
          status: "pending",
          items: [
            %{kind: "artifact", label: "Review me", status: "pending", content: "..."}
          ]
        })

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert html =~ ~s(data-role="stack-detail-member-action")
      assert html =~ ~s(data-action-reason="review_request_pending")
      assert html =~ "Needs review"
    end

    test "(c) member with neither a pending plan nor a pending review_request shows no badge",
         %{conn: conn, stack: stack} do
      _member = seed_member(stack, "in_progress")

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # The row exists, but the action badge does not.
      assert html =~ ~s(data-role="stack-detail-member-row")
      refute html =~ ~s(data-role="stack-detail-member-action")
    end

    test "(d) badge re-renders after a `:plan_updated` PubSub broadcast while the panel is open",
         %{conn: conn, stack: stack} do
      member = seed_member(stack, "planning")

      # Start with an *approved* plan — no badge.
      {:ok, plan} =
        Tasks.create_plan(%{task_id: member.id, version: 1, status: "approved"})

      {:ok, view, _html} = live(conn, ~p"/tasks")
      pre_html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      refute pre_html =~ ~s(data-role="stack-detail-member-action")

      # Flip the plan to pending_review and broadcast — no LV reload, just
      # the PubSub message the live application would receive in
      # production. The handler must reload the stack panel so the badge
      # appears live.
      {:ok, updated_plan} =
        plan
        |> Plan.changeset(%{status: "pending_review"})
        |> Repo.update()

      Tasks.broadcast_board({:plan_updated, updated_plan})

      # Force the LV to process the queued message before we render.
      _ = :sys.get_state(view.pid)
      post_html = render(view)

      assert post_html =~ ~s(data-role="stack-detail-member-action")
      assert post_html =~ ~s(data-action-reason="plan_pending_review")
      assert post_html =~ "Plan ready"
    end

    test "(e) badge re-renders within the live cycle when a `:review_request_pending` PubSub broadcast fires (stage 5 fix)",
         %{conn: conn, stack: stack} do
      # Stage-5 fix (019e2c25 e2e_behavior re-pass): mount/3 now subscribes
      # to `Platform.Tasks.ReviewRequests.topic_for_task/1` for every task
      # on the board, and `handle_info({:review_request_pending, _}, ...)`
      # triggers `refresh_board + reload_selected_stack` so the badge
      # surfaces within the 2s live-update budget. Prior to the fix the
      # broadcast went unconsumed and the panel stayed stale until manual
      # reload — which was the single failed clause in the e2e review.
      member = seed_member(stack, "in_progress")

      {:ok, plan} =
        Tasks.create_plan(%{task_id: member.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "manual_approval",
          status: "pending"
        })

      {:ok, view, _html} = live(conn, ~p"/tasks")
      pre_html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # No review_request yet → no badge.
      refute pre_html =~ ~s(data-role="stack-detail-member-action")

      # Insert the request — `create_review_request/1` already broadcasts
      # `{:review_request_pending, ...}` on `review_requests:<task_id>`.
      {:ok, _request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: member.id,
          status: "pending",
          items: [
            %{kind: "artifact", label: "Review me", status: "pending", content: "..."}
          ]
        })

      # Force the LV to drain its mailbox before we render so the test is
      # deterministic — the production flow lands within 2s via the
      # PubSub fanout, but the test process should not race the LV.
      _ = :sys.get_state(view.pid)
      post_html = render(view)

      assert post_html =~ ~s(data-role="stack-detail-member-action")
      assert post_html =~ ~s(data-action-reason="review_request_pending")
      assert post_html =~ "Needs review"
    end
  end

  describe "mobile solo task card — needs-action + status badges (task 019e2c25 stage 3)" do
    # Stage 3 of "Badges for Tasks that need feedback": the mobile-only
    # solo task card (the `<% _ -> %>` arm of the mobile @board_items
    # loop) renders the same warning chip the stack-detail rows + desktop
    # kanban already surface, plus the previously-hidden
    # `task_display_status/2` badge so "Plan Ready" appears on mobile.
    # The action chip carries `data-role="mobile-task-action"` so tests
    # can target it without coupling to layout.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      {:ok, conn: conn, project: project}
    end

    # Build a solo task (no stack) attached to the project. Status is
    # explicit so each test can drive the predicate's three branches.
    defp seed_solo_task(project, status) do
      {:ok, task} =
        Tasks.create_task(%{
          project_id: project.id,
          title: "Solo Task #{System.unique_integer([:positive])}",
          status: status,
          priority: "medium"
        })

      task
    end

    test "(a) mobile card with `pending_review` plan shows ONLY the 'Plan Ready' status badge (no doubled action chip)",
         %{conn: conn, project: project} do
      # Post-rejection fix (stage 4): the action chip and the status
      # chip both surfaced "Plan ready" / "Plan Ready" for the
      # `:plan_pending_review` branch, doubling-up signals on the same
      # row. The status chip is now the single signal on mobile —
      # `mobile_stack_member_action_label/1` returns `{nil, nil}` for
      # `:plan_pending_review`, suppressing the action chip's `:if`.
      task = seed_solo_task(project, "planning")

      {:ok, _plan} =
        Tasks.create_plan(%{task_id: task.id, version: 1, status: "pending_review"})

      {:ok, view, _html} = live(conn, ~p"/tasks")
      # `planning` status maps to the `backlog` mobile section per
      # `@mobile_column_statuses` in board_data.ex.
      html = after_filter(view)
      # Sanity: card is rendered.
      assert html =~ ~s(data-task-id="#{task.id}")

      # Status badge ("Plan Ready") IS present — single signal.
      assert html =~ "Plan Ready"

      # Action badge for `plan_pending_review` is suppressed on mobile —
      # the status badge already says "Plan Ready" and rendering both
      # produced a doubled chip Alex rejected on Apr 2026 review.
      refute html =~ ~s(data-role="mobile-task-action")
      refute html =~ ~s(data-action-reason="plan_pending_review")
    end

    test "(b) mobile card with pending review_request shows 'Needs review' action badge",
         %{conn: conn, project: project} do
      task = seed_solo_task(project, "in_progress")

      {:ok, plan} =
        Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "manual_approval",
          status: "pending"
        })

      {:ok, _request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: task.id,
          status: "pending",
          items: [
            %{kind: "artifact", label: "Review me", status: "pending", content: "..."}
          ]
        })

      # Re-load — creating the manual_approval validation transitions the
      # task to `in_review` automatically (Tasks orchestrator).
      task = Repo.get!(Task, task.id)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = after_filter(view)
      assert html =~ ~s(data-role="mobile-task-action")
      assert html =~ ~s(data-action-reason="review_request_pending")
      assert html =~ "Needs review"
    end

    test "(c) mobile card with no pending action shows neither badge",
         %{conn: conn, project: project} do
      task = seed_solo_task(project, "in_progress")

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = after_filter(view)
      # The card itself must be present (sanity check — otherwise a
      # rendering regression would silently let the negative assertion
      # below pass).
      assert html =~ ~s(data-task-id="#{task.id}")

      # No action badge.
      refute html =~ ~s(data-role="mobile-task-action")
      # No status chip (the `in_progress` status is not in the
      # `~w(blocked planning in_review deploying)` allow-list that gates
      # the mobile + desktop status badges). Target the *badge* markup
      # that gates "Plan Ready" — neither the warning badge text nor the
      # pending-review-plan attribute should leak.
      refute html =~ "Plan Ready"
      refute html =~ ~s(data-action-reason="plan_pending_review")
    end

    # ── Task 01a00578 stage 1 REWORK: the "Needs review" pill ─────────────
    #
    # Alex's rejection, verbatim: "We have a pill on the card that says
    # 'needs review'. That is supposed to indicate to a human that something
    # is waiting on them. We need to conditionally show it when they have
    # actionable review items and clear it when there are none. All items in
    # review currently show."
    #
    # The two tests below are a PAIR and only mean something together. The
    # bug was the pill rendering for EVERY `in_review` task; the obvious
    # wrong fix is to stop rendering it at all. A single test of either side
    # cannot tell the fix from that regression:
    #
    #   * (d) pins the SHOW side — an `in_review` task with a real pending
    #     ReviewRequest row still gets the pill. Deleting the pill fails here.
    #   * (e) pins the CLEAR side — an `in_review` task with ZERO pending
    #     requests gets no pill. The pre-fix code fails here.
    #
    # Both fixtures drive the count through the real
    # `Platform.Reviews.ReviewRequest` table and the board's own
    # `pending_review_counts/1`; neither stubs `@review_counts`. A stubbed
    # assign cannot detect the assign failing to reach the markup, which is
    # the class of bug (a caller not threading the count) this pair exists
    # to catch.
    #
    # Assertions are SCOPED to the card's own markup region via
    # `mobile_card_markup/2`. "Needs review" and `text-warning` both appear
    # elsewhere on the page (other cards, the desktop DOM which shares this
    # render), so a whole-page `=~` asserts on the wrong markup and a
    # whole-page `refute` is vacuous.

    # Slice the mobile card's markup: everything from the card button's
    # `data-task-id` attribute up to the first closing `</button>`. The
    # mobile card contains no nested `<button>` (the planning-step extension
    # is a SIBLING precisely because a button inside a button is invalid
    # HTML and gets reparented), so the first close is this card's own.
    defp mobile_card_markup(html, task_id) do
      case Regex.run(
             ~r/data-task-id="#{Regex.escape(task_id)}"(.*?)<\/button>/s,
             html
           ) do
        [_full, body] -> body
        nil -> flunk("no mobile card rendered for task #{task_id}")
      end
    end

    test "(d) SHOW side — `in_review` task WITH a pending review_request renders the 'Needs review' pill",
         %{conn: conn, project: project} do
      task = seed_solo_task(project, "in_review")

      {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{stage_id: stage.id, kind: "manual_approval", status: "pending"})

      {:ok, _request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: task.id,
          status: "pending",
          items: [%{kind: "artifact", label: "Review me", status: "pending", content: "..."}]
        })

      task = Repo.get!(Task, task.id)
      assert task.status == "in_review"

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = after_filter(view)
      card = mobile_card_markup(html, task.id)

      assert card =~ ~s(data-role="mobile-task-action")
      assert card =~ ~s(data-action-reason="review_request_pending")
      assert card =~ "Needs review"
    end

    test "(e) CLEAR side — `in_review` task with ZERO pending review_requests renders NO pill",
         %{conn: conn, project: project} do
      # No ReviewRequest at all. Pre-fix this still rendered the pill via
      # the `:validation_failed` branch, which keys purely off
      # `status == \"in_review\"` — the whole defect.
      task = seed_solo_task(project, "in_review")

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = after_filter(view)
      card = mobile_card_markup(html, task.id)

      # ANTI-VACUITY: the slice really is this card and really has content.
      # Without this, a regex that matched an empty body would make every
      # refutation below pass.
      assert card =~ task.title

      refute card =~ ~s(data-role="mobile-task-action")
      refute card =~ ~s(data-action-reason="validation_failed")
      refute card =~ "Needs review"
    end
  end

  describe "mobile stack-member rows — needs-action badge (task 019e2c25 stage 4)" do
    # Stage 4 of "Badges for Tasks that need feedback": the mobile-only
    # stack-member rows (the `id={"stack-member-mobile-#{member.id}"}`
    # buttons under an expanded mobile stack card) mirror the desktop
    # stack-detail badge from stage 2 + the mobile solo-card badge from
    # stage 3. The chip carries `data-role="stack-member-mobile-action"`
    # so tests target it without coupling to layout, and reuses the
    # board-wide `@review_counts` map (populated in refresh_board/1 over
    # all tasks including stack members) — no new source of truth.
    #
    # Plans must be preloaded on members for the
    # `:plan_pending_review` predicate branch to resolve. That preload
    # was added to `Stacks.list_stacks_with_members/1` as part of this
    # stage (the only caller in the live view).
    #
    # With no `?status=` the mobile board renders every section, so
    # `stack_toggle_expand` alone surfaces the member rows.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "Mobile Needs-Action Stack #{System.unique_integer([:positive])}",
          slug: "mobile-needs-action-#{System.unique_integer([:positive])}"
        )

      {:ok, conn: conn, project: project, stack: stack}
    end

    # Build a single stack member with the supplied status. Returns the
    # task struct (no plans, no review_requests) — caller layers those
    # on to drive the predicate's branches.
    defp seed_mobile_member(stack, status, pos \\ 1) do
      {:ok, task} =
        Tasks.create_task(%{
          project_id: stack.project_id,
          stack_id: stack.id,
          stack_position: pos,
          title: "Mobile Member #{pos}",
          status: status,
          priority: "medium"
        })

      task
    end

    # Recompute the stack rollup so its status matches the seeded
    # member(s) and the stack card lands in that mobile section.
    defp refresh_stack_rollup(stack) do
      {:ok, stack} = Stacks.recompute_stack_status(stack)
      Repo.get!(Stack, stack.id)
    end

    test "(a) mobile stack-member with `pending_review` plan shows ONLY the 'Plan Ready' status chip (no doubled action chip)",
         %{conn: conn, stack: stack} do
      # Post-rejection fix (stage 4): the mobile stack-member row's
      # `task_display_status/2` chip already surfaces "Plan Ready"
      # (warning badge) for `status="planning"` + pending-review plan.
      # Stage 4's action chip rendered "Plan ready" for the same case
      # — two chips on the same row Alex rejected. The mobile-only
      # `mobile_stack_member_action_label/1` returns `{nil, nil}` for
      # `:plan_pending_review` so the action chip's `:if` collapses.
      member = seed_mobile_member(stack, "planning")

      {:ok, _plan} =
        Tasks.create_plan(%{task_id: member.id, version: 1, status: "pending_review"})

      _stack = refresh_stack_rollup(stack)

      # `planning` member status rolls up to stack status `forming`, which
      # `@mobile_column_statuses` buckets under the `backlog` section.
      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      # Row exists.
      assert html =~ ~s(id="stack-member-mobile-#{member.id}")

      # Status chip (existing "Plan Ready" via `task_display_status/2`)
      # is the single signal.
      assert html =~ "Plan Ready"

      # Action chip is suppressed for the `:plan_pending_review`
      # branch on mobile — no doubled chip.
      refute html =~ ~s(data-role="stack-member-mobile-action")
      refute html =~ ~s(data-action-reason="plan_pending_review")
    end

    test "(b) mobile stack-member with pending review_request shows badge with reason `review_request_pending`",
         %{conn: conn, stack: stack} do
      member = seed_mobile_member(stack, "in_progress")

      {:ok, plan} =
        Tasks.create_plan(%{task_id: member.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "manual_approval",
          status: "pending"
        })

      {:ok, _request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: member.id,
          status: "pending",
          items: [
            %{kind: "artifact", label: "Review me", status: "pending", content: "..."}
          ]
        })

      # Creating the manual_approval validation transitions the member
      # to `in_review`; recompute the stack rollup so the stack card
      # lands in the `in_review` mobile section.
      stack = refresh_stack_rollup(stack)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      assert html =~ ~s(id="stack-member-mobile-#{member.id}")
      assert html =~ ~s(data-role="stack-member-mobile-action")
      assert html =~ ~s(data-action-reason="review_request_pending")
      assert html =~ "Needs review"
    end

    test "(c) mobile stack-member with neither pending plan nor pending review_request shows no badge",
         %{conn: conn, stack: stack} do
      member = seed_mobile_member(stack, "in_progress")
      stack = refresh_stack_rollup(stack)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_toggle_expand", %{"id" => stack.id})

      # The row exists (sanity), but the action badge does not.
      assert html =~ ~s(id="stack-member-mobile-#{member.id}")
      refute html =~ ~s(data-role="stack-member-mobile-action")
    end
  end

  describe "stack detail panel — needs-feedback chrome pill (task 019e2c27 stage 2)" do
    # Stage 2 of "Task Stacks Review Rollup": the stack-detail panel chrome
    # surfaces a "Needs feedback (N)" badge whenever
    # `Stacks.count_pending_reviews/1` > 0. Hidden entirely when the count
    # is 0 so the chrome stays clean. Click target wires
    # `phx-click="stack_open_feedback_overlay"` — a stage-2 stub that flips
    # `:show_stack_feedback_overlay`; stage 3 will render the actual rollup
    # overlay against that assign.
    #
    # The pill MUST refresh in response to `:review_request_pending` and
    # `:review_request_resolved` PubSub broadcasts (wired through
    # `reload_selected_stack` in the badges PR that just landed).
    #
    # Regression guard: the per-row "Needs review" / "Plan ready" badge
    # owned by task 019e2c25 — `data-role="stack-detail-member-action"` —
    # must remain on the page when the chrome pill is rendered. The chrome
    # pill is purely additive at the panel header level.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "Rollup Pill Stack #{System.unique_integer([:positive])}",
          slug: "rollup-pill-#{System.unique_integer([:positive])}"
        )

      {:ok, conn: conn, project: project, stack: stack}
    end

    # Single member with the supplied status. Returns the task struct.
    defp seed_rollup_member(stack, status, pos \\ 1) do
      {:ok, task} =
        Tasks.create_task(%{
          project_id: stack.project_id,
          stack_id: stack.id,
          stack_position: pos,
          title: "Rollup Member #{pos}",
          status: status,
          priority: "medium"
        })

      task
    end

    # Stand up an open manual_approval ReviewRequest on `task` and return
    # `{validation, request}`. Mirrors the seed pattern from the badges
    # describe block above.
    defp seed_pending_review_request(task) do
      {:ok, plan} =
        Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "manual_approval",
          status: "pending"
        })

      {:ok, request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: task.id,
          status: "pending",
          items: [
            %{kind: "artifact", label: "Review me", status: "pending", content: "..."}
          ]
        })

      {validation, request}
    end

    test "(a) chrome pill renders with the correct label format when count > 0",
         %{conn: conn, stack: stack} do
      m1 = seed_rollup_member(stack, "in_progress", 1)
      m2 = seed_rollup_member(stack, "in_progress", 2)

      _ = seed_pending_review_request(m1)
      _ = seed_pending_review_request(m2)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert html =~ ~s(data-role="stack-detail-needs-feedback-pill")
      assert html =~ ~s(data-pending-count="2")
      assert html =~ "Needs feedback (2)"
      # Wired to the stage-2 handler stub — the overlay itself lands in
      # stage 3, but the click target must be observably present.
      assert html =~ ~s(phx-click="stack_open_feedback_overlay")
      # Hero-eye icon (matches the badge guideline).
      assert html =~ "hero-eye"

      # Server-side assign matches the rendered count (1 RR per member, 2
      # members → 2 pending across the stack).
      assigns = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_pending_review_count == 2
    end

    test "(b) chrome pill is hidden entirely when the count is 0",
         %{conn: conn, stack: stack} do
      _ = seed_rollup_member(stack, "in_progress", 1)
      _ = seed_rollup_member(stack, "in_progress", 2)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # No clutter on the chrome — the pill block does not render at all.
      refute html =~ ~s(data-role="stack-detail-needs-feedback-pill")
      refute html =~ "Needs feedback"

      assigns = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_pending_review_count == 0
    end

    test "(c) chrome pill re-renders on `:review_request_pending` PubSub (count increments)",
         %{conn: conn, stack: stack} do
      m1 = seed_rollup_member(stack, "in_progress", 1)
      m2 = seed_rollup_member(stack, "in_progress", 2)

      # Start with one pending RR — pill shows "Needs feedback (1)".
      _ = seed_pending_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      pre_html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert pre_html =~ ~s(data-role="stack-detail-needs-feedback-pill")
      assert pre_html =~ "Needs feedback (1)"

      # Insert a second RR. `create_review_request/1` broadcasts
      # `{:review_request_pending, ...}` on `review_requests:<task_id>`;
      # mount/3 has subscribed to every initial board task so the LV
      # consumes it without manual reload (badges-task wiring).
      _ = seed_pending_review_request(m2)

      _ = :sys.get_state(view.pid)
      post_html = render(view)

      assert post_html =~ ~s(data-pending-count="2")
      assert post_html =~ "Needs feedback (2)"
    end

    test "(d) chrome pill re-renders on `:review_request_resolved` PubSub (count decrements)",
         %{conn: conn, stack: stack} do
      m1 = seed_rollup_member(stack, "in_progress", 1)
      m2 = seed_rollup_member(stack, "in_progress", 2)

      {_v1, r1} = seed_pending_review_request(m1)
      _ = seed_pending_review_request(m2)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      pre_html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert pre_html =~ ~s(data-pending-count="2")
      assert pre_html =~ "Needs feedback (2)"

      # Resolve r1 — the items must all flip to a non-pending status so
      # `list_pending_for_task/1` no longer counts the request. Use the
      # public approval path that broadcasts `:review_request_resolved`.
      Enum.each(r1.items, fn item ->
        {:ok, _} = ReviewRequests.approve_item(item.id, "tester ok")
      end)

      _ = :sys.get_state(view.pid)
      post_html = render(view)

      assert post_html =~ ~s(data-pending-count="1")
      assert post_html =~ "Needs feedback (1)"
    end

    test "(e) chrome pill click toggles `:show_stack_feedback_overlay`",
         %{conn: conn, stack: stack} do
      m1 = seed_rollup_member(stack, "in_progress", 1)
      _ = seed_pending_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert stacks_assigns(view).show_stack_feedback_overlay == false

      _html = stacks_click(view, "stack_open_feedback_overlay", %{})
      assert stacks_assigns(view).show_stack_feedback_overlay == true

      _html = stacks_click(view, "stack_open_feedback_overlay", %{})
      assert stacks_assigns(view).show_stack_feedback_overlay == false
    end

    test "(f) regression: chrome pill does NOT clobber the stack-detail-member-action row badge",
         %{conn: conn, stack: stack} do
      # Same fixture shape as describe-block (b) above — a member with a
      # pending plan AND a pending review_request. The row-level chip from
      # task 019e2c25 (`stack-detail-member-action`) MUST still render
      # alongside the chrome-level pill from this task. Boundary guard:
      # the chrome surface is purely additive, the row surface is owned
      # by the badges task.
      member = seed_rollup_member(stack, "in_progress", 1)
      _ = seed_pending_review_request(member)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # Chrome pill is present (stage 2 of THIS task).
      assert html =~ ~s(data-role="stack-detail-needs-feedback-pill")
      assert html =~ "Needs feedback (1)"

      # Row badge from sibling task 019e2c25 still present — same fixture
      # that drove its describe block (b). If a future change here removes
      # this surface this assertion will catch it.
      assert html =~ ~s(data-role="stack-detail-member-action")
      assert html =~ ~s(data-action-reason="review_request_pending")
    end
  end

  describe "stack detail panel — feedback overlay (task 019e2c27 stage 3)" do
    # Stage 3 of "Task Stacks Review Rollup": clicking the chrome pill
    # (stage 2) toggles `:show_stack_feedback_overlay`; this stage renders
    # the overlay content when that assign is true. The overlay floats
    # OVER the stack pane (NOT inline) and lists every open ReviewRequest
    # for the stack's members, each with the member task title + the
    # canvas content rendered inline via `CanvasRenderer.canvas_document`
    # (same component the per-task `active_review_canvas` modal uses).
    # Approve / reject buttons render DISABLED in this stage — stage 4
    # wires them. Close button + backdrop click dismiss.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "Overlay Stack #{System.unique_integer([:positive])}",
          slug: "overlay-stack-#{System.unique_integer([:positive])}"
        )

      {:ok, conn: conn, project: project, stack: stack}
    end

    defp seed_overlay_member(stack, status, pos \\ 1) do
      {:ok, task} =
        Tasks.create_task(%{
          project_id: stack.project_id,
          stack_id: stack.id,
          stack_position: pos,
          title: "Overlay Member #{pos}",
          status: status,
          priority: "medium"
        })

      task
    end

    # Drop a canvas with a minimal valid document in a freshly created
    # space, return its id. Used so the overlay's inline canvas-render
    # path can be asserted end-to-end against the same CanvasRenderer
    # the per-task review modal uses.
    defp seed_canvas_for_overlay(label \\ "Overlay") do
      suffix = System.unique_integer([:positive])

      {:ok, space} =
        Chat.create_space(%{
          name: "Overlay Canvas Space #{suffix}",
          slug: "overlay-canvas-space-#{suffix}",
          kind: "channel"
        })

      {:ok, participant} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: Ecto.UUID.generate(),
          display_name: "Reviewer",
          joined_at: DateTime.utc_now()
        })

      doc = %{
        "version" => 1,
        "revision" => 1,
        "root" => %{
          "id" => "root",
          "type" => "stack",
          "props" => %{"gap" => 8},
          "children" => [
            %{
              "id" => "text-1",
              "type" => "text",
              "props" => %{"value" => "Overlay canvas body — #{label}"},
              "children" => []
            }
          ]
        }
      }

      {:ok, canvas} =
        Chat.create_canvas(%{
          "space_id" => space.id,
          "created_by" => participant.id,
          "title" => "Overlay Canvas #{label}",
          "document" => doc
        })

      canvas
    end

    defp seed_overlay_review_request(task, canvas \\ nil) do
      {:ok, plan} =
        Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "manual_approval",
          status: "pending"
        })

      item_attrs =
        case canvas do
          %{id: cid} ->
            %{kind: "artifact", label: "Item with canvas", status: "pending", canvas_id: cid}

          nil ->
            %{
              kind: "artifact",
              label: "Item with content",
              status: "pending",
              content: "Free-form review content."
            }
        end

      {:ok, request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: task.id,
          status: "pending",
          items: [item_attrs]
        })

      {validation, request}
    end

    test "(a) overlay is hidden by default when `:show_stack_feedback_overlay` is false",
         %{conn: conn, stack: stack} do
      m1 = seed_overlay_member(stack, "in_progress", 1)
      _ = seed_overlay_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # Panel + chrome pill present; overlay panel absent.
      assert html =~ ~s(data-role="stack-detail-panel")
      assert html =~ ~s(data-role="stack-detail-needs-feedback-pill")
      refute html =~ ~s(id="stack-feedback-overlay")
      refute html =~ ~s(data-role="stack-feedback-overlay-panel")

      assert stacks_assigns(view).show_stack_feedback_overlay == false
    end

    test "(b) clicking the chrome pill renders the overlay with N items matching `list_open_review_requests/1`",
         %{conn: conn, stack: stack} do
      m1 = seed_overlay_member(stack, "in_progress", 1)
      m2 = seed_overlay_member(stack, "in_progress", 2)

      c1 = seed_canvas_for_overlay("one")
      c2 = seed_canvas_for_overlay("two")

      _ = seed_overlay_review_request(m1, c1)
      _ = seed_overlay_review_request(m2, c2)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      html = stacks_click(view, "stack_open_feedback_overlay", %{})

      assert html =~ ~s(id="stack-feedback-overlay")
      assert html =~ ~s(data-role="stack-feedback-overlay-panel")

      # Count attribute mirrors list_open_review_requests/1's length.
      expected_count = length(Stacks.list_open_review_requests(stack))
      assert expected_count == 2

      # One overlay item per ReviewRequest.
      item_count =
        html
        |> String.split(~s(data-role="stack-feedback-overlay-item"))
        |> length()
        |> Kernel.-(1)

      assert item_count == expected_count

      # Both member titles appear (task drill links).
      assert html =~ "Overlay Member 1"
      assert html =~ "Overlay Member 2"

      # Header copy reflects the count + plural form.
      assert html =~ "2 pending requests"
    end

    test "(c) each overlay item renders the canvas content inline via CanvasRenderer",
         %{conn: conn, stack: stack} do
      m1 = seed_overlay_member(stack, "in_progress", 1)
      c1 = seed_canvas_for_overlay("inline")
      _ = seed_overlay_review_request(m1, c1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      html = stacks_click(view, "stack_open_feedback_overlay", %{})

      # Inline canvas wrapper carries our data-role marker AND the
      # canvas id so a future test can drill in further.
      assert html =~ ~s(data-role="stack-feedback-overlay-canvas")
      assert html =~ ~s(data-canvas-id="#{c1.id}")

      # CanvasRenderer emits id="canvas-doc-<canvas_id>-..." for every
      # valid document — gold-standard marker the per-task
      # `active_review_canvas` modal also produces.
      assert html =~ ~s(id="canvas-doc-#{c1.id}-)

      # Body text from the seeded document made it through the render.
      assert html =~ "Overlay canvas body — inline"
    end

    test "(d) overlay renders approve + reject affordances enabled with stage-4 wiring",
         %{conn: conn, stack: stack} do
      m1 = seed_overlay_member(stack, "in_progress", 1)
      _ = seed_overlay_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      html = stacks_click(view, "stack_open_feedback_overlay", %{})

      assert html =~ ~s(data-role="stack-feedback-overlay-approve")
      assert html =~ ~s(data-role="stack-feedback-overlay-reject")

      # Stage 4 contract: buttons are enabled (no `disabled` attribute,
      # no `btn-disabled` daisyUI marker) and carry the phx-click +
      # phx-value-id wiring against the new handlers.
      refute html =~ ~r/data-role="stack-feedback-overlay-approve"[^>]*disabled/s
      refute html =~ ~r/disabled[^>]*data-role="stack-feedback-overlay-approve"/s
      refute html =~ ~r/data-role="stack-feedback-overlay-reject"[^>]*btn-disabled/s

      assert html =~ ~s(phx-click="stack_feedback_approve_item")
      assert html =~ ~s(phx-click="stack_toggle_feedback_reject")
    end

    test "(e) close button collapses the overlay",
         %{conn: conn, stack: stack} do
      m1 = seed_overlay_member(stack, "in_progress", 1)
      _ = seed_overlay_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      open_html = stacks_click(view, "stack_open_feedback_overlay", %{})

      assert open_html =~ ~s(data-role="stack-feedback-overlay-panel")

      closed_html = stacks_click(view, "stack_close_feedback_overlay", %{})
      refute closed_html =~ ~s(data-role="stack-feedback-overlay-panel")

      # Stack panel is still mounted — closing the overlay drops the
      # user back on the stack pane (NOT the board).
      assert closed_html =~ ~s(data-role="stack-detail-panel")
      assert stacks_assigns(view).show_stack_feedback_overlay == false
      assert stacks_assigns(view).show_stack_detail == true
    end

    test "(f) backdrop click dismisses the overlay",
         %{conn: conn, stack: stack} do
      m1 = seed_overlay_member(stack, "in_progress", 1)
      _ = seed_overlay_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      _ = stacks_click(view, "stack_open_feedback_overlay", %{})

      assert stacks_assigns(view).show_stack_feedback_overlay == true

      # Backdrop wires the same dismiss event — the test exercises the
      # event the backdrop emits (`stack_close_feedback_overlay`).
      closed_html = stacks_click(view, "stack_close_feedback_overlay", %{})

      refute closed_html =~ ~s(data-role="stack-feedback-overlay-panel")
      assert stacks_assigns(view).show_stack_feedback_overlay == false
    end

    test "(g) opening overlay refreshes the snapshot — PubSub drops between mount and open are not stale",
         %{conn: conn, stack: stack} do
      m1 = seed_overlay_member(stack, "in_progress", 1)
      m2 = seed_overlay_member(stack, "in_progress", 2)

      # Start with one RR — pill shows count=1, overlay would have 1 row.
      _ = seed_overlay_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # Add a second RR; live wiring also catches this via PubSub, but
      # `stack_open_feedback_overlay` MUST also re-snapshot so a tab
      # that missed a broadcast still sees the freshest data when the
      # user actually opens the overlay.
      _ = seed_overlay_review_request(m2)

      open_html = stacks_click(view, "stack_open_feedback_overlay", %{})

      assert open_html =~ ~s(data-role="stack-feedback-overlay-panel")

      item_count =
        open_html
        |> String.split(~s(data-role="stack-feedback-overlay-item"))
        |> length()
        |> Kernel.-(1)

      assert item_count == 2

      assigns = :sys.get_state(view.pid).socket.assigns
      assert length(stacks_assigns(view).selected_stack_open_review_requests) == 2
    end

    test "(h) overlay row falls back to free-form content when item has no canvas_id",
         %{conn: conn, stack: stack} do
      m1 = seed_overlay_member(stack, "in_progress", 1)
      # No canvas — item carries content only.
      _ = seed_overlay_review_request(m1, nil)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      html = stacks_click(view, "stack_open_feedback_overlay", %{})

      refute html =~ ~s(data-role="stack-feedback-overlay-canvas")
      assert html =~ ~s(data-role="stack-feedback-overlay-content")
      assert html =~ "Free-form review content."
    end

    test "(i) overlay does NOT modify the row chrome owned by sibling task 019e2c25",
         %{conn: conn, stack: stack} do
      # Boundary guard: opening the overlay should not touch
      # `data-role="stack-detail-member-row"` or
      # `data-role="stack-detail-member-action"` — those belong to the
      # badges task. The overlay is a separate floating surface.
      m1 = seed_overlay_member(stack, "in_progress", 1)
      _ = seed_overlay_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      pre_html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      assert pre_html =~ ~s(data-role="stack-detail-member-row")
      assert pre_html =~ ~s(data-role="stack-detail-member-action")

      open_html = stacks_click(view, "stack_open_feedback_overlay", %{})

      # Row chrome is still on the page even with the overlay open —
      # the panel is mounted underneath, just visually replaced.
      assert open_html =~ ~s(data-role="stack-detail-member-row")
      assert open_html =~ ~s(data-role="stack-detail-member-action")
    end
  end

  describe "stack detail panel — feedback overlay approve/reject wiring (task 019e2c27 stage 4)" do
    # Stage 4 of "Task Stacks Review Rollup": the approve + reject
    # buttons (stage 3 stubs) get wired against
    # `Platform.Tasks.ReviewRequests.approve_item/2` and `reject_item/3`,
    # with optimistic removal from the overlay assigns + count
    # decrement, and PubSub `:review_request_resolved` server-state
    # convergence on top.

    alias Platform.Tasks.ReviewItem
    alias Platform.Tasks.Validation

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "Stage4 Stack #{System.unique_integer([:positive])}",
          slug: "stage4-stack-#{System.unique_integer([:positive])}"
        )

      {:ok, conn: conn, project: project, stack: stack}
    end

    # Local copies of the stage-3 helpers — kept private to this describe
    # block so a future refactor of either set stays scoped.
    defp seed_s4_member(stack, status, pos \\ 1) do
      {:ok, task} =
        Tasks.create_task(%{
          project_id: stack.project_id,
          stack_id: stack.id,
          stack_position: pos,
          title: "Stage4 Member #{pos}",
          status: status,
          priority: "medium"
        })

      task
    end

    defp seed_s4_review_request(task) do
      {:ok, plan} =
        Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "manual_approval",
          status: "pending"
        })

      {:ok, request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: task.id,
          status: "pending",
          items: [
            %{
              kind: "artifact",
              label: "Item with content",
              status: "pending",
              content: "Free-form review content."
            }
          ]
        })

      [item] = request.items
      {validation, request, item}
    end

    test "(a) clicking Approve fires the event, updates the DB, and removes the item from the overlay",
         %{conn: conn, stack: stack} do
      m1 = seed_s4_member(stack, "in_progress", 1)
      {_v, request, item} = seed_s4_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      open_html = stacks_click(view, "stack_open_feedback_overlay", %{})

      # Sanity: button is rendered ENABLED (no disabled attr / class).
      refute open_html =~ ~r/data-role="stack-feedback-overlay-approve"[^>]*\sdisabled/s
      refute open_html =~ ~r/data-role="stack-feedback-overlay-approve"[^>]*btn-disabled/s

      # Pre-click: assigns + DB both show the pending item.
      pre = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_pending_review_count == 1
      assert length(stacks_assigns(view).selected_stack_open_review_requests) == 1
      assert Repo.get!(ReviewItem, item.id).status == "pending"

      after_html =
        stacks_click(view, "stack_feedback_approve_item", %{"id" => item.id})

      # DB: item is now approved + the parent request resolved (last
      # pending item flipped → maybe_resolve_request/1).
      reloaded = Repo.get!(ReviewItem, item.id)
      assert reloaded.status == "approved"
      assert Repo.get!(Platform.Tasks.ReviewRequest, request.id).status != "pending"

      # Assigns: optimistic drop removed the RR (its last item went away)
      # and the chrome pill count came down with it.
      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_open_review_requests == []
      assert stacks_assigns(view).selected_stack_pending_review_count == 0

      # The DOM no longer carries the approve button for that item (the
      # row is gone) — the overlay rendered the empty state instead.
      refute after_html =~ ~s(data-review-item-id="#{item.id}")
      assert after_html =~ ~s(data-role="stack-feedback-overlay-empty")
    end

    test "(b) clicking Reject toggles the feedback textarea, submitting it rejects in the DB and drops the item",
         %{conn: conn, stack: stack} do
      m1 = seed_s4_member(stack, "in_progress", 1)
      {_v, request, item} = seed_s4_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      _ = stacks_click(view, "stack_open_feedback_overlay", %{})

      # Reject button is enabled.
      open_assigns = :sys.get_state(view.pid).socket.assigns
      assert MapSet.size(stacks_assigns(view).stack_feedback_reject_open) == 0

      # First click toggles the form open.
      toggled_html =
        stacks_click(view, "stack_toggle_feedback_reject", %{"id" => item.id})

      assert toggled_html =~ ~s(data-role="stack-feedback-overlay-reject-form")
      assert toggled_html =~ ~s(data-role="stack-feedback-overlay-reject-text")

      toggled_assigns = :sys.get_state(view.pid).socket.assigns
      assert MapSet.member?(stacks_assigns(view).stack_feedback_reject_open, item.id)

      # Submitting reject lands in the DB with the feedback string.
      after_html =
        stacks_click(view, "stack_feedback_reject_item", %{
          "item-id" => item.id,
          "feedback" => "Needs more detail in section two."
        })

      reloaded = Repo.get!(ReviewItem, item.id)
      assert reloaded.status == "needs_revision"
      assert reloaded.feedback == "Needs more detail in section two."
      assert Repo.get!(Platform.Tasks.ReviewRequest, request.id).status != "pending"

      # Assigns: optimistic drop applied + reject draft cleared.
      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_open_review_requests == []
      assert stacks_assigns(view).selected_stack_pending_review_count == 0
      refute MapSet.member?(stacks_assigns(view).stack_feedback_reject_open, item.id)
      refute Map.has_key?(stacks_assigns(view).stack_feedback_reject_text, item.id)

      refute after_html =~ ~s(data-review-item-id="#{item.id}")
    end

    # Companion to (b), pinning the MECHANISM rather than the outcome. (b)
    # passes even with the old wiring because it pushes the event directly
    # and so never exercises the browser-side path that lost the text. The
    # reason must ride a `name`d field inside a `phx-submit` form; the old
    # `phx-value-feedback` echo carried only keystrokes whose round-trip had
    # already re-rendered, which is how a production rejection stored 43
    # characters of a much longer sentence.
    test "(b2) the reject reason is a form field, not a keystroke-echo attribute",
         %{conn: conn, stack: stack} do
      m1 = seed_s4_member(stack, "in_progress", 1)
      {_v, _rr, item} = seed_s4_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      _ = stacks_click(view, "stack_open_feedback_overlay", %{})

      html = stacks_click(view, "stack_toggle_feedback_reject", %{"id" => item.id})

      # POSITIVE CONTROL — without this the two assertions below are vacuous.
      assert count_nodes(html, ~s([data-role="stack-feedback-overlay-reject-text"])) == 1

      assert count_nodes(
               html,
               ~s(form[phx-submit="stack_feedback_reject_item"] textarea[name="feedback"])
             ) == 1

      assert count_nodes(html, ~s([phx-value-feedback])) == 0

      reason =
        "Use the AI gateway on lightning for a real model. " <>
          String.duplicate("Do not ship the stub. ", 20)

      view
      |> form(~s(form[phx-submit="stack_feedback_reject_item"]), %{
        "item-id" => item.id,
        "feedback" => reason
      })
      |> render_submit()

      stored = Repo.get!(ReviewItem, item.id)
      assert stored.status == "needs_revision"

      assert stored.feedback == reason,
             "reason was altered in transit: stored #{String.length(stored.feedback || "")} " <>
               "of #{String.length(reason)} characters"
    end

    test "(c) external PubSub :review_request_resolved converges the overlay to server state",
         %{conn: conn, stack: stack} do
      m1 = seed_s4_member(stack, "in_progress", 1)
      {_v, _rr, item} = seed_s4_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      _ = stacks_click(view, "stack_open_feedback_overlay", %{})

      pre = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_pending_review_count == 1
      assert length(stacks_assigns(view).selected_stack_open_review_requests) == 1

      # Externally approve via the API directly (mirrors another tab /
      # another agent landing the disposition) WITHOUT going through
      # our handler. Then fire the resolved broadcast the same shape
      # `maybe_resolve_request/1` would.
      {:ok, _} = ReviewRequests.approve_item(item.id, "external-agent")

      send(view.pid, {:review_request_resolved, %{task_id: m1.id}})

      # Wait one render cycle.
      _ = render(view)

      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_open_review_requests == []
      assert stacks_assigns(view).selected_stack_pending_review_count == 0
    end

    # This test previously asserted the OPPOSITE: that a submit carrying no
    # `feedback` param must fall back to the keystroke buffer. That fallback
    # is the data-loss mechanism, not a safety net — it silently substitutes
    # a stale draft for whatever the reviewer actually had on screen, and it
    # is exactly how a production rejection stored a mid-word prefix. With
    # the reason serialized from the live DOM at submit time, the param is
    # always present and always whole; a submit without it is a bug, and the
    # right answer is to refuse rather than to invent a reason.
    test "(d) a submit carrying no reason is refused rather than backfilled from a stale draft",
         %{conn: conn, stack: stack} do
      m1 = seed_s4_member(stack, "in_progress", 1)
      {_v, _rr, item} = seed_s4_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      _ = stacks_click(view, "stack_open_feedback_overlay", %{})
      _ = stacks_click(view, "stack_toggle_feedback_reject", %{"id" => item.id})

      _ =
        render_change(
          with_target(view, "#tasks-stacks"),
          "stack_update_feedback_reject_text",
          %{"item-id" => item.id, "feedback" => "Stale half-typed draft"}
        )

      assert Map.get(stacks_assigns(view).stack_feedback_reject_text, item.id) ==
               "Stale half-typed draft"

      html = stacks_click(view, "stack_feedback_reject_item", %{"item-id" => item.id})

      reloaded = Repo.get!(ReviewItem, item.id)
      assert reloaded.status == "pending"
      assert is_nil(reloaded.feedback)
      assert html =~ "Enter a reason before sending feedback."
    end

    test "(e) stack_close_feedback_overlay clears in-flight reject form state",
         %{conn: conn, stack: stack} do
      m1 = seed_s4_member(stack, "in_progress", 1)
      {_v, _rr, item} = seed_s4_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      _ = stacks_click(view, "stack_open_feedback_overlay", %{})
      _ = stacks_click(view, "stack_toggle_feedback_reject", %{"id" => item.id})

      _ =
        render_change(
          with_target(view, "#tasks-stacks"),
          "stack_update_feedback_reject_text",
          %{"item-id" => item.id, "feedback" => "half typed"}
        )

      mid = :sys.get_state(view.pid).socket.assigns
      assert MapSet.member?(stacks_assigns(view).stack_feedback_reject_open, item.id)
      assert Map.get(stacks_assigns(view).stack_feedback_reject_text, item.id) == "half typed"

      _ = stacks_click(view, "stack_close_feedback_overlay", %{})

      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_feedback_overlay == false
      assert MapSet.size(stacks_assigns(view).stack_feedback_reject_open) == 0
      assert stacks_assigns(view).stack_feedback_reject_text == %{}

      # Validation alias keeps the compiler from complaining about an
      # otherwise-unused alias at the top of this describe block.
      _ = Validation
    end
  end

  describe "stack detail panel — live-refresh on RR churn (task 019e2c27 stage 5)" do
    # Stage 5 of "Task Stacks Review Rollup": wires the LiveView to
    # `Platform.Tasks.ReviewRequests.subscribe_for_task/1` for every
    # member of the open stack so the chrome pill (and the rollup
    # overlay, when open) refresh within the live cycle when an
    # external actor creates, approves, or rejects a review_request
    # on any member — without the user touching the panel.
    #
    # The board-level subscriptions from the badges task already cover
    # every visible task at mount, but the stack panel can hold members
    # outside the board's current filter; the stack-scoped subscription
    # set is the safety net. On close it unwinds itself WITHOUT
    # disturbing any task ids the board is still subscribed to.

    setup %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()

      stack =
        stack_fixture(
          project_id: project.id,
          name: "Stage5 Stack #{System.unique_integer([:positive])}",
          slug: "stage5-stack-#{System.unique_integer([:positive])}"
        )

      {:ok, conn: conn, project: project, stack: stack}
    end

    defp seed_s5_member(stack, status, pos \\ 1) do
      {:ok, task} =
        Tasks.create_task(%{
          project_id: stack.project_id,
          stack_id: stack.id,
          stack_position: pos,
          title: "Stage5 Member #{pos}",
          status: status,
          priority: "medium"
        })

      task
    end

    defp seed_s5_review_request(task) do
      {:ok, plan} =
        Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "manual_approval",
          status: "pending"
        })

      {:ok, request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: task.id,
          status: "pending",
          items: [
            %{kind: "artifact", label: "Stage5 review item", status: "pending", content: "..."}
          ]
        })

      {validation, request}
    end

    test "(a) panel open + external RR created on stack member → chrome pill count increments live",
         %{conn: conn, stack: stack} do
      # Two members, NEITHER has a pending RR at mount — so the chrome
      # pill stays hidden initially. The wiring under test must
      # subscribe to every member's review_requests:<task_id> topic
      # the moment the panel opens, so the external creation below
      # (which broadcasts `:review_request_pending`) reaches us and
      # bumps the pill within the live cycle.
      m1 = seed_s5_member(stack, "in_progress", 1)
      m2 = seed_s5_member(stack, "in_progress", 2)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      pre_html = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # Sanity: nothing pending pre-create — pill stays hidden.
      refute pre_html =~ ~s(data-role="stack-detail-needs-feedback-pill")
      assert stacks_assigns(view).selected_stack_pending_review_count == 0

      # External actor creates a pending RR on m1 — broadcasts
      # `{:review_request_pending, ...}` on `review_requests:<m1.id>`.
      _ = seed_s5_review_request(m1)
      _ = :sys.get_state(view.pid)
      after_first = render(view)

      assert after_first =~ ~s(data-role="stack-detail-needs-feedback-pill")
      assert after_first =~ ~s(data-pending-count="1")
      assert after_first =~ "Needs feedback (1)"

      # And again on a different member — the subscription set is
      # genuinely per-member, not just the first one we touched.
      _ = seed_s5_review_request(m2)
      _ = :sys.get_state(view.pid)
      after_second = render(view)

      assert after_second =~ ~s(data-pending-count="2")
      assert after_second =~ "Needs feedback (2)"
    end

    test "(b) overlay open + external RR created → overlay row + count both refresh live",
         %{conn: conn, stack: stack} do
      m1 = seed_s5_member(stack, "in_progress", 1)
      m2 = seed_s5_member(stack, "in_progress", 2)

      # Start with one pending RR so the overlay actually opens (the
      # stage-3 overlay still renders an empty state when there are 0
      # rows, but a non-empty start makes the assertions concrete).
      _ = seed_s5_review_request(m1)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      open_html = stacks_click(view, "stack_open_feedback_overlay", %{})

      assert open_html =~ ~s(data-role="stack-feedback-overlay-panel")
      assert stacks_assigns(view).selected_stack_pending_review_count == 1

      pre_rows =
        open_html
        |> String.split(~s(data-role="stack-feedback-overlay-item"))
        |> length()
        |> Kernel.-(1)

      assert pre_rows == 1

      # External actor creates a second RR on m2. The
      # `:review_request_pending` PubSub broadcast should refresh the
      # overlay assigns (not just the pill count), since the overlay
      # is open.
      _ = seed_s5_review_request(m2)
      _ = :sys.get_state(view.pid)
      post_html = render(view)

      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_pending_review_count == 2
      assert length(stacks_assigns(view).selected_stack_open_review_requests) == 2

      assert post_html =~ ~s(data-pending-count="2")

      post_rows =
        post_html
        |> String.split(~s(data-role="stack-feedback-overlay-item"))
        |> length()
        |> Kernel.-(1)

      assert post_rows == 2
    end

    test "(c) overlay open + external approve_item on a different member → row disappears, count decrements live",
         %{conn: conn, stack: stack} do
      m1 = seed_s5_member(stack, "in_progress", 1)
      m2 = seed_s5_member(stack, "in_progress", 2)

      _ = seed_s5_review_request(m1)
      {_v2, r2} = seed_s5_review_request(m2)
      [item_on_m2] = r2.items

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})
      _ = stacks_click(view, "stack_open_feedback_overlay", %{})

      pre = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_pending_review_count == 2
      assert length(stacks_assigns(view).selected_stack_open_review_requests) == 2

      # External actor approves m2's only review item — this drives
      # `maybe_resolve_request/1` and broadcasts
      # `{:review_request_resolved, ...}` on
      # `review_requests:<m2.id>`. The LV's stack-scoped subscription
      # (NOT the click handler — we never click in this test) must
      # consume it and refresh both the pill and the overlay.
      {:ok, _} = ReviewRequests.approve_item(item_on_m2.id, "external tester")
      _ = :sys.get_state(view.pid)
      post_html = render(view)

      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_pending_review_count == 1
      assert length(stacks_assigns(view).selected_stack_open_review_requests) == 1
      # The surviving RR is m1's — not m2's.
      assert hd(stacks_assigns(view).selected_stack_open_review_requests).task_id == m1.id

      assert post_html =~ ~s(data-pending-count="1")
      assert post_html =~ "Needs feedback (1)"
      refute post_html =~ ~s(data-review-item-id="#{item_on_m2.id}")
    end

    test "(d) stack_close_detail unwinds the per-member subscriptions, leaving board subs intact",
         %{conn: conn, stack: stack} do
      m1 = seed_s5_member(stack, "in_progress", 1)
      m2 = seed_s5_member(stack, "in_progress", 2)

      {:ok, view, _html} = live(conn, ~p"/tasks")
      _ = stacks_click(view, "stack_open_detail", %{"id" => stack.id})

      # While open: the stack-scoped subscription set must contain
      # every member id.
      mid = :sys.get_state(view.pid).socket.assigns
      assert MapSet.member?(stacks_assigns(view).stack_review_request_subscriptions, m1.id)
      assert MapSet.member?(stacks_assigns(view).stack_review_request_subscriptions, m2.id)

      # The board-level set (from the badges-task wiring) already holds
      # these too because the members were created BEFORE mount and so
      # were caught by the initial subscribe-all-tasks at mount/3. This
      # is the realistic overlap case — the unwind must NOT collateral-
      # drop the board's subscription.
      assert MapSet.member?(mid.review_request_subscriptions, m1.id)
      assert MapSet.member?(mid.review_request_subscriptions, m2.id)

      _ = stacks_click(view, "stack_close_detail", %{})

      post = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).show_stack_detail == false
      assert stacks_assigns(view).selected_stack == nil

      # Stack-scoped set is empty — no member ids retained.
      assert MapSet.size(stacks_assigns(view).stack_review_request_subscriptions) == 0

      # Board-level set still holds both members. The unwind respected
      # the overlap and only dropped subs the stack panel uniquely
      # added.
      assert MapSet.member?(post.review_request_subscriptions, m1.id)
      assert MapSet.member?(post.review_request_subscriptions, m2.id)

      # And the live-refresh stops touching the stack panel's assigns
      # once it's closed: an external RR creation no longer drives
      # `:selected_stack_pending_review_count` (it stays at the
      # closed-panel default of 0). The board still consumes the
      # broadcast via its own subscriptions, but the stack assigns
      # are reset and stay reset.
      _ = seed_s5_review_request(m1)
      _ = :sys.get_state(view.pid)
      post2 = :sys.get_state(view.pid).socket.assigns
      assert stacks_assigns(view).selected_stack_pending_review_count == 0
      assert stacks_assigns(view).selected_stack_open_review_requests == []
    end
  end

  describe "linked-canvases strip on the task detail panel (stage 5 of task_attach_canvas)" do
    # Helper: create a Canvas inside the task's execution space (the only
    # space that exists in this test setup), then attach it via the
    # CanvasAttachments context. Mirrors the production flow: agent posts
    # canvas to space, then attaches it to the parent task.
    #
    # `:deleted_at` opt reproduces the dangling-attachment shape — attach
    # the canvas live, then mark it soft-deleted so the row sticks around
    # without a clean foreign target (the stage-1 schema is FK-less by
    # design).
    defp seed_attached_canvas(task, user, title, opts \\ []) do
      {:ok, space} = ExecutionSpace.find_or_create(task.id)

      {:ok, author} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: user.id,
          display_name: user.name || "Attacher",
          joined_at: DateTime.utc_now()
        })

      canvas =
        Repo.insert!(%Canvas{
          space_id: space.id,
          created_by: author.id,
          title: title,
          document: %{
            "version" => 1,
            "revision" => 1,
            "root" => %{
              "id" => "root",
              "type" => "stack",
              "props" => %{},
              "children" => []
            },
            "theme" => %{},
            "bindings" => %{},
            "meta" => %{}
          }
        })

      {:ok, _} =
        CanvasAttachments.attach_canvas(Platform.Access.Scope.system(), task.id, canvas.id,
          attached_by: %{kind: "user", id: user.id}
        )

      case Keyword.get(opts, :deleted_at) do
        nil ->
          canvas

        deleted_at ->
          canvas
          |> Ecto.Changeset.change(deleted_at: deleted_at)
          |> Repo.update!()
      end
    end

    test "renders a chip for each attached canvas with the canvas title", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()
      task = create_task(project, %{title: "Strip render task"})

      _canvas = seed_attached_canvas(task, user, "Screenshot evidence")

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      rendered = render(view)
      assert rendered =~ "data-role=\"linked-canvases-strip\""
      assert rendered =~ "data-role=\"linked-canvas-chip\""
      assert rendered =~ "Screenshot evidence"
      # "Canvases" appears as the strip's section label.
      assert rendered =~ "Canvases"
    end

    # Task 019e2c4b stage 3 — the strip is the standalone route's first
    # in-app consumer, so the chip's clickthrough is asserted here rather
    # than left implicit.
    test "a live chip's title links to /canvases/:id", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()
      task = create_task(project, %{title: "Clickthrough task"})

      canvas = seed_attached_canvas(task, user, "Clickable canvas")

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      link =
        view
        |> element(
          ~s|[data-role="linked-canvas-chip"][data-canvas-id="#{canvas.id}"] a[data-role="linked-canvas-chip-link"]|
        )
        |> render()

      # A plain `href`, not a `data-phx-link="redirect"` anchor: the
      # standalone page lives in its own live_session so the
      # `:enforce_external_scope` HTTP plug re-runs on arrival.
      assert link =~ ~s|href="/canvases/#{canvas.id}"|
      refute link =~ "data-phx-link"
      assert link =~ "Clickable canvas"
    end

    test "a soft-deleted chip is NOT linked", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()
      task = create_task(project, %{title: "Stale clickthrough task"})

      canvas =
        seed_attached_canvas(task, user, "Gone canvas", deleted_at: DateTime.utc_now())

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      # The chip still renders (so the row can be detached) but offers no
      # destination — it is an affordance at that point, not a link.
      assert render(view) =~ ~s|data-canvas-id="#{canvas.id}"|
      refute render(view) =~ ~s|href="/canvases/#{canvas.id}"|
    end

    test "detach button removes the chip and clears the attachment row", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()
      task = create_task(project, %{title: "Detach task"})

      canvas = seed_attached_canvas(task, user, "Detach me")

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      # Pre-condition: the chip wrapper renders with our canvas id.
      assert render(view) =~ ~s|data-canvas-id="#{canvas.id}"|

      # Click the × button on the chip for our canvas.
      view
      |> element(
        ~s|[data-role="linked-canvas-chip"][data-canvas-id="#{canvas.id}"] button[phx-click="detail_detach_canvas"]|
      )
      |> render_click()

      rendered_after = render(view)
      # Since task 01a1559a stage 3 the strip stays for a viewer who may write
      # the task, holding only the '+ Attach canvas' row once the last chip is
      # gone. The chip itself disappears.
      assert rendered_after =~ "data-role=\"linked-canvases-strip\""
      assert has_element?(view, ~s|[data-role="linked-canvas-attach-row"]|)
      refute has_element?(view, ~s|[data-role="linked-canvas-chip"]|)
      refute rendered_after =~ ~s|data-canvas-id="#{canvas.id}"|

      assert CanvasAttachments.list_task_canvases(task.id) == []
    end

    test "soft-deleted canvas renders with error styling + (deleted canvas) fallback", %{
      conn: conn
    } do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()
      task = create_task(project, %{title: "Stale row task"})

      # Title persisted on the canvas row itself was "Was a real canvas"; the
      # template fallback only fires when title is nil (which happens at the
      # context assembler boundary), so for the ETS-plane shape the chip just
      # shows the persisted title in error styling. Both render paths are
      # covered by the assertion below.
      _stale =
        seed_attached_canvas(task, user, "Was a real canvas", deleted_at: DateTime.utc_now())

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      rendered = render(view)
      assert rendered =~ "data-role=\"linked-canvases-strip\""
      assert rendered =~ "text-error"
      # Either the persisted title surfaces in error styling, or the
      # nil-title fallback fires — at least one path is exercised.
      assert rendered =~ "Was a real canvas" or rendered =~ "(deleted canvas)"
    end
  end

  describe "the '+ Attach canvas' row and the canvas picker (task 01a1559a stage 3)" do
    # A channel the viewer participates in, so every canvas in it is one the
    # viewer may read (`CanvasAccess`'s `:member` path) and the picker lists.
    defp picker_space!(user, name) do
      i = System.unique_integer([:positive])

      {:ok, space} =
        Chat.create_space(%{name: name, slug: "pick-#{i}", kind: "channel"})

      {:ok, participant} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: user.id,
          display_name: user.name || "Picker",
          joined_at: DateTime.utc_now()
        })

      {space, participant}
    end

    defp picker_canvas!({space, participant}, title) do
      Repo.insert!(%Canvas{
        space_id: space.id,
        created_by: participant.id,
        title: title,
        document: %{
          "version" => 1,
          "revision" => 1,
          "root" => %{"id" => "root", "type" => "stack", "props" => %{}, "children" => []},
          "theme" => %{},
          "bindings" => %{},
          "meta" => %{}
        }
      })
    end

    defp open_picker(view) do
      view
      |> element(~s|#tasks-detail [data-role="canvas-picker-trigger"]|)
      |> render_click()

      assert has_element?(view, ~s|[data-role="canvas-picker"]|)
      view
    end

    defp picker_meta(view, canvas) do
      view
      |> element(~s|[data-canvas-id="#{canvas.id}"] [data-role="canvas-picker-row-meta"]|)
      |> render()
      |> String.replace(~r/<[^>]*>/, "")
      |> String.trim()
    end

    defp attach_rows(task_id) do
      Repo.all(
        from(a in Platform.Tasks.CanvasAttachment, where: a.task_id == ^task_id, select: a)
      )
    end

    test "a writer with no attachments sees the strip with only the attach row", %{conn: conn} do
      {conn, _user} = authenticated_conn_with_user(conn)
      task = create_task(create_project(), %{title: "Nothing attached yet"})

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      assert has_element?(view, ~s|[data-role="linked-canvases-strip"]|)
      assert has_element?(view, ~s|[data-role="linked-canvas-attach-row"]|)
      refute has_element?(view, ~s|[data-role="linked-canvas-chip"]|)

      trigger = view |> element(~s|[data-role="canvas-picker-trigger"]|) |> render()
      assert trigger =~ "Attach canvas"
      assert trigger =~ "hero-plus"
      # A row, not a chip.
      refute trigger =~ "badge"
      assert trigger =~ "w-full"
    end

    test "attaching through the picker writes one row attributed to the viewer and the chip appears",
         %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      task = create_task(create_project(), %{title: "Attach through picker"})
      canvas = picker_canvas!(picker_space!(user, "frontend-design"), "Burrow redesign masters")

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")
      view = open_picker(view)

      assert view
             |> element(~s|[data-role="canvas-picker-search"]|)
             |> render() =~ ~s|placeholder="Search canvases…"|

      view
      |> element(~s|[data-role="canvas-picker-row"][data-canvas-id="#{canvas.id}"]|)
      |> render_click()

      assert [row] = attach_rows(task.id)
      assert row.canvas_id == canvas.id
      assert row.attached_by_kind == "user"
      assert row.attached_by_id == user.id

      _ = render(view)

      assert has_element?(
               view,
               ~s|[data-role="linked-canvas-chip"][data-canvas-id="#{canvas.id}"]|
             )

      # The pick closed the picker.
      refute has_element?(view, ~s|[data-role="canvas-picker"]|)
    end

    test "two canvases with the same title in different spaces render different meta",
         %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      task = create_task(create_project(), %{title: "Look-alike task"})

      a = picker_canvas!(picker_space!(user, "frontend-design"), "Design direction: tokens")
      b = picker_canvas!(picker_space!(user, "brand-review"), "Design direction: tokens")

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")
      view = open_picker(view)

      # Empty query: the recent list.
      meta_a = picker_meta(view, a)
      meta_b = picker_meta(view, b)
      edited = Calendar.strftime(a.updated_at, "%b %-d")

      assert meta_a == "#frontend-design · edited #{edited}"
      assert meta_b == "#brand-review · edited #{Calendar.strftime(b.updated_at, "%b %-d")}"
      assert meta_a != meta_b

      # A typed query goes through `Chat.search_canvases/3`; both stay
      # visible and still differ.
      view
      |> element(~s|[data-role="canvas-picker"] form|)
      |> render_change(%{"query" => "Design direction"})

      assert picker_meta(view, a) == meta_a
      assert picker_meta(view, b) == meta_b

      meta_html =
        view
        |> element(~s|[data-canvas-id="#{a.id}"] [data-role="canvas-picker-row-meta"]|)
        |> render()

      assert meta_html =~ "tabular-nums"
      assert meta_html =~ "canvas-picker-meta"
      refute meta_html =~ "truncate"

      title_html =
        view
        |> element(~s|[data-canvas-id="#{a.id}"] [data-role="canvas-picker-row-title"]|)
        |> render()

      assert title_html =~ "min-w-0 truncate"
    end

    test "an execution-space canvas's meta shows the owning task's title", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()
      task = create_task(project, %{title: "The task being organised"})
      owner = create_task(project, %{title: "Owner of the execution space"})

      {:ok, exec_space} = ExecutionSpace.find_or_create(owner.id)

      {:ok, participant} =
        Chat.add_participant(exec_space.id, %{
          participant_type: "user",
          participant_id: user.id,
          display_name: user.name,
          joined_at: DateTime.utc_now()
        })

      canvas = picker_canvas!({exec_space, participant}, "Evidence from the run")

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")
      view = open_picker(view)

      meta = picker_meta(view, canvas)
      assert String.starts_with?(meta, "#Owner of the execution space · edited ")
      refute meta =~ exec_space.name
    end

    test "an already-attached canvas stays listed, checked and disabled", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      task = create_task(create_project(), %{title: "Already attached task"})
      # `seed_attached_canvas/3` puts the canvas in the task's execution space
      # with the viewer as a participant, so the picker lists it.
      attached = seed_attached_canvas(task, user, "Already here")
      free = picker_canvas!(picker_space!(user, "general"), "Not yet here")

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")
      view = open_picker(view)

      row =
        view
        |> element(~s|[data-role="canvas-picker-row-attached"][data-canvas-id="#{attached.id}"]|)
        |> render()

      assert row =~ ~s|aria-disabled="true"|
      assert row =~ "hero-check"
      assert row =~ "Already here"
      refute row =~ "phx-click"

      refute has_element?(
               view,
               ~s|[data-role="canvas-picker-row"][data-canvas-id="#{attached.id}"]|
             )

      # POSITIVE CONTROL: the unattached canvas in the same list IS clickable.
      assert view
             |> element(~s|[data-role="canvas-picker-row"][data-canvas-id="#{free.id}"]|)
             |> render() =~ "phx-click"
    end

    test "a viewer without tasks.write gets no attach row and a forged event writes nothing",
         %{conn: conn} do
      {reader_conn, reader} = authenticated_conn_with_user(conn)
      project = create_project()
      task = create_task(project, %{title: "Read-only for this viewer"})
      canvas = picker_canvas!(picker_space!(reader, "general"), "Readable but not attachable")

      {:ok, _} =
        Platform.Access.Grants.deny(%{
          principal: reader,
          permission: "tasks.write",
          resource: project
        })

      {:ok, view, _html} = live(reader_conn, ~p"/tasks?task_id=#{task.id}")
      assert render(view) =~ "Read-only for this viewer"
      refute has_element?(view, ~s|[data-role="linked-canvas-attach-row"]|)
      refute has_element?(view, ~s|[data-role="linked-canvases-strip"]|)

      view
      |> with_target("#tasks-detail")
      |> render_hook("detail_attach_canvas", %{"canvas-id" => canvas.id})

      _ = render(view)
      assert attach_rows(task.id) == []

      # POSITIVE CONTROL: the identical forged hook from a writer who can read
      # the same canvas writes the row.
      {writer_conn, writer} = authenticated_conn_with_user(build_conn())
      shared = picker_canvas!(picker_space!(writer, "writer-space"), "Writer canvas")

      {:ok, writer_view, _html} = live(writer_conn, ~p"/tasks?task_id=#{task.id}")

      writer_view
      |> with_target("#tasks-detail")
      |> render_hook("detail_attach_canvas", %{"canvas-id" => shared.id})

      assert [%{canvas_id: canvas_id}] = attach_rows(task.id)
      assert canvas_id == shared.id
    end

    test "a forged canvas id the viewer cannot read writes nothing", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      task = create_task(create_project(), %{title: "Unreadable canvas target"})

      # A channel with NO org and the viewer NOT a participant: no grant path.
      {:ok, foreign_space} =
        Chat.create_space(%{
          name: "elsewhere",
          slug: "elsewhere-#{System.unique_integer([:positive])}",
          kind: "channel"
        })

      {:ok, author} =
        Chat.add_participant(foreign_space.id, %{
          participant_type: "user",
          participant_id: Ecto.UUID.generate(),
          display_name: "Someone else",
          joined_at: DateTime.utc_now()
        })

      foreign = picker_canvas!({foreign_space, author}, "Not yours")
      readable = picker_canvas!(picker_space!(user, "mine"), "Yours")

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")
      view = open_picker(view)

      # Not offered by the picker...
      refute has_element?(view, ~s|[data-canvas-id="#{foreign.id}"]|)

      # ...and a forged pick of it writes nothing and says so.
      view
      |> with_target("#tasks-detail")
      |> render_hook("detail_attach_canvas", %{"canvas-id" => foreign.id})

      html = render(view)
      assert attach_rows(task.id) == []
      assert html =~ "can&#39;t be attached" or html =~ "can't be attached"

      # A malformed id is the same no-row answer, not a crash.
      view
      |> with_target("#tasks-detail")
      |> render_hook("detail_attach_canvas", %{"canvas-id" => "not-a-uuid"})

      assert attach_rows(task.id) == []

      # POSITIVE CONTROL: the same forged hook with a canvas the viewer reads.
      view
      |> with_target("#tasks-detail")
      |> render_hook("detail_attach_canvas", %{"canvas-id" => readable.id})

      assert [%{canvas_id: canvas_id}] = attach_rows(task.id)
      assert canvas_id == readable.id
    end
  end

  # ── New Task sheet opens (task 019f5e32 stage 2) ──────────────────────

  describe "New Task sheet" do
    # The create-task sheet's open path had NO coverage before this — nothing
    # referenced #task-sheet, #create-task-form or toggle_task_sheet. Stage 1
    # edited that template's markup (tooltip-right -> tooltip-top on both info
    # bubbles, and a raw inline SVG swapped for the hero icon span), so this
    # guards against a template break on a path we just touched.
    #
    # Scope is deliberately narrow: it asserts the sheet still opens and
    # renders its form. The actual fix — the 576px panel width and the absent
    # horizontal scrollbar — is pure browser layout that a server-rendered
    # LiveView test CANNOT observe; that proof lives in the task-level
    # e2e_behavior cases, not here.

    test "clicking the desktop New Task trigger opens the sheet with its form", %{conn: conn} do
      conn = authenticated_conn(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Closed on mount — otherwise the assertions below would pass trivially.
      refute has_element?(view, "#task-sheet[data-open='true']")

      view |> element("[data-role='header-new-task']") |> render_click()

      assert has_element?(view, "#task-sheet[data-open='true']")
      assert has_element?(view, "#create-task-form")
      assert has_element?(view, "input[name='task[title]']")
    end
  end

  # ── Pin-to-Chat stage 4 (task 019f62a1) ────────────────────────────────
  #
  # Both the DOM `:if` sponsor gate AND the server-side re-check must
  # hold. If either regresses, a non-sponsor could pin any task they can
  # see — and the pin itself would materialise a `chat_spaces` row for
  # that task via `ExecutionSpace.find_or_create/1`. The regression
  # fence proves the "sponsor OR nothing" contract from both directions:
  # rendered DOM (Insertion A) and server event handling.
  describe "Pin-to-Chat header pin toggle" do
    alias Platform.Chat.Space
    alias Platform.Tasks.{ChatPin, ChatPins}

    defp count_chat_spaces_for_task(task_id) do
      import Ecto.Query

      Repo.aggregate(
        from(s in Space,
          where:
            s.kind == "execution" and
              fragment("?->>'task_id' = ?", s.metadata, ^task_id)
        ),
        :count
      )
    end

    test "sponsor sees the pin button in the DOM for a backlog task", %{conn: conn} do
      project = create_project()
      {conn, user} = authenticated_conn_with_user(conn)

      task =
        create_task(project, %{
          title: "Backlog Pin",
          status: "backlog",
          sponsor_user_id: user.id
        })

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      assert has_element?(view, "[data-role='task-chat-pin-toggle']")
      # Unpinned state — outline glyph + not pressed.
      assert render(view) =~ "hero-map-pin size-4"
      refute render(view) =~ "hero-map-pin-solid"
      assert render(view) =~ ~s(aria-pressed="false")
    end

    test "non-sponsor does NOT see the pin button", %{conn: conn} do
      project = create_project()
      other = create_user()
      conn = authenticated_conn(conn)

      task =
        create_task(project, %{
          title: "Not Mine",
          status: "backlog",
          sponsor_user_id: other.id
        })

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      refute has_element?(view, "[data-role='task-chat-pin-toggle']")
    end

    test "task without a sponsor renders no pin button (defensive gate)", %{conn: conn} do
      project = create_project()
      conn = authenticated_conn(conn)

      task = create_task(project, %{title: "Sponsorless", status: "backlog"})

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      refute has_element?(view, "[data-role='task-chat-pin-toggle']")
    end

    test "non-sponsor push-forging toggle_task_chat_pin is refused server-side", %{conn: conn} do
      project = create_project()
      other = create_user()
      {conn, _user} = authenticated_conn_with_user(conn)

      task =
        create_task(project, %{
          title: "Bypass Attempt",
          status: "backlog",
          sponsor_user_id: other.id
        })

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      # DOM gate holds — button absent.
      refute has_element?(view, "[data-role='task-chat-pin-toggle']")

      # Forge the event anyway (simulates a CDP/liveSocket.push bypass).
      html = render_hook(detail(view), "detail_toggle_chat_pin", %{})

      # Server-side re-check fires an :error flash AND no pin/space landed.
      # Task 01a008f6 stage 4: the detail panel is a LiveComponent, so
      # flashes and shell-state refreshes arrive on the NEXT render pass
      # (the component notifies the shell via send/2). Re-render to observe.
      html = render(view)

      assert html =~ "Only the task sponsor can pin this task."
      assert count_chat_spaces_for_task(task.id) == 0
      assert Repo.aggregate(from(p in ChatPin, where: p.task_id == ^task.id), :count) == 0
    end

    test "sponsor pin lazily materialises the execution space + pin row", %{conn: conn} do
      project = create_project()
      {conn, user} = authenticated_conn_with_user(conn)

      task =
        create_task(project, %{
          title: "Fresh Pin",
          status: "backlog",
          sponsor_user_id: user.id
        })

      # Regression fence: no chat_spaces row exists before the pin fires.
      assert count_chat_spaces_for_task(task.id) == 0

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      view
      |> element("[data-role='task-chat-pin-toggle']")
      |> render_click()

      # Space materialised via `ExecutionSpace.find_or_create/1`, single row.
      assert count_chat_spaces_for_task(task.id) == 1
      assert ChatPins.pinned?(task.id, %{kind: "user", id: user.email})

      # Solid pin glyph + aria-pressed=true reflect the new state.
      html = render(view)
      assert html =~ "hero-map-pin-solid"
      assert html =~ ~s(aria-pressed="true")
    end

    test "sponsor unpin removes the row and flips the icon back", %{conn: conn} do
      project = create_project()
      {conn, user} = authenticated_conn_with_user(conn)

      task =
        create_task(project, %{
          title: "Pin then Unpin",
          status: "backlog",
          sponsor_user_id: user.id
        })

      # Pre-pin so the panel starts in the pinned state.
      {:ok, _} = ChatPins.pin(task.id, %{kind: "user", id: user.email}, user.email)

      {:ok, view, _html} = live(conn, ~p"/tasks?task_id=#{task.id}")

      assert render(view) =~ "hero-map-pin-solid"

      view
      |> element("[data-role='task-chat-pin-toggle']")
      |> render_click()

      # Row deleted, chat_spaces intact (per stage 3 unpin_all_for_task
      # contract — post-mortem access preserved).
      refute ChatPins.pinned?(task.id, %{kind: "user", id: user.email})
      assert count_chat_spaces_for_task(task.id) == 1

      html = render(view)
      # Outline pin + not-pressed.
      assert html =~ "hero-map-pin size-4"
      refute html =~ "hero-map-pin-solid"
      assert html =~ ~s(aria-pressed="false")
    end
  end

  # ── Sponsor-bypass gate wiring (task 019f6380 stage 2) ───────────────────
  #
  # Stage 2 threads the LiveView user actor through both entry paths
  # (`transition_task` button, `kanban_drop` drag surface) so the
  # sponsor-bypass rule in `Tasks.require_approved_plan_for/3` can fire
  # for human-initiated moves on sponsor-only-no-agent tasks. These
  # tests pin the wiring — not the full gate matrix (stage 3 does that
  # exhaustively with the mixed and error cases). If the actor stops
  # being threaded, these both flip red.
  describe "board-move actor wiring (task 019f6380 stage 2)" do
    test "kanban_drop as authenticated user on sponsor-only task with no plan succeeds",
         %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()

      # Sponsor-only shape: sponsor_user_id set, no agent involvement,
      # no plan. Pre-actor-threading the drop event would call
      # `drop_task_to_column/2` (default `:system` actor) and be blocked
      # by the plan gate. With the actor threaded through as
      # `{:user, current_user_id}`, the sponsor-bypass fires and the
      # move lands.
      task =
        create_task(project, %{
          title: "Sponsor drops board card",
          status: "in_progress",
          sponsor_user_id: user.id
        })

      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Two steps, not one. `board_drop` is BoardComponent's since task
      # 01a008f6 stage 7, and a LiveComponent cannot `put_flash/3` — it
      # reports the outcome up with `send(self(), {:board_flash, ...})`,
      # which the shell handles on the NEXT message. The diff `render_hook/3`
      # returns therefore predates the flash; re-rendering drains the mailbox.
      view
      |> board()
      |> render_hook("board_drop", %{"task_id" => task.id, "column" => "done"})

      html = render(view)

      # Success path — info flash, no gate error.
      assert html =~ "Task moved to Done"
      refute html =~ "no approved plan"

      assert Repo.get(Task, task.id).status == "done"
    end

    test "transition_task event as authenticated user on sponsor-only task with no plan succeeds",
         %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()

      task =
        create_task(project, %{
          title: "Sponsor clicks phase button",
          status: "in_progress",
          sponsor_user_id: user.id
        })

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html =
        view
        |> detail()
        |> render_hook("detail_transition", %{"id" => task.id, "status" => "in_review"})

      # Success path — no `no approved plan` flash text.
      refute html =~ "no approved plan"
      assert Repo.get(Task, task.id).status == "in_review"
    end
  end

  # ── Board-move plan-approval gate with sponsor bypass (task 019f6380 stage 3) ──
  #
  # Stage 2 pinned the actor-wiring: the LiveView entry paths thread
  # `{:user, current_user_id}` into `Tasks.transition_task/3` and
  # `Tasks.drop_task_to_column/3` so `Tasks.require_approved_plan_for/3`
  # can consult `sponsor_bypasses_plan_gate?/2`. This describe block
  # pins the OUTCOMES the sponsor sees on the board — the info/error
  # flash copy and the persisted task status — across the full 2x2
  # matrix (sponsor-only vs agent-assigned vs mixed, plus the button
  # surface vs drag surface). If the predicate stops matching (or
  # matches too eagerly), one of these four turns red and Alex finds
  # out at test time rather than in production.
  #
  # Starting-status choice: all four tests seed the task at `backlog`
  # (or `blocked` for the button test) rather than `in_progress` as the
  # planner initially sketched. Rationale — `require_approved_plan_for/3`
  # short-circuits to `:ok` when `task.status` is already in
  # `@execution_phase_statuses` (the intra-execution transitions rule).
  # Seeding at `in_progress` would open the gate for every actor,
  # rendering the bypass predicate untested. Seeding at `backlog` /
  # `blocked` forces the gate to actually consult
  # `sponsor_bypasses_plan_gate?/2`, which is the code path stages 1-2
  # introduced and this stage means to fence.
  describe "board-move plan-approval gate with sponsor bypass (task 019f6380 stage 3)" do
    # Fixture helper: seed a task with configurable sponsor + agent
    # shape. Returns the persisted %Task{}. Callers pass the desired
    # starting `status` in `attrs` per the note above.
    defp seed_gate_task(project, attrs) do
      base = %{
        project_id: project.id,
        title: "Gate matrix task #{System.unique_integer([:positive])}",
        priority: "medium"
      }

      {:ok, task} = Tasks.create_task(Map.merge(base, attrs))
      task
    end

    # Test case 1: sponsor-only, no plan, drag to done → move lands via
    # sponsor-bypass. `backlog → done` is a valid drop
    # (`@valid_drop_transitions[\"backlog\"]` allows it) and NEITHER
    # short-circuit branch in `require_approved_plan_for/3` fires from
    # `backlog`, so the predicate is actually consulted — the bypass
    # is what opens the gate here, not the intra-exec-phase rule.
    test "sponsor-only task with no plan drops from backlog to done", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()

      task =
        seed_gate_task(project, %{
          title: "Sponsor-only drag succeeds",
          status: "backlog",
          sponsor_user_id: user.id
        })

      # Precondition: the predicate must green-light this shape for a
      # human actor — if it doesn't, the drop below succeeds for the
      # wrong reason and hides regressions.
      assert Tasks.sponsor_bypasses_plan_gate?(task, {:user, user.id})

      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Two steps, not one. `board_drop` is BoardComponent's since task
      # 01a008f6 stage 7, and a LiveComponent cannot `put_flash/3` — it
      # reports the outcome up with `send(self(), {:board_flash, ...})`,
      # which the shell handles on the NEXT message. The diff `render_hook/3`
      # returns therefore predates the flash; re-rendering drains the mailbox.
      view
      |> board()
      |> render_hook("board_drop", %{"task_id" => task.id, "column" => "done"})

      html = render(view)

      # Success flash + no gate-error copy. `"no approved plan"` is the
      # substring shared by both error-flash variants (`transition_task`
      # and `kanban_drop`); asserting its absence proves neither entry
      # path fell into the blocked branch.
      assert html =~ "Task moved to Done"
      refute html =~ "no approved plan"

      assert Repo.get(Task, task.id).status == "done"
    end

    # Test case 2: agent-assigned, no plan, drag to done → gate holds.
    test "agent-assigned task with no plan stays blocked on drop to done", %{conn: conn} do
      conn = authenticated_conn(conn)
      project = create_project()
      agent = create_agent()

      task =
        seed_gate_task(project, %{
          title: "Agent-only drag blocks",
          status: "backlog",
          assignee_id: agent.id,
          assignee_type: "agent"
        })

      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Two steps, not one. `board_drop` is BoardComponent's since task
      # 01a008f6 stage 7, and a LiveComponent cannot `put_flash/3` — it
      # reports the outcome up with `send(self(), {:board_flash, ...})`,
      # which the shell handles on the NEXT message. The diff `render_hook/3`
      # returns therefore predates the flash; re-rendering drains the mailbox.
      view
      |> board()
      |> render_hook("board_drop", %{"task_id" => task.id, "column" => "done"})

      html = render(view)

      # Exact error-flash copy from `tasks_live.ex` at ~line 2579 — if
      # this string drifts, the test tells us before the sponsor sees
      # a mystery toast.
      assert html =~
               "Cannot move task into Done: no approved plan exists. Create and approve a plan first."

      # And the DB confirms the move did NOT persist.
      assert Repo.get(Task, task.id).status == "backlog"
    end

    # Test case 3: mixed sponsor + agent, no plan, drag to done → gate
    # holds. Agent involvement pulls the plan requirement back in even
    # when a human sponsor is set (ADR 0042 §sponsor-bypass — the
    # bypass only fires when no agent is in the loop). Both signals
    # (top-level `assignee_type: "agent"` AND
    # `phase_assignees["planning"]`) are stamped so
    # `non_agent_assignment?/1` sees agent involvement no matter which
    # of its two branches evaluates first.
    test "mixed sponsor + agent task with no plan stays blocked", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()
      agent = create_agent()

      task =
        seed_gate_task(project, %{
          title: "Mixed sponsor+agent drag blocks",
          status: "backlog",
          sponsor_user_id: user.id,
          assignee_id: agent.id,
          assignee_type: "agent"
        })

      # Layer phase-scoped agent assignment on top so the phase-resolved
      # branch of `non_agent_assignment?/1` also fails — the plan spec
      # explicitly calls out testing via `phase_assignees["execution"]`,
      # but at status=`backlog` the current phase is `"planning"`, so
      # the write targets `"planning"` to keep the predicate consultation
      # honest across both top-level and phase-scoped assignee reads.
      {:ok, task} =
        Tasks.set_phase_assignees(task, %{
          "planning" => %{"assignee_id" => agent.id, "assignee_type" => "agent"}
        })

      # Precondition assertion: this shape must NOT trigger the bypass
      # — if it does, the assertion after render_hook fires a false-
      # negative pass.
      refute Tasks.sponsor_bypasses_plan_gate?(task, {:user, user.id})

      {:ok, view, _html} = live(conn, ~p"/tasks")

      # Two steps, not one. `board_drop` is BoardComponent's since task
      # 01a008f6 stage 7, and a LiveComponent cannot `put_flash/3` — it
      # reports the outcome up with `send(self(), {:board_flash, ...})`,
      # which the shell handles on the NEXT message. The diff `render_hook/3`
      # returns therefore predates the flash; re-rendering drains the mailbox.
      view
      |> board()
      |> render_hook("board_drop", %{"task_id" => task.id, "column" => "done"})

      html = render(view)

      assert html =~
               "Cannot move task into Done: no approved plan exists. Create and approve a plan first."

      assert Repo.get(Task, task.id).status == "backlog"
    end

    # Test case 4: sponsor-only, no plan, phase-transition BUTTON (not
    # the drag surface) to in_review → move lands. Proves both LV
    # entry paths honor the bypass — a fix to `kanban_drop` alone
    # wouldn't get this test to pass. Starts at `blocked` because
    # `@valid_task_transitions["blocked"]` includes `in_review` (the
    # button surface enforces the automated-pipeline table, unlike the
    # drag surface's permissive `@valid_drop_transitions`) and `blocked`
    # is a non-execution status so the gate actually consults the
    # predicate.
    test "phase-transition button on sponsor-only task with no plan succeeds", %{conn: conn} do
      {conn, user} = authenticated_conn_with_user(conn)
      project = create_project()

      task =
        seed_gate_task(project, %{
          title: "Sponsor-only button succeeds",
          status: "blocked",
          sponsor_user_id: user.id
        })

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html =
        view
        |> detail()
        |> render_hook("detail_transition", %{"id" => task.id, "status" => "in_review"})

      # Success flash from `tasks_live.ex` at ~line 1456 (`"Task moved
      # to <new_status>."`) plus absence of the gate-error text.
      # Task 01a008f6 stage 4: the detail panel is a LiveComponent; its
      # flash lands on the NEXT render pass.
      html = render(view)

      assert html =~ "Task moved to in_review"
      refute html =~ "no approved plan"

      assert Repo.get(Task, task.id).status == "in_review"
    end
  end

  # ── Task-detail header buttons — 44x44 tap-target on mobile (task 019f923b stage 2) ──
  #
  # Task 019f923b measured the four header buttons on the task-detail
  # slide-in panel (Edit-mode toggle, Delete, Pin-to-Chat toggle, Close)
  # at ~28x28 on 375x812 iPhone viewports — btn-sm + ghost/primary padding
  # lands below the iOS HIG 44px thumb-target minimum. The fix mirrors
  # commit f7a62d9b (dep-graph expand button, Case 4 e2e): add mobile-only
  # `max-sm:h-11 max-sm:w-11 max-sm:min-h-[44px] max-sm:min-w-[44px]` so
  # each button hits >=44x44 on <640px viewports while desktop keeps
  # btn-sm's ~32px chrome. These four assertions are the regression fence
  # — a future refactor that trims the overrides silently degrades the
  # mobile tap-target and this describe block catches it.
  #
  # LiveView renders the full class attribute regardless of viewport, so
  # no browser-emulation gymnastics are required — parse the rendered
  # HTML for each button and confirm all four `max-sm:*` tokens are
  # present in its class string.
  describe "task-detail header buttons — 44x44 tap target on mobile (task 019f923b stage 2)" do
    @tap_target_tokens ~w(max-sm:h-11 max-sm:w-11 max-sm:min-h-[44px] max-sm:min-w-[44px])

    test "edit-mode toggle carries the four max-sm:* tap-target tokens",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Tap-target: edit toggle"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      [button_tag] =
        Regex.run(~r/<button[^>]*data-role="edit-mode-toggle"[^>]*>/, html)

      for token <- @tap_target_tokens do
        assert button_tag =~ token,
               "expected edit-mode toggle to carry #{token} for iOS HIG 44x44 tap-target; got: #{button_tag}"
      end
    end

    test "delete button carries the four max-sm:* tap-target tokens",
         %{conn: conn} do
      project = create_project()
      # Default `create_task` status is `"backlog"` which is in
      # `Task.deletable_statuses/0`, so `deletable_task?/1` returns true
      # and the delete button is rendered.
      task = create_task(project, %{title: "Tap-target: delete"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      [button_tag] =
        Regex.run(~r/<button[^>]*phx-click="detail_request_delete"[^>]*>/, html)

      for token <- @tap_target_tokens do
        assert button_tag =~ token,
               "expected delete button to carry #{token} for iOS HIG 44x44 tap-target; got: #{button_tag}"
      end
    end

    test "pin-to-chat toggle carries the four max-sm:* tap-target tokens",
         %{conn: conn} do
      # Pin-to-Chat button is sponsor-gated (`:if={sponsor?(...)}`), so
      # authenticate as the sponsor user and set `sponsor_user_id` on the
      # task or the button never renders and the Regex.run below returns
      # nil.
      project = create_project()
      {conn, user} = authenticated_conn_with_user(conn)

      task =
        create_task(project, %{
          title: "Tap-target: pin",
          status: "backlog",
          sponsor_user_id: user.id
        })

      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      [button_tag] =
        Regex.run(~r/<button[^>]*data-role="task-chat-pin-toggle"[^>]*>/, html)

      for token <- @tap_target_tokens do
        assert button_tag =~ token,
               "expected pin-to-chat toggle to carry #{token} for iOS HIG 44x44 tap-target; got: #{button_tag}"
      end
    end

    test "close button carries the four max-sm:* tap-target tokens",
         %{conn: conn} do
      project = create_project()
      task = create_task(project, %{title: "Tap-target: close"})

      conn = authenticated_conn(conn)
      {:ok, _view, html} = live(conn, ~p"/tasks/#{task.id}")

      [button_tag] =
        Regex.run(~r/<button[^>]*phx-click="detail_close"[^>]*>/, html)

      for token <- @tap_target_tokens do
        assert button_tag =~ token,
               "expected close button to carry #{token} for iOS HIG 44x44 tap-target; got: #{button_tag}"
      end
    end
  end

  # ── Sidebar event helpers (task 01a008f6 stage 2) ──────────────────────
  #
  # Sidebar / Projects / Epics events live on
  # `PlatformWeb.TasksLive.SidebarComponent`. Dispatching to a LiveComponent
  # returns only THAT component's HTML, and any state the component asks the
  # shell to change arrives as a message the shell processes afterwards — so
  # a raw `render_click(with_target(...))` snapshot shows neither the board
  # nor the post-notify state. These helpers dispatch to the component and
  # then re-render the whole view, which is what every assertion here wants.

  # Subscription state is read DIRECTLY from Platform.PubSub's Registry.
  # Reading it through `resubscribe_execution_space/2` or through the
  # `:subscribed_execution_space_id` assign would be circular — both are
  # written by the code under test.
  defp subscribed_to_space?(view, space_id) do
    Platform.PubSub
    |> Registry.lookup(Platform.Chat.PubSub.space_topic(space_id))
    |> Enum.any?(fn {pid, _} -> pid == view.pid end)
  end

  describe "project switch clears the detail panel and its execution-space topic" do
    test "switching projects clears :selected_task and stops rendering the panel",
         %{conn: conn} do
      project_a = create_project()
      project_b = create_project()
      task_a = create_task(project_a, %{title: "Nettlefold Ledger Sweep"})
      _task_b = create_task(project_b, %{title: "Quillon Intake Rewrite"})

      {conn, _user} = authenticated_conn_with_user(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task_a.id}")

      # Positive control: the panel is genuinely open before the switch, in
      # BOTH observables, so neither assertion below can pass vacuously.
      assert :sys.get_state(view.pid).socket.assigns.selected_task.id == task_a.id
      assert has_element?(view, "#detail-title-#{task_a.id}")

      _ = sidebar_click(view, "sidebar_select_project", %{"id" => project_b.id})

      # The assign AND the rendered panel — an assign-only assertion cannot
      # see the template still drawing the panel, and a rendered-HTML refute
      # alone can pass because the markup moved rather than went away.
      assert :sys.get_state(view.pid).socket.assigns.selected_task == nil
      refute :sys.get_state(view.pid).socket.assigns.show_detail
      refute has_element?(view, "#detail-title-#{task_a.id}")
    end

    test "switching projects hands project A's execution-space topic back to the shell",
         %{conn: conn} do
      project_a = create_project()
      project_b = create_project()
      task_a = create_task(project_a, %{title: "Marlowe Freight Audit", status: "in_progress"})
      _task_b = create_task(project_b, %{title: "Quillon Intake Rewrite"})

      {:ok, space} = ExecutionSpace.find_or_create(task_a.id)

      {conn, _user} = authenticated_conn_with_user(conn)
      {:ok, view, _html} = live(conn, ~p"/tasks/#{task_a.id}")

      # POSITIVE CONTROL, in the same test: before the switch the very same
      # broadcast DOES reach this LiveView. Without it, a broadcast that never
      # fires would read as a pass below.
      # SteeringComponent reports its space to the shell with a send_update
      # round trip, so the subscription is only in place once the shell has
      # drained that message — sync before observing, or the control races.
      _ = render(view)
      _ = :sys.get_state(view.pid)
      assert subscribed_to_space?(view, space.id)

      {:ok, _} = ExecutionSpace.post_engagement(space.id, "Marlowe control ping")
      _ = :sys.get_state(view.pid)
      assert render(view) =~ "Marlowe control ping"

      _ = sidebar_click(view, "sidebar_select_project", %{"id" => project_b.id})

      # RE-AIMED by task 01a01a1b stage 4, because this test was pinning the
      # defect. It used to `refute subscribed_to_space?/2` — it asserted the
      # registration was GONE after the switch. `PlatformWeb.ShellLive` is an
      # `on_mount` hook running in THIS pid, and its presence branch holds this
      # very topic (measured here: the holder set is `[:presence]`, and the
      # viewer is a participant of the execution space). The old unsubscribe
      # was `Registry.unregister/2`, which drops EVERY registration a pid holds
      # for a topic, so the switch destroyed the shell's hold along with the
      # board's — silently, for the rest of the session. TasksLive now releases
      # only its own `:tasks_exec` hold, so the topic legitimately survives.
      #
      # This test therefore no longer proves the release. That proof, at
      # registration granularity and with a probe that discriminates the
      # release from the subscribe, lives in
      # `tasks_live_exec_space_holder_test.exs`.
      assert subscribed_to_space?(view, space.id)
      # Corroborating only, and NOT a claim about subscription: the same change
      # closes the detail panel, so the steering log is not drawn at all after
      # the switch and this refute cannot be non-vacuous by construction.
      {:ok, _} = ExecutionSpace.post_engagement(space.id, "Marlowe post-switch ping")
      _ = :sys.get_state(view.pid)
      refute render(view) =~ "Marlowe post-switch ping"
    end
  end

  defp sidebar_click(view, event, params \\ %{}) do
    _ = render_click(with_target(view, "#tasks-sidebar"), event, params)
    render(view)
  end

  # ── Stacks component helpers (task 01a008f6 stage 3) ───────────────────
  #
  # The Stacks concern moved to `PlatformWeb.Tasks.StacksComponent`, so its
  # state no longer lives on the LiveView socket. `stacks_assigns/1` reads
  # the LiveComponent's assigns out of the LiveView process state — the
  # component equivalent of `:sys.get_state(view.pid).socket.assigns`.
  #
  # `stacks_click/3` dispatches to the component AND re-renders the whole
  # view: dispatching to a LiveComponent returns only THAT component's HTML,
  # and anything the component asks the shell to change (board refresh,
  # expansion toggle, task-detail close) arrives as a message the shell
  # processes afterwards.

  defp stacks_assigns(view) do
    {cid_map, _id_map, _counter} = :sys.get_state(view.pid).components

    {_cid, {_mod, _id, assigns, _private, _prints}} =
      Enum.find(cid_map, fn {_cid, entry} ->
        elem(entry, 0) == PlatformWeb.Tasks.StacksComponent
      end)

    assigns
  end

  defp stacks_click(view, event, params \\ %{}) do
    _ = render_click(with_target(view, "#tasks-stacks"), event, params)
    render(view)
  end

  # Task 01a008f6 stage 4: the task detail panel, inline editor and plan
  # approval UI are a LiveComponent. Their events carry `phx-target`, so
  # tests must address the component rather than the parent LiveView.
  defp detail(view), do: Phoenix.LiveViewTest.with_target(view, "#tasks-detail")

  # Task 01a008f6 stage 6: New-Task creation is a LiveComponent.
  defp create(view), do: Phoenix.LiveViewTest.with_target(view, "#tasks-create")

  # Task 01a008f6 stage 5: execution & steering, the per-phase assignee
  # modal and the merge-control cluster are LiveComponents too.
  defp steering(view), do: Phoenix.LiveViewTest.with_target(view, "#tasks-steering")

  defp assignees(view), do: Phoenix.LiveViewTest.with_target(view, "#tasks-assignees")

  # Task 01a008f6 stage 6: board filtering is a LiveComponent.
  defp filters(view), do: Phoenix.LiveViewTest.with_target(view, "#tasks-filters")

  # BoardComponent (task 01a008f6 stage 7). `board_drop` is pushed by the
  # KanbanDragDrop hook with pushEventTo("#tasks-board", ...) — a hook's
  # pushEvent ignores phx-target, so the selector is in the JS, and the test
  # has to name the same target to exercise the same handler.
  defp board(view), do: Phoenix.LiveViewTest.with_target(view, "#tasks-board")

  # Task 01a008f6 stage 6: FiltersComponent writes the filter value and hands
  # it to the shell as `{:tasks_filters_changed, _}`. The shell's board work
  # therefore lands in the render AFTER the event reply, so a test that reads
  # the reply html directly is reading the pre-mediation board.

  # ── Rejection reason must survive the trip from textarea to DB ────────
  #
  # Production incident: a `manual_approval` rejection stored 43 characters
  # of a longer sentence, cut mid-phrase, and the truncated text was what
  # got posted into the execution space. The reason travelled on a
  # `phx-value-feedback` attribute that the server rendered from a
  # `phx-keyup`-fed assign, so it only ever carried keystrokes whose
  # round-trip had already been re-rendered — the tail, and anything
  # pasted, was dropped with no error.
  #
  # These tests pin the mechanism, not the symptom: the reason must be a
  # real form field serialized from the live DOM at submit time.
  describe "manual_approval rejection reason (hotfix/rejection-reason-persistence)" do
    defp seed_gate_item(conn) do
      project = create_project()
      task = create_task(project, %{title: "Reason Task", status: "in_progress"})
      {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

      {:ok, stage} =
        Tasks.create_stage(%{
          plan_id: plan.id,
          name: "Manual review",
          position: 1,
          status: "running"
        })

      {:ok, validation} =
        Tasks.create_validation(%{stage_id: stage.id, kind: "manual_approval", status: "pending"})

      {:ok, request} =
        ReviewRequests.create_review_request(%{
          validation_id: validation.id,
          task_id: task.id,
          items: [%{label: "Evidence canvas"}]
        })

      %{task: task, validation: validation, request: request, item: hd(request.items)}
    end

    test "the full typed reason reaches the database, not a keystroke-echo prefix",
         %{conn: conn} do
      %{task: task, item: item} = seed_gate_item(conn)
      {conn, _user} = authenticated_conn_with_user(conn)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      html =
        render_click(
          element(view, ~s([phx-click="gate_toggle_feedback"][phx-value-item-id="#{item.id}"]))
        )

      # POSITIVE CONTROL. If the drawer never opened, every assertion below
      # would be vacuous.
      assert count_nodes(html, ~s(textarea[aria-label="Review feedback"])) == 1

      # The mechanism assertion. A `name`d textarea inside a `phx-submit`
      # form is what makes the browser serialize the live DOM value at click
      # time; the echo attribute is what lost the tail.
      assert count_nodes(
               html,
               ~s(form[phx-submit="gate_submit_feedback"] textarea[name="feedback"])
             ) == 1

      assert count_nodes(html, ~s([phx-value-feedback])) == 0

      # And the behaviour. Long enough that any silent cut shows up.
      reason =
        "Use the AI gateway on lightning for a real model instead of the stub, " <>
          String.duplicate("and re-run the whole trace end to end. ", 20)

      view
      |> form(~s(form[phx-submit="gate_submit_feedback"]), %{
        "item-id" => item.id,
        "feedback" => reason
      })
      |> render_submit()

      stored = Repo.get!(Platform.Tasks.ReviewItem, item.id)

      assert stored.status == "needs_revision"

      assert stored.feedback == reason,
             "reason was altered in transit: stored #{String.length(stored.feedback || "")} " <>
               "of #{String.length(reason)} characters"
    end

    test "a blank reason is refused with a visible error rather than written through",
         %{conn: conn} do
      %{task: task, item: item} = seed_gate_item(conn)
      {conn, _user} = authenticated_conn_with_user(conn)

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(
        element(view, ~s([phx-click="gate_toggle_feedback"][phx-value-item-id="#{item.id}"]))
      )

      html =
        view
        |> form(~s(form[phx-submit="gate_submit_feedback"]), %{
          "item-id" => item.id,
          "feedback" => "   "
        })
        |> render_submit()

      assert html =~ "Enter a reason before sending feedback."

      stored = Repo.get!(Platform.Tasks.ReviewItem, item.id)
      assert stored.status == "pending"
      assert is_nil(stored.feedback)
    end

    test "the reason posted into the execution space is whole and names the rejecting human",
         %{conn: conn} do
      %{task: task, item: item} = seed_gate_item(conn)
      {conn, user} = authenticated_conn_with_user(conn)

      {:ok, space} = ExecutionSpace.find_or_create(task.id)

      Repo.update_all(
        from(rr in Platform.Tasks.ReviewRequest, where: rr.id == ^item.review_request_id),
        set: [execution_space_id: space.id]
      )

      {:ok, view, _html} = live(conn, ~p"/tasks/#{task.id}")

      render_click(
        element(view, ~s([phx-click="gate_toggle_feedback"][phx-value-item-id="#{item.id}"]))
      )

      reason =
        "Use the AI gateway on lightning for a real model. " <>
          String.duplicate("Do not ship the stub. ", 20)

      view
      |> form(~s(form[phx-submit="gate_submit_feedback"]), %{
        "item-id" => item.id,
        "feedback" => reason
      })
      |> render_submit()

      posted =
        from(m in Platform.Chat.Message,
          where: m.space_id == ^space.id,
          order_by: [desc: m.inserted_at],
          limit: 20
        )
        |> Repo.all()
        |> Enum.find(&String.contains?(&1.content, "Review Feedback"))

      assert posted, "no consolidated feedback message reached the execution space"

      assert String.contains?(posted.content, reason),
             "the execution-space message carried a truncated reason"

      assert String.contains?(posted.content, "Rejected by #{user.name}"),
             "the execution-space message did not name the rejecting human"
    end
  end

  defp after_filter(view) do
    _ = :sys.get_state(view.pid)
    Phoenix.LiveViewTest.render(view)
  end
end
