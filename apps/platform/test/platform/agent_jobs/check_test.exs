defmodule Platform.AgentJobs.CheckTest do
  @moduledoc """
  Who judges a run (task 01a2a5fc stage 2): the decision as a table of facts,
  and the facts as `timed_job_run_finish` finds them.
  """
  use Platform.DataCase, async: false

  import Platform.AgentJobFixtures

  alias Platform.AgentJobs.{Check, Run, Runs}
  alias Platform.Chat
  alias Platform.Chat.Attachments.ToolHandlers
  alias Platform.Federation.ToolSurface

  @report %{"kind" => "report", "min" => 1}
  @file_expected %{"kind" => "file", "min" => 1}

  defp facts(overrides) do
    Map.merge(
      %{
        outcome: "done",
        check_passed: true,
        check_notes: "Opened it, 3 findings.",
        summary: "Three findings.",
        artifacts: [],
        expects: @report
      },
      Map.new(overrides)
    )
  end

  defp file(problem), do: %{kind: "file", id: "f", name: "report.txt", problem: problem}

  describe "decide/1" do
    for {name, overrides, status, cause, core?} <- [
          {"both hold: passed", [], "passed", nil, true},
          {"done with a blank report is empty", [summary: " "], "empty", nil, true},
          {"done without a report is empty", [summary: nil], "empty", nil, true},
          {"check_passed without notes fails", [check_notes: " "], "failed", "check", true},
          {"check_passed false fails", [check_passed: false], "failed", "check", true},
          {"the agent could not do it", [outcome: "failed", summary: nil], "failed",
           "agent_failed", true}
        ] do
      test name do
        verdict = Check.decide(facts(unquote(overrides)))
        assert {verdict.status, verdict.cause} == {unquote(status), unquote(cause)}
        assert verdict.core_check["passed"] == unquote(core?)
      end
    end

    test "check_passed false with a good file fails, and the two verdicts are kept apart" do
      verdict =
        Check.decide(facts(check_passed: false, artifacts: [file(nil)], expects: @file_expected))

      assert verdict.status == "failed"
      assert verdict.agent_check["passed"] == false
      assert verdict.core_check == %{"passed" => true, "problems" => []}
    end

    test "every named artifact must hold, whatever the agent says" do
      for problem <- [:not_found, :not_by_agent, :before_start] do
        verdict = Check.decide(facts(artifacts: [file(nil), file(problem)]))
        assert {verdict.status, verdict.cause} == {"failed", "check"}
        assert verdict.agent_check["passed"]
        assert [%{"problem" => found}] = verdict.core_check["problems"]
        assert found == to_string(problem)
      end
    end

    test "only empty artifacts is empty, one empty beside a good one fails" do
      assert Check.decide(facts(artifacts: [file(:empty)])).status == "empty"
      assert Check.decide(facts(artifacts: [file(:empty), file(nil)])).status == "failed"
    end

    test "too few of the expected kind fails" do
      two = %{"kind" => "file", "min" => 2}

      assert %{status: "failed", core_check: %{"problems" => [%{"found" => 1, "expected" => 2}]}} =
               Check.decide(facts(artifacts: [file(nil)], expects: two))

      canvas = %{file(nil) | kind: "canvas"}

      assert %{status: "failed", core_check: %{"problems" => [%{"found" => 0}]}} =
               Check.decide(facts(artifacts: [canvas], expects: @file_expected))

      assert Check.decide(facts(artifacts: [file(nil)], expects: @file_expected)).status ==
               "passed"
    end
  end

  describe "through the tool" do
    setup do
      root = Platform.TestTemp.mkdir!("agent-jobs")
      previous = Application.get_env(:platform, :chat_attachments_root)
      Application.put_env(:platform, :chat_attachments_root, root)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:platform, :chat_attachments_root, previous),
          else: Application.delete_env(:platform, :chat_attachments_root)
      end)

      {:ok, agent_with_space!()}
    end

    # A run that has started a minute ago, by the real clock.
    defp going!(ctx, expects) do
      job = job!(ctx, %{expects: expects}, DateTime.utc_now())
      now = DateTime.utc_now()
      Repo.update_all(Platform.AgentJobs.Job, set: [next_due_at: now])
      {:ok, run} = Runs.claim(job.id, now)
      {:ok, run} = Runs.start(run.id, now)

      Repo.update_all(from(j in Platform.AgentJobs.Job),
        set: [next_due_at: nil, status: "paused"]
      )

      run
    end

    defp finish(ctx, run, artifacts, extra \\ %{}) do
      args =
        Map.merge(
          %{
            "run_id" => run.id,
            "outcome" => "done",
            "summary" => "Done.",
            "check_passed" => true,
            "check_notes" => "Read it.",
            "artifacts" => artifacts
          },
          extra
        )

      ToolSurface.execute("timed_job_run_finish", args, tool_context(ctx))
    end

    defp upload!(ctx, bytes, name \\ "report.txt") do
      {:ok, %{id: id}} =
        ToolHandlers.upload_inline(
          %{
            "space_id" => ctx.space.id,
            "filename" => name,
            "content_type" => "text/plain",
            "data_base64" => Base.encode64(bytes)
          },
          tool_context(ctx)
        )

      %{"kind" => "file", "id" => id}
    end

    # The second way: reserve, then the bytes arrive over HTTP.
    defp upload_by_post!(ctx, bytes) do
      {:ok, %{upload_url: url}} =
        ToolHandlers.upload_start(
          %{
            "space_id" => ctx.space.id,
            "filename" => "report.txt",
            "content_type" => "text/plain",
            "byte_size" => byte_size(bytes)
          },
          tool_context(ctx)
        )

      %URI{path: path} = URI.parse(url)

      conn =
        Phoenix.ConnTest.build_conn()
        |> Plug.Conn.put_req_header("content-type", "text/plain")
        |> Phoenix.ConnTest.dispatch(PlatformWeb.Endpoint, :post, path, bytes)

      %{"id" => id} = Phoenix.ConnTest.json_response(conn, 200)
      %{"kind" => "file", "id" => id}
    end

    defp canvas!(ctx, document) do
      participant = Chat.get_agent_participant(ctx.space.id, ctx.agent.id)

      {:ok, canvas} =
        Chat.create_canvas(%{
          space_id: ctx.space.id,
          created_by: participant.id,
          title: "Findings",
          document: document
        })

      %{"kind" => "canvas", "id" => canvas.id}
    end

    defp document(children) do
      put_in(Platform.Chat.CanvasDocument.new(), ["root", "children"], children)
    end

    defp markdown(text),
      do: %{"id" => "m1", "type" => "markdown", "props" => %{"content" => text}, "children" => []}

    test "a file uploaded in the run passes", ctx do
      run = going!(ctx, @file_expected)
      assert {:ok, %{status: "passed", problems: []}} = finish(ctx, run, [upload!(ctx, "news")])

      assert %Run{status: "passed", artifacts: [%{"name" => "report.txt", "problem" => nil}]} =
               Repo.reload!(run)
    end

    test "an artifact older than the start fails", ctx do
      old = upload!(ctx, "old")
      run = going!(ctx, @file_expected)

      assert {:ok, %{status: "failed", sentence: "The check did not pass", problems: problems}} =
               finish(ctx, run, [old])

      assert problems == [
               "report.txt was made before this run.",
               "Expected 1 file, but none was made."
             ]
    end

    test "the same bytes uploaded again during the run pass (attachment_upload_inline)", ctx do
      old = upload!(ctx, "same every night")
      run = going!(ctx, @file_expected)
      again = upload!(ctx, "same every night")
      assert again == old
      assert {:ok, %{status: "passed"}} = finish(ctx, run, [again])
    end

    test "the same bytes uploaded again during the run pass (attachment_upload_start)", ctx do
      old = upload_by_post!(ctx, "same every night")
      run = going!(ctx, @file_expected)
      again = upload_by_post!(ctx, "same every night")
      assert again == old
      assert {:ok, %{status: "passed"}} = finish(ctx, run, [again])
    end

    test "the same file named without a new upload fails", ctx do
      old = upload!(ctx, "same")
      upload!(ctx, "same")
      run = going!(ctx, @file_expected)
      assert {:ok, %{status: "failed"}} = finish(ctx, run, [old])
    end

    test "an upload before the start doesn't count", ctx do
      other = agent!()
      join!(ctx.space, other)
      theirs = upload!(%{ctx | agent: other}, "shared")
      upload!(ctx, "shared")
      run = going!(ctx, @file_expected)

      assert {:ok, %{status: "failed", problems: ["report.txt was made before this run." | _]}} =
               finish(ctx, run, [theirs])
    end

    test "bytes another agent uploaded first pass once this agent has uploaded them in the run",
         ctx do
      other = agent!()
      join!(ctx.space, other)
      upload!(%{ctx | agent: other}, "shared")
      run = going!(ctx, @file_expected)
      assert {:ok, %{status: "passed"}} = finish(ctx, run, [upload!(ctx, "shared")])
    end

    test "an artifact by someone else fails", ctx do
      other = agent!()
      join!(ctx.space, other)
      run = going!(ctx, @file_expected)
      theirs = upload!(%{ctx | agent: other}, "theirs")

      assert {:ok, %{status: "failed", problems: [problem | _]}} = finish(ctx, run, [theirs])
      assert problem == "report.txt was not made by #{ctx.agent.name}."
    end

    test "a 0-byte file is empty", ctx do
      run = going!(ctx, @file_expected)
      file = upload!(ctx, "x")
      Repo.update_all(Platform.Chat.Attachment, set: [byte_size: 0])

      assert {:ok, %{status: "empty", sentence: "Run finished without a result"}} =
               finish(ctx, run, [file])
    end

    test "one that isn't there, or that the agent may not read, was not found", ctx do
      elsewhere = agent_with_space!()
      hidden = upload!(elsewhere, "hidden")
      run = going!(ctx, @report)
      missing = Platform.Types.UUIDv7.generate()

      artifacts = [
        hidden,
        %{"kind" => "file", "id" => missing},
        %{"kind" => "canvas", "id" => missing},
        %{"kind" => "canvas", "id" => "no-id"}
      ]

      assert {:ok, %{status: "failed", problems: problems}} = finish(ctx, run, artifacts)
      # One line per problem, at most three.
      assert problems == [
               "#{hidden["id"]} was not found.",
               "#{missing} was not found.",
               "#{missing} was not found."
             ]
    end

    test "a canvas made in the run passes, a blank one is empty", ctx do
      expects = %{"kind" => "canvas", "min" => 1}
      run = going!(ctx, expects)

      assert {:ok, %{status: "passed"}} =
               finish(ctx, run, [canvas!(ctx, document([markdown("Three findings")]))])

      for children <- [[], [markdown(" ")]] do
        run = going!(ctx, expects)
        assert {:ok, %{status: "empty"}} = finish(ctx, run, [canvas!(ctx, document(children))])
      end
    end

    test "an older canvas counts once the agent has changed it, also to the same content", ctx do
      expects = %{"kind" => "canvas", "min" => 1}
      canvas = canvas!(ctx, document([markdown("Same")]))
      run = going!(ctx, expects)

      assert {:ok, %{status: "failed", problems: ["Findings was made before this run." | _]}} =
               finish(ctx, run, [canvas])

      run = going!(ctx, expects)

      {:ok, _} =
        ToolSurface.execute(
          "canvas_patch",
          %{
            "canvas_id" => canvas["id"],
            "base_revision" => 1,
            "operations" => [["set_props", "m1", %{"content" => "Same"}]]
          },
          Map.put(
            tool_context(ctx),
            :agent_participant_id,
            Chat.get_agent_participant(ctx.space.id, ctx.agent.id).id
          )
        )

      assert {:ok, %{status: "passed"}} = finish(ctx, run, [canvas])
      Platform.Chat.Canvas.Server.stop(canvas["id"])
    end

    test "a project file is refused with a way out, and the run goes on", ctx do
      project = project_file!()
      run = going!(ctx, @file_expected)

      assert {:error, %{code: :project_file, recoverable: true}} =
               finish(ctx, run, [%{"kind" => "file", "id" => project}])

      assert %Run{status: "running"} = Repo.reload!(run)
      assert {:ok, %{status: "passed"}} = finish(ctx, run, [upload!(ctx, "attached")])
      assert {:error, %{code: :ended}} = finish(ctx, run, [])
    end

    defp project_file! do
      org_id = Platform.TenancyFixtures.acme_org_id()

      {:ok, project} =
        Platform.Tasks.create_project(%{
          name: "P",
          slug: "p-#{System.unique_integer([:positive])}",
          org_id: org_id
        })

      {:ok, file} =
        Platform.Files.create_file(%{
          project_id: project.id,
          org_id: org_id,
          name: "a.txt",
          original_filename: "a.txt",
          content_type: "text/plain",
          byte_size: 1,
          storage_key: "files/#{Ecto.UUID.generate()}",
          content_hash: "h",
          ingest_status: "pending"
        })

      file.id
    end
  end
end
