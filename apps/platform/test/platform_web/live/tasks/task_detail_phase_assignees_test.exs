defmodule PlatformWeb.Tasks.TaskDetailPhaseAssigneesTest do
  @moduledoc """
  The Assignees block on the task page names, for each phase, the assignee
  dispatch will use (task 01a2350b stage 2). Before this stage it read the
  stored `phase_assignees` slot alone and said "Unassigned" for phases the
  router sends to the task assignee.

  Rows are read through `[data-role=phase-assignee-row]`, and each must be
  exactly one `<button>` with nothing interactive nested inside it.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Federation.ToolSurface
  alias Platform.{Repo, Tasks}

  defp authenticated_conn(conn) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "phase-assignees-#{n}@example.com",
        name: "Phase Assignees User #{n}",
        oidc_sub: "oidc-phase-assignees-#{n}"
      })
      |> Platform.TenancyFixtures.member_of_all_orgs!()

    init_test_session(conn, current_user_id: user.id)
  end

  defp create_project do
    {:ok, project} =
      Tasks.create_project(%{name: "Phase Rows #{System.unique_integer([:positive])}"})

    project
  end

  defp create_agent(name, status \\ "active") do
    Repo.insert!(%Agent{
      slug: "phase-rows-#{System.unique_integer([:positive])}",
      name: name,
      status: status
    })
  end

  defp create_task(project, attrs) do
    {:ok, task} =
      Tasks.create_task(
        Map.merge(
          %{project_id: project.id, title: "Phase rows task", status: "planning"},
          attrs
        )
      )

    task
  end

  defp entry(%Agent{id: id}), do: %{"assignee_id" => id, "assignee_type" => "agent"}

  defp rows(html) do
    html
    |> LazyHTML.from_document()
    |> LazyHTML.query("#tasks-detail [data-role=phase-assignee-row]")
  end

  defp row(html, phase) do
    found =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query(~s(#tasks-detail [data-role=phase-assignee-row][data-phase="#{phase}"]))

    assert Enum.count(found) == 1, "expected exactly one #{phase} row"
    found
  end

  defp text(node), do: node |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()

  # What a sighted reader sees in a row: the phase label, then the name
  # column. The decorative avatar's initial (aria-hidden) is left out.
  defp row_text(node) do
    text(LazyHTML.query(node, "[data-role=phase-assignee-label]")) <>
      " " <> text(LazyHTML.query(node, "[data-role=phase-assignee-copy]"))
  end

  defp open_phase(view, phase) do
    view
    |> element(~s(#tasks-detail [data-role=phase-assignee-row][data-phase="#{phase}"]))
    |> render_click()
  end

  defp submit(view, assignees) do
    view
    |> form("form[phx-submit=\"save_assignees\"]", %{"assignees" => assignees})
    |> render_submit()
  end

  defp attr(node, name), do: node |> LazyHTML.attribute(name) |> List.first()

  test "only a top-level assignee: execution and review rows name that agent with Same as task assignee",
       %{conn: conn} do
    project = create_project()
    a = create_agent("Ardent (Phase Rows)")

    task =
      create_task(project, %{
        assignee_id: a.id,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(a)}
      })

    {:ok, _view, html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")

    planning = row(html, "planning")
    assert row_text(planning) == "Planning Ardent (Phase Rows)"
    assert attr(planning, "data-source") == "phase"

    for {phase, label} <- [{"execution", "Implementation"}, {"review", "Validation"}] do
      node = row(html, phase)
      assert row_text(node) == "#{label} Ardent (Phase Rows) Same as task assignee"
      assert attr(node, "data-source") == "task"

      assert attr(node, "aria-label") ==
               "#{label}: Ardent (Phase Rows), same as task assignee. Change."
    end

    refute html =~ "Unassigned"
  end

  test "an explicit different reviewer renders as themselves with no second line", %{conn: conn} do
    project = create_project()
    a = create_agent("Ardent (Phase Rows)")
    b = create_agent("Brisk (Phase Rows)")

    task =
      create_task(project, %{
        assignee_id: a.id,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(a), "review" => entry(b)}
      })

    {:ok, _view, html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")

    review = row(html, "review")
    assert row_text(review) == "Validation Brisk (Phase Rows)"
    assert attr(review, "aria-label") == "Validation: Brisk (Phase Rows). Change."
    assert row_text(row(html, "execution")) =~ "Ardent (Phase Rows) Same as task assignee"
  end

  test "an inactive agent keeps its name and shows the unreachable line in place of Same as",
       %{conn: conn} do
    project = create_project()
    _active = create_agent("Present (Phase Rows)")
    c = create_agent("Cobalt (Phase Rows)", "inactive")

    task =
      create_task(project, %{
        assignee_id: c.id,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(c)}
      })

    {:ok, _view, html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")

    execution = row(html, "execution")

    assert row_text(execution) ==
             "Implementation Cobalt (Phase Rows) ▲ No longer available. Choose someone else."

    refute row_text(execution) =~ "Same as"

    assert attr(execution, "aria-label") ==
             "Implementation: Cobalt (Phase Rows), same as task assignee, no longer available. Change."

    assert attr(row(html, "planning"), "aria-label") ==
             "Planning: Cobalt (Phase Rows), no longer available. Change."

    assert [_] = execution |> LazyHTML.query(".text-warning") |> Enum.to_list()
    assert execution |> LazyHTML.query(".text-warning") |> text() == "▲"
  end

  test "no assignee at all renders Unassigned · Assign on every row", %{conn: conn} do
    project = create_project()
    _agent = create_agent("Present (Phase Rows)")
    task = create_task(project, %{})

    {:ok, _view, html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")

    for {phase, label} <- [
          {"planning", "Planning"},
          {"execution", "Implementation"},
          {"review", "Validation"}
        ] do
      node = row(html, phase)
      assert row_text(node) == "#{label} Unassigned · Assign"
      assert attr(node, "aria-label") == "#{label}: unassigned. Assign."
      assert attr(node, "data-source") == "none"
    end
  end

  test "each row is exactly one button, with nothing interactive nested", %{conn: conn} do
    project = create_project()
    a = create_agent("Ardent (Phase Rows)")
    task = create_task(project, %{assignee_id: a.id, assignee_type: "agent"})

    {:ok, _view, html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")

    all = rows(html)
    assert Enum.count(all) == 3
    assert Enum.map(all, &attr(&1, "data-phase")) == ~w(planning execution review)

    for node <- all do
      assert node |> LazyHTML.tag() |> List.first() == "button"
      assert attr(node, "type") == "button"
      inner = LazyHTML.to_html(node)
      assert length(Regex.scan(~r/<button\b/, inner)) == 1
      refute inner =~ ~r/<(a|input|select|textarea)\b|role="button"/
      assert attr(node, "aria-label") =~ ~r/\. (Change|Assign)\.$/
    end
  end

  test "a row opens the modal in Advanced, focused on that phase's picker, blank option first",
       %{conn: conn} do
    project = create_project()
    a = create_agent("Ardent (Phase Rows)")
    b = create_agent("Brisk (Phase Rows)")

    task =
      create_task(project, %{
        assignee_id: a.id,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(a), "review" => entry(b)}
      })

    {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")

    html =
      view
      |> element(~s(#tasks-detail [data-role=phase-assignee-row][data-phase="review"]))
      |> render_click()

    assert html =~ ~r{phx-value-mode="advanced"[^>]*aria-pressed="true"}

    doc = LazyHTML.from_document(html)
    review_picker = LazyHTML.query(doc, "#assignee-picker-review")
    assert attr(review_picker, "phx-mounted") =~ "focus"
    assert attr(LazyHTML.query(doc, "#assignee-picker-execution"), "phx-mounted") == nil

    first = review_picker |> LazyHTML.query("option") |> Enum.at(0)
    assert attr(first, "value") == ""
    assert text(first) == "Same as task assignee (Ardent (Phase Rows))"

    # Choosing it clears the override: review follows the task assignee again.
    view
    |> form("form[phx-submit=\"save_assignees\"]", %{
      "assignees" => %{"planning" => a.id, "execution" => "", "review" => ""}
    })
    |> render_submit()

    assert Tasks.get_task_record(task.id).phase_assignees["review"] == %{}

    review = row(render(view), "review")
    assert row_text(review) == "Validation Ardent (Phase Rows) Same as task assignee"
  end

  test "every close control hides the modal on the client and may run offline (task 01a296f2)",
       %{conn: conn} do
    project = create_project()
    a = create_agent("Ardent (Offline Close)")
    task = create_task(project, %{assignee_id: a.id, assignee_type: "agent"})

    {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")
    html = open_phase(view, "review")

    # The backdrop, the X and Cancel: a JS command that hides the modal and
    # then pushes the close, marked so offline_guard lets it run offline.
    closers =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#assignee-modal [data-offline-ok]")
      |> Enum.to_list()

    assert length(closers) == 3

    for node <- closers do
      click = attr(node, "phx-click")
      assert click =~ ~s("hide"), "expected a JS.hide, got #{click}"
      assert click =~ ~s("to":"#assignee-modal")
      assert click =~ ~s("push"), "expected the close push, got #{click}"
      assert click =~ ~s("close_assignee_modal")
    end

    # Online, the push still closes it on the server.
    view |> element("#assignee-modal button", "Cancel") |> render_click()
    refute has_element?(view, "#assignee-modal")
  end

  test "with no task assignee the blank option reads Unassigned", %{conn: conn} do
    project = create_project()
    _a = create_agent("Ardent (Phase Rows)")
    task = create_task(project, %{})

    {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")

    html =
      view
      |> element(~s(#tasks-detail [data-role=phase-assignee-row][data-phase="planning"]))
      |> render_click()

    first =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#assignee-picker-planning option")
      |> Enum.at(0)

    assert text(first) == "Unassigned"
  end

  test "following rows update in place when the top-level assignee changes", %{conn: conn} do
    project = create_project()
    a = create_agent("Ardent (Phase Rows)")
    b = create_agent("Brisk (Phase Rows)")

    task =
      create_task(project, %{
        assignee_id: a.id,
        assignee_type: "agent",
        phase_assignees: %{"planning" => entry(a)}
      })

    {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")
    assert row_text(row(render(view), "review")) =~ "Ardent (Phase Rows) Same as task assignee"

    # A board broadcast after an out-of-band write (e.g. an agent's task_update).
    {:ok, moved} = Tasks.update_task(task, %{assignee_id: b.id, assignee_type: "agent"})
    send(view.pid, {:task_updated, moved})

    html = render(view)
    assert row_text(row(html, "planning")) == "Planning Ardent (Phase Rows)"
    assert row_text(row(html, "review")) == "Validation Brisk (Phase Rows) Same as task assignee"

    # And the modal's save path ({:assignees_saved, _}) re-renders too.
    {:ok, _} = Tasks.set_phase_assignees(moved, %{"review" => entry(a)})
    send(view.pid, {:assignees_saved, task.id})

    assert row_text(row(render(view), "review")) == "Validation Ardent (Phase Rows)"
  end

  # ── An untouched blank select leaves an absent slot absent (stage 4) ──
  #
  # Review round 1 found the Advanced save writing every phase: a select
  # left blank because no slot was ever stored became `%{}`, a deliberate
  # "same as task assignee" clear the flat fill never overwrites.
  describe "Advanced save over never-stored slots (task 01a2350b stage 4)" do
    test "changing only Review keeps the absent execution slot absent, so a later flat write fills it",
         %{conn: conn} do
      project = create_project()
      a = create_agent("Ardent (Phase Rows)")
      b = create_agent("Brisk (Phase Rows)")

      task =
        create_task(project, %{
          assignee_id: a.id,
          assignee_type: "agent",
          phase_assignees: %{"planning" => entry(a), "review" => entry(b)}
        })

      {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")
      open_phase(view, "review")

      # Execution's select is blank only because no slot was stored.
      submit(view, %{"planning" => a.id, "execution" => "", "review" => ""})

      saved = Tasks.get_task_record(task.id).phase_assignees
      refute Map.has_key?(saved, "execution")
      assert saved["review"] == %{}
      assert saved["planning"] == entry(a)

      {:ok, _} =
        ToolSurface.execute(
          "task_update",
          %{"task_id" => task.id, "assignee_id" => b.id, "assignee_type" => "agent"},
          %{}
        )

      assert Tasks.get_task_record(task.id).phase_assignees["execution"] == entry(b)

      {:ok, _view, html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")
      assert row_text(row(html, "execution")) == "Implementation Brisk (Phase Rows)"
      assert attr(row(html, "execution"), "data-source") == "phase"
    end

    test "choosing blank over a STORED execution assignee still writes the %{} clear",
         %{conn: conn} do
      project = create_project()
      a = create_agent("Ardent (Phase Rows)")
      b = create_agent("Brisk (Phase Rows)")

      task =
        create_task(project, %{
          assignee_id: a.id,
          assignee_type: "agent",
          phase_assignees: %{"planning" => entry(a), "execution" => entry(b)}
        })

      {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")
      open_phase(view, "execution")
      submit(view, %{"planning" => a.id, "execution" => "", "review" => ""})

      saved = Tasks.get_task_record(task.id).phase_assignees
      assert saved["execution"] == %{}
      refute Map.has_key?(saved, "review")
    end

    test "a blank Simple save clears stored slots and leaves absent ones absent",
         %{conn: conn} do
      project = create_project()
      a = create_agent("Ardent (Phase Rows)")

      task =
        create_task(project, %{
          assignee_id: a.id,
          assignee_type: "agent",
          phase_assignees: %{"planning" => entry(a)}
        })

      {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks/#{task.id}")
      open_phase(view, "planning")

      view
      |> element(~s(#assignee-modal button[phx-value-mode="simple"]))
      |> render_click()

      submit(view, %{"all" => ""})

      saved = Tasks.get_task_record(task.id).phase_assignees
      assert saved == %{"planning" => %{}}
    end
  end
end
