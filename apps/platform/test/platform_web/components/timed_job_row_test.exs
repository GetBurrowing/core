defmodule PlatformWeb.Components.TimedJobRowTest do
  @moduledoc """
  The report of a timed job's run as a row in a space (task 01a2a5fc stage 3).

  Every report here is a real one: a run that ended and the message
  `Platform.AgentJobs.Report` posted for it.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.Component, only: [sigil_H: 2]
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Platform.AgentJobFixtures

  alias Platform.{AgentJobs, Chat}
  alias Platform.AgentJobs.{Job, Report, Run, Runs}
  alias Platform.Chat.Message
  alias Platform.Repo
  alias PlatformWeb.Components.{ChatMessage, TimedJobRow}

  @now ~U[2027-01-11 12:00:00.000000Z]
  @instructions "Read the secret plan first."

  setup do
    ctx = agent_with_space!(%{name: "Ada"})
    Map.put(ctx, :job, job!(ctx, %{name: "Nightly review", instructions: @instructions}, @now))
  end

  defp at(minutes, from), do: DateTime.add(from, minutes * 60, :second)
  defp due(ctx), do: Repo.reload!(ctx.job).next_due_at

  defp ended!(ctx, status, attrs \\ %{}) do
    due = due(ctx)
    {:ok, run} = Runs.claim(ctx.job.id, due)
    {:ok, _} = Runs.start(run.id, due)
    {:ok, run} = Runs.finish(run.id, status, attrs, at(14, due))
    posted!(run)
  end

  defp missed!(ctx) do
    {:ok, run} = Runs.claim(ctx.job.id, due(ctx))
    [run] = Runs.expire(run.start_by)
    posted!(run)
  end

  defp posted!(run) do
    {:ok, _} = Report.post(run, run.finished_at)
    Repo.get!(Message, run.report_message_id)
  end

  defp row(msg), do: rendered_to_string(TimedJobRow.row(%{msg: msg, __changed__: nil}))
  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> squish()
  defp squish(text), do: text |> String.split() |> Enum.join(" ")
  defp find(html, selector), do: html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)

  defp part(html, role),
    do: html |> find(~s([data-role="#{role}"])) |> LazyHTML.text() |> squish()

  test "each outcome shows its word, not only a colour", ctx do
    looks =
      for {msg, word, sentence, colour} <- [
            {ended!(ctx, "passed", %{summary: "Fine."}), "Passed", "Finished at 02:14",
             "success"},
            {ended!(ctx, "failed", %{cause: "check"}), "Failed", "The check did not pass",
             "error"},
            {ended!(ctx, "empty"), "Empty", "Run finished without a result", "error"},
            {missed!(ctx), "Missed", "Run did not start", "error"}
          ] do
        html = row(msg)
        assert part(html, "timed-job-outcome") == word
        assert part(html, "timed-job-title") == "Nightly review"
        assert part(html, "timed-job-due") =~ ~r/^Ada · Due \d+ Jan, 02:00 UTC · #{sentence}$/
        assert html =~ "border-l-#{colour}"

        assert [icon] =
                 find(html, "span.shrink-0 > span[aria-hidden=true]")
                 |> LazyHTML.attribute("class")

        assert icon =~ "text-#{colour}"
        icon |> String.split() |> hd()
      end

    # Told apart without colour, too.
    assert looks == Enum.uniq(looks)
  end

  test "a run core couldn't verify never shows Passed", ctx do
    attrs = %{
      cause: "check",
      summary: "All done.",
      agent_check: %{"passed" => true, "notes" => "Looks right."},
      core_check: %{
        "passed" => false,
        "problems" => [%{"problem" => "not_found", "kind" => "file", "name" => "report.pdf"}]
      }
    }

    html = row(ended!(ctx, "failed", attrs))
    refute html =~ "Passed"
    assert part(html, "timed-job-outcome") == "Failed"
    assert text(html) =~ "Check report.pdf was not found."
  end

  test "an empty run says why before what the agent wrote", ctx do
    artifact = %{
      "kind" => "file",
      "id" => Platform.Types.UUIDv7.generate(),
      "name" => "report.txt",
      "problem" => "empty"
    }

    msg = ended!(ctx, "empty", %{summary: "The file is ready.", artifacts: [artifact]})

    # From the run, and from the message once the run is gone.
    for render <- [fn -> row(msg) end, fn -> Repo.delete!(ctx.agent) && row(msg) end] do
      text = render.() |> String.replace("><", "> <") |> text()

      assert text =~
               "Run finished without a result Reason: The file is empty. The file is ready."
    end
  end

  test "missing values say Not recorded", ctx do
    details = missed!(ctx) |> row() |> find("details") |> LazyHTML.text() |> squish()

    # Core notes when a run was given up. It did not finish then.
    assert details =~ ~r/^View run details Due 12 Jan, 02:00 UTC/

    for label <- ~w(Started Finished Output Check),
        do: assert(details =~ "#{label} Not recorded")

    due = due(ctx)
    {:ok, run} = Runs.claim(ctx.job.id, due)
    {:ok, run} = Runs.start(run.id, due)
    [run] = Runs.expire(run.finish_by)
    details = run |> posted!() |> row() |> find("details") |> LazyHTML.text() |> squish()
    assert details =~ "Started 13 Jan, 02:00 UTC Finished Not recorded"
  end

  test "the details of a passed run, and links to what it made", ctx do
    canvas = Platform.Types.UUIDv7.generate()

    artifacts = [
      %{"kind" => "canvas", "id" => canvas, "name" => "Findings", "problem" => nil},
      %{"kind" => "file", "id" => canvas, "name" => "gone.txt", "problem" => "not_found"}
    ]

    attrs = %{
      summary: "Three findings.",
      artifacts: artifacts,
      agent_check: %{"passed" => true, "notes" => "Opened all three."}
    }

    html = row(ended!(ctx, "passed", attrs))
    assert part(html, "timed-job-summary") == "Three findings."

    assert html |> find("a") |> LazyHTML.attribute("href") |> Enum.uniq() == [
             "/canvases/#{canvas}"
           ]

    refute html =~ "gone.txt"

    details = html |> find("details") |> LazyHTML.text() |> squish()
    assert details =~ "Finished 12 Jan, 02:14 UTC Output Findings Check Opened all three."
  end

  test "earlier missed runs: with 'also' in a missed report, without it in the others", ctx do
    missed = missed!(ctx)
    due = due(ctx)
    # The next one is missed less than 20 hours after the last report: held.
    Repo.update_all(Run, set: [finished_at: at(-60, due)])
    {:ok, run} = Runs.claim(ctx.job.id, due)
    assert [%Run{report_state: "held"}] = Runs.expire(run.start_by)

    refute row(missed) =~ "earlier"
    assert row(ended!(ctx, "passed", %{summary: "Back"})) =~ "1 earlier run was missed."

    Repo.update_all(from(r in Run, where: r.status == "missed"), set: [missed_before: 3])
    assert row(missed) =~ "3 earlier runs were also missed."
  end

  test "the row says when the job stops, and shows UTC when its zone is not known", ctx do
    Repo.update_all(Job, set: [time_zone: "Mars/Olympus"])
    {:ok, run} = Runs.claim(ctx.job.id, due(ctx))
    html = run |> posted!() |> row()

    assert part(html, "timed-job-due") == "Ada · Due 12 Jan, 02:00 UTC · Run did not start"

    assert html =~
             "This job is paused because its schedule or time zone is no longer valid. Ask Ada to set it up again."
  end

  test "times are in the job's zone, on both sides of the change to summer time", ctx do
    :ok = AgentJobs.delete({:agent, ctx.agent.id}, ctx.job.id)
    zone = %{name: "Paris", schedule: "0 2 * * *", time_zone: "Europe/Paris"}
    job = job!(ctx, zone, ~U[2027-03-26 12:00:00.000000Z])
    ctx = %{ctx | job: job}

    rows = for _ <- 1..3, do: ctx |> ended!("passed", %{summary: "x"}) |> row()

    assert Enum.map(rows, &part(&1, "timed-job-due")) == [
             "Ada · Due 27 Mar, 02:00 CET · Finished at 02:14",
             "Ada · Due 28 Mar, 03:00 CEST · Finished at 03:14",
             "Ada · Due 29 Mar, 02:00 CEST · Finished at 02:14"
           ]

    assert Enum.at(rows, 2) |> find("details") |> LazyHTML.text() |> squish() =~
             "Started 29 Mar, 02:00 CEST Finished 29 Mar, 02:14 CEST"
  end

  test "a deleted run still renders its text", ctx do
    artifact = %{
      "kind" => "canvas",
      "id" => Platform.Types.UUIDv7.generate(),
      "name" => "Findings",
      "problem" => nil
    }

    msg = ended!(ctx, "passed", %{summary: "Three findings.", artifacts: [artifact]})
    Repo.delete!(ctx.agent)
    html = row(msg)

    assert part(html, "timed-job-outcome") == "Passed"
    assert part(html, "timed-job-title") == "Nightly review"

    for line <- [
          "Ada · Due 12 Jan, 02:00 UTC · Finished at 02:14",
          "Three findings.",
          "Output: Findings"
        ],
        do: assert(html =~ line)

    refute html =~ "View run details"
  end

  test "a message that is not the run's own report shows nothing of the run", ctx do
    msg = ended!(ctx, "passed", %{summary: "Only for this space."})
    forged = %{msg | id: Platform.Types.UUIDv7.generate(), content: "Passed · Something else"}
    html = row(forged)
    refute html =~ "Only for this space."
    assert part(html, "timed-job-title") == "Something else"

    for run_id <- ["nonsense", nil, 7],
        do: assert(row(put_in(msg.metadata["run_id"], run_id)) =~ "Nightly review")
  end

  test "agent text is escaped", ctx do
    bad = "<img src=x onerror=alert(1)>"
    {:ok, _} = AgentJobs.update({:agent, ctx.agent.id}, ctx.job.id, %{name: "Job #{bad}"})

    artifact = %{
      "kind" => "file",
      "id" => Platform.Types.UUIDv7.generate(),
      "name" => bad,
      "problem" => nil
    }

    msg =
      ended!(ctx, "passed", %{
        summary: "Sum #{bad}",
        artifacts: [artifact],
        agent_check: %{"passed" => true, "notes" => "Note #{bad}"}
      })

    for render <- [fn -> row(msg) end, fn -> Repo.delete!(ctx.agent) && row(msg) end] do
      html = render.()
      refute html =~ "<img"
      assert html =~ "Sum &lt;img"
      assert html =~ "Job &lt;img"
    end
  end

  test "the instructions are not in the row", ctx do
    refute row(ended!(ctx, "passed", %{summary: "Fine."})) =~ @instructions
    refute row(missed!(ctx)) =~ @instructions
  end

  test "a long title wraps", ctx do
    name = String.duplicate("long", 25)
    {:ok, _} = AgentJobs.update({:agent, ctx.agent.id}, ctx.job.id, %{name: name})
    html = row(missed!(ctx))
    assert part(html, "timed-job-title") == name
    [class] = html |> find(~s([data-role="timed-job-title"])) |> LazyHTML.attribute("class")
    assert class =~ "wrap-anywhere"
    refute class =~ "truncate"
  end

  test "a report has no reply toolbar and keeps the day line", ctx do
    msg = ctx |> missed!() |> Map.put(:day_label, ~D[2027-01-12])
    assigns = %{msg: msg}

    html =
      rendered_to_string(~H"""
      <ChatMessage.chat_message
        dom_id="row-1"
        msg={@msg}
        current_participant={nil}
        agent_participant_ids={MapSet.new()}
        participants_map={%{}}
        quick_emojis={["👍"]}
        pinned_message_ids={MapSet.new()}
        canvases_by_id={%{}}
        attachments_map={%{}}
        thread_previews={%{}}
        expanded_threads={MapSet.new()}
        inline_thread_messages={%{}}
      />
      """)

    assert html =~ ~s(data-role="timed-job-report")
    assert html =~ "js-date-separator"
    refute html =~ "message-row-inner"
    refute html =~ "MessageGestures"
  end

  test "in a group chat, a person who doesn't manage the agent reads the details",
       %{conn: conn} = ctx do
    reader = Platform.InsightFixtures.person!("member")
    {:ok, group} = Chat.create_space(%{kind: "group"})
    join!(group, ctx.agent)

    {:ok, _} =
      Chat.add_participant(group.id, %{
        participant_type: "user",
        participant_id: reader.id,
        display_name: reader.name,
        joined_at: DateTime.utc_now()
      })

    {:ok, _} = AgentJobs.update({:agent, ctx.agent.id}, ctx.job.id, %{space_id: group.id})

    assert ended!(ctx, "failed", %{cause: "agent_failed", summary: "No access."}).space_id ==
             group.id

    conn = Plug.Test.init_test_session(conn, current_user_id: reader.id)
    {:ok, view, _html} = live(conn, "/chat/#{group.id}")
    row = view |> element(~s([data-role="timed-job-report"])) |> render()
    assert row =~ "Ada could not finish the work"
    assert row =~ "View run details"
    refute row =~ @instructions
  end
end
