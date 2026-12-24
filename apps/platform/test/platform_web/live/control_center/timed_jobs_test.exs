defmodule PlatformWeb.ControlCenter.TimedJobsTest do
  @moduledoc "\"Timed jobs\" on an agent's page (task 01a2a5fc stage 3)."
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Platform.AgentJobFixtures

  alias Platform.{AgentJobs, Chat}
  alias Platform.AgentJobs.{Job, Report, Run, Runs}
  alias Platform.Chat.Message
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @section "#agent-timed-jobs"

  setup do
    {:ok, agent_with_space!(%{name: "Ada"})}
  end

  defp page(ctx, user) do
    conn = Plug.Test.init_test_session(ctx.conn, current_user_id: user.id)
    {:ok, view, _html} = live(conn, "/control/#{ctx.agent.slug}")
    view
  end

  defp section(view), do: view |> element(@section) |> render() |> text()

  defp text(html) do
    html
    |> String.replace("><", "> <")
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> words()
  end

  defp words(text), do: text |> String.split() |> Enum.join(" ")

  defp press(view, job, event),
    do: view |> element("#timed-job-#{job.id} [phx-click=#{event}]") |> render_click()

  defp send_event(view, event, job),
    do: view |> with_target(@section) |> render_click(event, %{"id" => job.id})

  test "without a job it says how to get one", ctx do
    assert section(page(ctx, ctx.owner)) ==
             "Timed jobs No timed jobs. Ask Ada in a chat to do something on a schedule."
  end

  test "the owner and an admin see and pause", ctx do
    for {user, name} <- [{ctx.owner, "One"}, {Platform.InsightFixtures.person!("admin"), "Two"}] do
      job = job!(ctx, %{name: name, time_zone: "Europe/Paris"}, DateTime.utc_now())
      view = page(ctx, user)
      text = section(view)
      assert text =~ "#{name} #{ctx.space.name} On 0 2 * * * Europe/Paris Next run"
      assert text =~ ~r/Next run \d+ \w+, 02:00 CES?T/
      refute text =~ job.instructions

      press(view, job, "pause")
      assert %Job{status: "paused", paused_reason: "requested"} = Repo.reload!(job)
      assert view |> element("#timed-job-#{job.id}") |> render() =~ "Turn on"
      refute has_element?(view, "#timed-job-#{job.id} [data-role=timed-job-next]")
      :ok = AgentJobs.delete(ctx.scope, job.id)
    end
  end

  test "another member sees no section and their event is refused", ctx do
    job = job!(ctx, %{}, DateTime.utc_now())
    view = page(ctx, Platform.InsightFixtures.person!("member"))
    assert section(view) == ""

    for event <- ~w(pause turn_on delete), do: send_event(view, event, job)
    assert %Job{status: "on"} = Repo.reload!(job)
    assert section(view) == ""
  end

  test "an admin who stopped being one is refused on a page that is still open", ctx do
    job = job!(ctx, %{}, DateTime.utc_now())
    admin = Platform.InsightFixtures.person!("admin")
    view = page(ctx, admin)
    assert section(view) =~ job.name

    Repo.update_all(from(m in OrgMembership, where: m.user_id == ^admin.id),
      set: [role: "member"]
    )

    press(view, job, "pause")
    assert %Job{status: "on"} = Repo.reload!(job)
    assert section(view) == ""
  end

  test "delete asks first and keeps the reports", ctx do
    now = DateTime.utc_now()
    job = job!(ctx, %{}, now)
    {:ok, run} = Runs.claim(job.id, job.next_due_at)
    [run] = Runs.expire(run.start_by)
    {:ok, _} = Report.post(run, now)
    view = page(ctx, ctx.owner)

    assert has_element?(
             view,
             ~s(#timed-job-#{job.id} [phx-click=delete][data-confirm="Delete this timed job? Its reports stay in the space."])
           )

    press(view, job, "delete")
    assert Repo.reload(job) == nil
    assert Repo.reload(run) == nil
    assert %Message{} = Repo.get(Message, run.report_message_id)
    assert section(view) =~ "No timed jobs."
  end

  test "turning on computes the next run from now", ctx do
    long_ago = DateTime.add(DateTime.utc_now(), -30, :day)
    job = job!(ctx, %{}, long_ago)
    {:ok, _} = AgentJobs.pause(ctx.scope, job.id)
    view = page(ctx, ctx.owner)
    press(view, job, "turn_on")

    assert %Job{status: "on", next_due_at: next} = Repo.reload!(job)
    assert DateTime.compare(next, DateTime.utc_now()) == :gt
    assert DateTime.diff(next, DateTime.utc_now(), :hour) < 24
    assert Repo.aggregate(Run, :count) == 0
  end

  test "the last run shows its outcome", ctx do
    job = job!(ctx, %{time_zone: "Europe/Paris"}, ~U[2027-03-26 12:00:00.000000Z])

    for shown <- ["Missed · 27 Mar, 02:00 CET", "Missed · 28 Mar, 03:00 CEST"] do
      {:ok, run} = Runs.claim(job.id, Repo.reload!(job).next_due_at)
      Runs.expire(run.start_by)
      view = page(ctx, ctx.owner)
      assert view |> element("[data-role=timed-job-last]") |> render() |> text() == shown
    end

    # Across the change: 02:00 stays 02:00.
    assert page(ctx, ctx.owner) |> element("[data-role=timed-job-next]") |> render() |> text() ==
             "29 Mar, 02:00 CEST"
  end

  test "a job whose schedule or zone is not valid can't be turned on, and shows UTC", ctx do
    sentence =
      "This job is paused because its schedule or time zone is no longer valid. Ask Ada to set it up again."

    for set <- [[time_zone: "Mars/Olympus"], [schedule: "nightly"]] do
      job = job!(ctx, %{}, ~U[2027-01-11 12:00:00.000000Z])
      Repo.update_all(from(j in Job, where: j.id == ^job.id), set: set)
      {:ok, _} = Runs.claim(job.id, job.next_due_at)
      view = page(ctx, ctx.owner)

      assert section(view) =~ sentence
      assert section(view) =~ "Last run Missed · 12 Jan, 02:00 UTC"
      assert has_element?(view, "#timed-job-#{job.id} [phx-click=turn_on][disabled]")

      # Not only the button: the server refuses too.
      send_event(view, "turn_on", job)
      assert %Job{status: "paused", next_due_at: nil} = Repo.reload!(job)
      assert section(view) =~ sentence

      # Set up again by the agent, it can be.
      me = {:agent, ctx.agent.id}
      {:ok, _} = AgentJobs.update(me, job.id, %{schedule: "0 3 * * *", time_zone: "Etc/UTC"})
      view = page(ctx, ctx.owner)
      refute section(view) =~ sentence
      press(view, job, "turn_on")
      assert %Job{status: "on"} = Repo.reload!(job)
      :ok = AgentJobs.delete(me, job.id)
    end
  end

  test "a refusal to turn on says why", ctx do
    now = DateTime.utc_now()
    quarter = &job!(ctx, %{name: &1, schedule: "*/15 * * * *"}, now)
    first = quarter.("First")
    {:ok, _} = AgentJobs.pause(ctx.scope, first.id)
    quarter.("Second")

    view = page(ctx, ctx.owner)
    press(view, first, "turn_on")
    assert %Job{status: "paused"} = Repo.reload!(first)

    assert section(view) =~
             "This job can't be turned on: Ada would have more than 96 runs a day. Pause another timed job first."

    # Every refusal about the space, not one about the schedule.
    for code <- ~w(space_not_found space_kind space_archived not_in_space)a do
      assert Platform.AgentJobs.Words.not_turned_on(code, "Ada") ==
               "This job is paused because Ada can no longer post in its space."
    end

    Repo.delete!(Chat.get_agent_participant(ctx.space.id, ctx.agent.id))
    press(view, first, "turn_on")
    assert section(view) =~ "This job is paused because Ada can no longer post in its space."
    refute section(view) =~ "96 runs"
  end

  test "why a job stands still: five runs, or an agent that is paused", ctx do
    job = job!(ctx, %{}, DateTime.utc_now())

    Repo.update_all(Job,
      set: [status: "paused", next_due_at: nil, paused_reason: "five_failures"]
    )

    assert section(page(ctx, ctx.owner)) =~
             "This job is paused after 5 runs in a row without a passed result."

    {:ok, _} = AgentJobs.turn_on(ctx.scope, job.id)
    Repo.update_all(Job, set: [held_since: DateTime.utc_now()])
    assert section(page(ctx, ctx.owner)) =~ "This job waits until Ada is active again."
  end
end
