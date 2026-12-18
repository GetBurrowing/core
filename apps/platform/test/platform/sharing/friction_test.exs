defmodule Platform.Sharing.FrictionTest do
  @moduledoc """
  Task 01a1b678 stage 3: agent friction reports. Repeated friction files ONE
  report through `Platform.Feedback.Submission` (the `feedback_submit` path)
  against the `Req.Test` broker stub; later occurrences dedupe; the window,
  the per-install weekly cap and the off switch hold.

  async: false: flips `:feedback_policy`, `:feedback_rate_limits` and
  `:friction_reports`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Agents.Agent
  alias Platform.Chat.Message
  alias Platform.Federation.ToolArguments
  alias Platform.Federation.ToolCallRecord
  alias Platform.Repo
  alias Platform.Sharing
  alias Platform.Sharing.{Friction, FrictionEvent, FrictionReport}

  @broker Platform.Feedback.GithubPublisher.Broker

  setup do
    saved =
      for key <- [:feedback_policy, :feedback_rate_limits, :friction_reports],
          do: {key, Application.fetch_env(:platform, key)}

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:platform, key, v)
          :error -> Application.delete_env(:platform, key)
        end
      end
    end)

    Application.put_env(:platform, :feedback_policy, "quarantined")
    Application.put_env(:platform, :feedback_rate_limits, per_actor: 50, per_installation: 50)

    Application.put_env(:platform, :friction_reports,
      threshold: 3,
      window_days: 7,
      max_reports_per_install_per_week: 2
    )

    {:ok, _} = Sharing.set(:friction_reports, true, :system)

    test_pid = self()
    counter = :counters.new(1, [])

    Req.Test.stub(@broker, fn conn ->
      {:ok, raw, conn} = Plug.Conn.read_body(conn)
      send(test_pid, {:broker, conn.method, raw})
      :counters.add(counter, 1, 1)

      Req.Test.json(Plug.Conn.put_status(conn, 201), %{
        "repository" => "GetBurrowing/core",
        "issue_number" => 2000 + :counters.get(counter, 1)
      })
    end)

    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "friction-#{System.unique_integer([:positive])}",
        name: "Friction agent",
        status: "active"
      })
      |> Repo.insert!()

    %{agent: agent, ctx: %{agent: agent}}
  end

  defp posts do
    receive do
      {:broker, "POST", raw} -> [Jason.decode!(raw) | posts()]
    after
      0 -> []
    end
  end

  defp fail(ctx, tool \\ "task_get", error \\ %{code: :not_found}, opts \\ []) do
    {:ok, outcome} = Friction.record_tool_failure(tool, error, ctx, opts)
    outcome
  end

  defp event_count, do: Repo.aggregate(FrictionEvent, :count)

  describe "threshold and dedupe" do
    test "3 identical failures file exactly one report; the 4th and 5th dedupe", %{ctx: ctx} do
      assert fail(ctx) == :below_threshold
      assert fail(ctx) == :below_threshold
      assert posts() == []

      assert fail(ctx) == :filed
      assert [body] = posts()
      assert inspect(body) =~ "task_get"
      assert inspect(body) =~ "not_found"

      assert fail(ctx) == :deduped
      assert fail(ctx) == :deduped
      assert posts() == []

      assert %{filed: 1, deduped: 2, rate_limited: 0, refused: 0} = Friction.counts()
    end

    test "a different error code on the same tool is a different fingerprint", %{ctx: ctx} do
      for _ <- 1..2, do: fail(ctx)
      assert fail(ctx, "task_get", %{code: :forbidden}) == :below_threshold
      assert posts() == []
    end

    test "free-text errors are reduced to a bounded code, never their text", %{ctx: ctx} do
      for _ <- 1..3, do: fail(ctx, "task_get", "secret text a@example.com")
      assert [body] = posts()
      refute inspect(body) =~ "secret text"
      refute inspect(body) =~ "example.com"
      assert Friction.error_code(%{code: "Has Spaces and more"}) == "error"
      assert Friction.error_code(:not_found) == "not_found"
    end
  end

  describe "the window" do
    test "occurrences older than window_days do not count; one just inside does", %{ctx: ctx} do
      now = DateTime.utc_now()
      at_edge = DateTime.add(now, -7 * 86_400, :second)
      inside = DateTime.add(at_edge, 1, :second)

      fail_at = fn at -> fail(ctx, "space_get_context", %{code: :timeout}, now: at) end

      assert fail_at.(at_edge) == :below_threshold
      assert fail_at.(inside) == :below_threshold
      # Seen from `now`, the one at exactly the window's start is outside it:
      # two in the window, not three.
      assert fail_at.(now) == :below_threshold
      assert posts() == []

      assert fail_at.(now) == :filed
      assert [_] = posts()
    end
  end

  describe "the per-install weekly cap" do
    test "a third new problem in a week is held back; an already-filed one still dedupes",
         %{ctx: ctx} do
      for tool <- ~w(tool_a tool_b), _ <- 1..2, do: fail(ctx, tool)
      assert fail(ctx, "tool_a") == :filed
      assert fail(ctx, "tool_b") == :filed
      assert length(posts()) == 2

      for _ <- 1..2, do: fail(ctx, "tool_c")
      assert fail(ctx, "tool_c") == :rate_limited
      assert fail(ctx, "tool_a") == :deduped
      assert posts() == []

      assert %{filed: 2, deduped: 1, rate_limited: 1} = Friction.counts()
    end
  end

  describe "the off switch" do
    test "the owner's switch off files and records nothing", %{ctx: ctx} do
      {:ok, _} = Sharing.set(:friction_reports, false, :system)

      for _ <- 1..5, do: assert(fail(ctx) == :disabled)
      assert posts() == []
      assert event_count() == 0
      assert Repo.aggregate(FrictionReport, :count) == 0
    end

    test "the feedback policy off files and records nothing", %{ctx: ctx} do
      Application.put_env(:platform, :feedback_policy, "disabled")

      for _ <- 1..5, do: assert(fail(ctx) == :disabled)
      assert posts() == []
      assert event_count() == 0
    end
  end

  describe "questions" do
    setup %{agent: agent} do
      {:ok, space} =
        Platform.Chat.create_space(%{
          name: "Questions",
          slug: "friction-q-#{System.unique_integer([:positive])}",
          kind: "channel",
          org_id: Platform.TenancyFixtures.acme_org_id()
        })

      {:ok, person} =
        Platform.Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: Ecto.UUID.generate(),
          display_name: "Person",
          joined_at: DateTime.utc_now()
        })

      {:ok, bot} =
        Platform.Chat.add_participant(space.id, %{
          participant_type: "agent",
          participant_id: agent.id,
          display_name: agent.name,
          joined_at: DateTime.utc_now()
        })

      %{person: person, bot: bot}
    end

    test "the same question three times, however punctuated, files one report without its text",
         %{agent: agent, person: person} do
      ask = fn text ->
        {:ok, outcome} =
          Friction.record_question(agent, %Message{content: text, participant_id: person.id})

        outcome
      end

      assert ask.("@[Friction agent] How do I invite my team?") == :below_threshold
      assert ask.("how do I invite my team??") == :below_threshold
      assert ask.("How do  I invite my TEAM ?") == :filed
      assert [body] = posts()
      refute inspect(body) =~ "invite"
      assert ask.("how do i invite my team?") == :deduped
    end

    test "statements, short texts and agent-authored questions are not counted",
         %{agent: agent, person: person, bot: bot} do
      assert {:ok, :ignored} =
               Friction.record_question(agent, %Message{
                 content: "thanks",
                 participant_id: person.id
               })

      assert {:ok, :ignored} =
               Friction.record_question(agent, %Message{
                 content: "why?",
                 participant_id: person.id
               })

      for _ <- 1..3 do
        assert {:ok, :ignored} =
                 Friction.record_question(agent, %Message{
                   content: "can you check the build?",
                   participant_id: bot.id
                 })
      end

      assert event_count() == 0
    end
  end

  describe "the dispatch hook" do
    test "a tool call failing through ToolArguments.dispatch/3 is an occurrence", %{ctx: ctx} do
      args = %{"task_id" => Ecto.UUID.generate()}

      for _ <- 1..3, do: assert({:error, _} = ToolArguments.dispatch("task_get", args, ctx))

      assert [_] = posts()

      assert [%{kind: "tool_failure", subject: "task_get:" <> _}] =
               Repo.all(
                 from(r in FrictionEvent,
                   distinct: true,
                   select: %{kind: r.kind, subject: r.subject}
                 )
               )
    end
  end

  describe "recovered failures" do
    # One refusal the agent recovers from, in the order the real path writes
    # it: the friction event during dispatch, the call's own ledger row after
    # it returns, then the agent's ok retry `ok_after` seconds later.
    defp refusal(ctx, agent, at, opts) do
      call_id = Platform.Types.UUIDv7.generate()
      task_id = Keyword.get(opts, :task_id)
      tool = Keyword.get(opts, :tool, "stage_list")
      sent = Keyword.get(opts, :sent, tool)

      outcome =
        fail(Map.put(ctx, :tool_call_id, call_id), tool, %{code: :no_current_plan}, now: at)

      ledger_row(call_id, agent.id, sent, "error", task_id, at)

      ledger_row(
        Platform.Types.UUIDv7.generate(),
        Keyword.get(opts, :ok_agent_id, agent.id),
        Keyword.get(opts, :ok_tool, sent),
        "ok",
        Keyword.get(opts, :ok_task_id, task_id),
        DateTime.add(at, Keyword.get(opts, :ok_after, 60), :second)
      )

      outcome
    end

    defp ledger_row(id, agent_id, tool, status, task_id, at) do
      Repo.insert!(%ToolCallRecord{
        id: id,
        runtime_id: "rt-friction",
        agent_id: agent_id,
        tool: tool,
        status: status,
        task_id: task_id,
        attribution: if(task_id, do: "explicit_arg", else: "unattributed"),
        inserted_at: at
      })
    end

    defp three_refusals(ctx, agent, opts) do
      base = DateTime.add(DateTime.utc_now(), -3600, :second)
      for i <- 0..2, do: refusal(ctx, agent, DateTime.add(base, i * 1200, :second), opts)
    end

    test "three refusals each followed by an ok retry file nothing",
         %{ctx: ctx, agent: agent} do
      task_id = Ecto.UUID.generate()

      assert three_refusals(ctx, agent, task_id: task_id) ==
               [:below_threshold, :below_threshold, :below_threshold]

      assert posts() == []
      assert Repo.aggregate(FrictionReport, :count) == 0
      # Every event keeps only its call's ledger id.
      assert Repo.all(from(e in FrictionEvent, where: is_nil(e.tool_call_id))) == []
    end

    test "a nil task is recovered by a nil-task retry", %{ctx: ctx, agent: agent} do
      assert three_refusals(ctx, agent, []) == List.duplicate(:below_threshold, 3)
      assert posts() == []
    end

    test "an ok retry on a different task does not recover", %{ctx: ctx, agent: agent} do
      assert [_, _, :filed] =
               three_refusals(ctx, agent,
                 task_id: Ecto.UUID.generate(),
                 ok_task_id: Ecto.UUID.generate()
               )

      assert [_] = posts()
    end

    test "an ok call by a different agent does not recover", %{ctx: ctx, agent: agent} do
      assert [_, _, :filed] =
               three_refusals(ctx, agent, ok_agent_id: Ecto.UUID.generate())

      assert [_] = posts()
    end

    test "an ok retry after recovery_minutes does not recover", %{ctx: ctx, agent: agent} do
      assert [_, _, :filed] = three_refusals(ctx, agent, ok_after: 10 * 60 + 1)
      assert [_] = posts()
    end

    test "an ok retry under the tool's alias name recovers", %{ctx: ctx, agent: agent} do
      assert three_refusals(ctx, agent,
               tool: "burrow_run",
               sent: "suite_run",
               ok_tool: "burrow_run"
             ) ==
               List.duplicate(:below_threshold, 3)

      assert posts() == []
    end

    test "the dispatch hook stores the call's tool_call_id", %{ctx: ctx} do
      call_id = Platform.Types.UUIDv7.generate()
      args = %{"task_id" => Ecto.UUID.generate()}

      assert {:error, _} =
               ToolArguments.dispatch("task_get", args, Map.put(ctx, :tool_call_id, call_id))

      assert [%FrictionEvent{tool_call_id: ^call_id}] = Repo.all(FrictionEvent)
    end
  end
end
