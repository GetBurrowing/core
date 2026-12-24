defmodule PlatformWeb.UsageLiveTest do
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Analytics
  alias Platform.Agents.Agent
  alias Platform.Repo

  defp authenticated_conn(conn) do
    user =
      Repo.insert!(%User{
        email: "usage_live_#{System.unique_integer([:positive])}@example.com",
        name: "Usage Live User",
        oidc_sub: "oidc-usage-live-#{System.unique_integer([:positive])}"
      })

    init_test_session(conn, current_user_id: user.id)
  end

  defp create_agent(attrs) do
    default = %{
      slug: "usage-agent-#{System.unique_integer([:positive, :monotonic])}",
      name: "Usage Agent",
      status: "active",
      max_concurrent: 1,
      sandbox_mode: "off",
      model_config: %{"primary" => "anthropic/claude-sonnet-4-6", "fallbacks" => []}
    }

    {:ok, agent} =
      default
      |> Map.merge(attrs)
      |> then(&Agent.changeset(%Agent{}, &1))
      |> Repo.insert()

    agent
  end

  defp create_usage_event(overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          model: "anthropic/claude-sonnet-4-6",
          provider: "anthropic",
          session_key: "sess-#{System.unique_integer([:positive])}",
          input_tokens: 10,
          output_tokens: 800,
          cache_read_tokens: 50_000,
          cache_write_tokens: 200,
          cost_usd: 0.023,
          latency_ms: 3200,
          tool_calls: ["read", "exec"]
        },
        overrides
      )

    {:ok, event} = Analytics.record_usage_event(attrs)
    event
  end

  test "GET /control/usage redirects unauthenticated users to login", %{conn: conn} do
    conn = get(conn, ~p"/control/usage")
    assert redirected_to(conn) == "/auth/login"
  end

  test "GET /control/usage renders the usage dashboard", %{conn: conn} do
    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/control/usage")

    assert html =~ "Usage Analytics"
    assert html =~ "Requests"
    assert html =~ "Tokens"
    assert html =~ "Cost"
    assert html =~ "Avg Latency"
  end

  test "renders summary cards with event data", %{conn: conn} do
    create_usage_event()

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/control/usage")

    # Should show at least 1 request
    assert html =~ "1"
    # Should show "input" label in the breakdown
    assert html =~ "input"
    # Should show "output" label in the breakdown
    assert html =~ "output"
  end

  test "summary card shows total input tokens including cache", %{conn: conn} do
    # input=10, cache_read=50000, cache_write=200 → total prompt = 50210 → "50.2K"
    create_usage_event(%{
      input_tokens: 10,
      cache_read_tokens: 50_000,
      cache_write_tokens: 200,
      output_tokens: 500
    })

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/control/usage")

    # Total prompt tokens should be 50210 → displayed as "50.2K"
    assert html =~ "50.2K"
    # Should NOT display just "10" as the input (the old uncached-only value)
    # The "10" token count should appear only in the "fresh" breakdown, not as a standalone input number
    assert html =~ "fresh"
  end

  test "event log shows total input per row", %{conn: conn} do
    # Total input per row: 10 + 50000 + 200 = 50210
    create_usage_event(%{
      input_tokens: 10,
      cache_read_tokens: 50_000,
      cache_write_tokens: 200,
      output_tokens: 500
    })

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/control/usage")

    # The table should show "Total In" header
    assert html =~ "Total In"
    # The row should contain the total input value (50210 → "50.2K")
    assert html =~ "50.2K"
    # Should also show "Total" column
    assert html =~ ">Total<"
  end

  test "cache efficiency stats shown when cache data exists", %{conn: conn} do
    create_usage_event(%{
      input_tokens: 10,
      cache_read_tokens: 50_000,
      cache_write_tokens: 200,
      output_tokens: 500
    })

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/control/usage")

    # Should show cache hit rate and "cached" text
    assert html =~ "cached"
    assert html =~ "%"
    # Cache R/W column in the event table
    assert html =~ "Cache R/W"
  end

  test "cache stats hidden when no cache data", %{conn: conn} do
    create_usage_event(%{
      input_tokens: 1500,
      cache_read_tokens: 0,
      cache_write_tokens: 0,
      output_tokens: 800
    })

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/control/usage")

    # Should NOT show the cache efficiency line when no cache data
    refute html =~ "cached ("
    refute html =~ "% cached"
  end

  test "renders event log table with events", %{conn: conn} do
    agent = create_agent(%{name: "TestBot"})
    create_usage_event(%{agent_id: agent.id, model: "anthropic/claude-sonnet-4-6"})

    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/control/usage")

    assert html =~ "anthropic/claude-sonnet-4-6"
    assert html =~ "TestBot"
  end

  test "shows empty state when no events", %{conn: conn} do
    conn = authenticated_conn(conn)
    {:ok, _view, html} = live(conn, ~p"/control/usage")

    assert html =~ "No usage events recorded yet"
  end

  test "agent filter updates the dashboard", %{conn: conn} do
    agent_a = create_agent(%{name: "Agent A"})
    agent_b = create_agent(%{name: "Agent B"})
    create_usage_event(%{agent_id: agent_a.id, model: "model-a"})
    create_usage_event(%{agent_id: agent_b.id, model: "model-b"})

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/control/usage")

    html =
      view
      |> element("form")
      |> render_change(%{"agent_id" => agent_a.id, "date_range" => "14"})

    assert html =~ "model-a"
    refute html =~ "model-b"
  end

  test "date range filter updates the dashboard", %{conn: conn} do
    create_usage_event()

    conn = authenticated_conn(conn)
    {:ok, view, _html} = live(conn, ~p"/control/usage")

    html =
      view
      |> element("form")
      |> render_change(%{"agent_id" => "", "date_range" => "7"})

    assert html =~ "Usage Analytics"
    assert html =~ "7 days"
  end

  # ── On Burrow credits (task 01a29583 stage 2) ─────────────────────
  #
  # Mutants these name:
  #   * the Cost tile in both modes -> T2;
  #   * the summary computed anyway -> T3;
  #   * one row per unknown ref -> T4;
  #   * Total always shown -> T5;
  #   * no role check -> T6;
  #   * api_key on a failed read -> T7;
  #   * the read in the page's own process -> L2;
  #   * the first render asks too -> L1;
  #   * one call after the other -> L1;
  #   * Retry while loading asks again -> L3;
  #   * a face without a slot -> the colour case.
  describe "on Burrow credits" do
    import Platform.AgentUsageFixtures, only: [link!: 0, link!: 1]

    alias Platform.Hosting.AgentUsage

    @prepaid %{"mode" => "prepaid", "balance_millicredits" => 38_600}
    @postpaid %{
      "mode" => "postpaid",
      "spent_millicredits" => 12_400,
      "monthly_limit_millicredits" => 50_000
    }
    @only "This page shows Burrow credits only."

    defp admin_conn do
      admin = Platform.TenancyFixtures.root_admin!()
      init_test_session(build_conn(), current_user_id: admin.id)
    end

    defp usage(by_agent, transcription, messages) do
      %{
        "by_agent" => by_agent,
        "by_kind" => %{"transcription" => transcription, "messages" => messages}
      }
    end

    defp used(ref, millicredits, calls),
      do: %{"agent_ref" => ref, "millicredits" => millicredits, "calls" => calls}

    defp gateway!(balance, usage) do
      Req.Test.stub(AgentUsage, fn conn ->
        case conn.request_path do
          "/api/gateway/v1/balance" -> Req.Test.json(conn, balance)
          "/api/gateway/v1/usage" -> Req.Test.json(conn, usage)
        end
      end)
    end

    # Two agents, two refs of no agent here, and transcription: 20 credits.
    defp a_month! do
      ada = create_agent(%{name: "Agent A"})
      bo = create_agent(%{name: "Agent B"})

      usage(
        [
          used(bo.id, 1_250, 3),
          used(ada.id, 12_400, 31),
          used(Ecto.UUID.generate(), 700, 2),
          used("old-label", 650, 4)
        ],
        5_000,
        15_000
      )
    end

    defp rows(html) do
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#credits-used tr")
      |> Enum.map(fn tr ->
        tr |> LazyHTML.query("th, td") |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      end)
    end

    # The page once its figures are there, and all of its HTML.
    defp loaded(conn) do
      {:ok, view, _html} = live(conn, ~p"/control/usage")
      {view, render_async(view, 5_000)}
    end

    # The page alone; the shell around it is not this page's.
    defp page(view), do: view |> element("#credits-usage") |> render()

    # Every query the process makes on the events table, while `fun` runs.
    defp analytics_queries(fun) do
      test_pid = self()
      id = "usage-live-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        id,
        [:platform, :repo, :query],
        fn _event, _measure, meta, _config ->
          if meta.query =~ "agent_usage_events", do: send(test_pid, {id, meta.query})
        end,
        nil
      )

      fun.()
      :telemetry.detach(id)
      drain(id, [])
    end

    defp drain(id, acc) do
      receive do
        {^id, query} -> drain(id, [query | acc])
      after
        0 -> acc
      end
    end

    test "T2: credits mode has no dollar sign and no Cost; api_key mode shows both" do
      # A model without a list price keeps the cost it is given.
      create_usage_event(%{model: "test-model", cost_usd: 0.25})

      {:ok, _view, html} = live(admin_conn(), ~p"/control/usage")
      assert html =~ ">Cost<"
      assert html =~ "$0.2500"

      link!()
      gateway!(@prepaid, a_month!())
      {view, html} = loaded(admin_conn())
      refute html =~ "Cost"
      refute html =~ "Usage Analytics"
      refute page(view) =~ "$"
    end

    test "T3: credits mode asks Analytics nothing" do
      create_usage_event()
      open = fn -> loaded(admin_conn()) end

      # The control: the same probe sees the dollar page's queries.
      assert analytics_queries(open) != []

      link!()
      gateway!(@prepaid, a_month!())
      assert analytics_queries(open) == []
    end

    test "T4: rows, transcription and removed agents add up to Total" do
      link!()
      gateway!(@prepaid, a_month!())
      {view, html} = loaded(admin_conn())

      assert rows(html) == [
               ["Used this month", "Credits", "Calls"],
               ["Agent A", "12.40", "31"],
               ["Agent B", "1.25", "3"],
               ["Meeting transcription", "5.00", ""],
               ["Removed agents", "1.35", "6"],
               ["Total", "20.00", ""]
             ]

      assert view |> element("[data-role=credits-figure]") |> render() =~ "38.60 credits left"
      assert has_element?(view, "#credits-updated[phx-hook=LocalTime]")
      assert has_element?(view, "#credits-used tbody tr:first-child .ba-por")
      assert page(view) =~ @only
      refute html =~ "old-label"
    end

    test "T4: tiny amounts add up to Total by their exact values" do
      [ada, bo] = for name <- ["Agent A", "Agent B"], do: create_agent(%{name: name})
      link!()

      gateway!(
        %{@prepaid | "balance_millicredits" => 4},
        usage([used(ada.id, 6, 1), used(bo.id, 5, 1)], 4, 11)
      )

      {view, html} = loaded(admin_conn())

      assert rows(html) == [
               ["Used this month", "Credits", "Calls"],
               ["Agent A", "under 0.01", "1"],
               ["Agent B", "under 0.01", "1"],
               ["Meeting transcription", "under 0.01", ""],
               ["Total", "0.02", ""]
             ]

      assert view |> element("[data-role=credits-figure]") |> render() =~
               "under 0.01 credits left"
    end

    test "T5: Total is dropped when they don't" do
      link!()

      gateway!(@prepaid, %{
        a_month!()
        | "by_kind" => %{"transcription" => 5_000, "messages" => 15_001}
      })

      {view, html} = loaded(admin_conn())

      assert ["Agent A", "12.40", "31"] in rows(html)
      refute page(view) =~ "Total"
    end

    test "T5: use that names no agent is Total alone, only while there is no other row" do
      link!()
      gateway!(@prepaid, usage([], 0, 11_650))
      {view, html} = loaded(admin_conn())
      assert rows(html) == [["Used this month", "Credits", "Calls"], ["Total", "11.65", ""]]
      refute page(view) =~ "No credits used this month."

      # Transcription is a row, and the two don't add up.
      gateway!(@prepaid, usage([], 5_000, 11_650))
      {_view, html} = loaded(admin_conn())

      assert rows(html) == [
               ["Used this month", "Credits", "Calls"],
               ["Meeting transcription", "5.00", ""]
             ]
    end

    test "T6: a member sees no figure", %{conn: conn} do
      link!()
      gateway!(@prepaid, a_month!())
      {view, _html} = loaded(authenticated_conn(conn))

      assert page(view) =~ "Ask an admin about credits."
      assert page(view) =~ @only
      refute page(view) =~ ~r/\d+\.\d\d/
      refute has_element?(view, "[data-role=credits-figure]")
      refute has_element?(view, "#credits-used")
    end

    test "T7: a failed read shows no figure, never the dollar page; Retry reads again" do
      create_usage_event(%{cost_usd: 0.25})
      month = a_month!()

      no_token = fn -> link!(%{token: nil}) end
      down = fn -> Req.Test.stub(AgentUsage, &Plug.Conn.send_resp(&1, 503, "{}")) end
      no_balance = fn -> gateway!(%{"mode" => "prepaid"}, month) end
      no_kinds = fn -> gateway!(@prepaid, Map.delete(month, "by_kind")) end

      for break <- [no_token, down, no_balance, no_kinds] do
        link!(%{billing_mode: "prepaid"})
        break.()
        {view, html} = loaded(admin_conn())

        assert view |> element("[data-role=credits-unavailable]") |> render() =~
                 "Your balance can&#39;t be loaded right now."

        assert page(view) =~ @only
        refute has_element?(view, "[data-role=credits-figure]")
        refute has_element?(view, "#credits-used")
        refute html =~ "Usage Analytics"
        refute page(view) =~ "$"
      end

      {view, _html} = loaded(admin_conn())
      gateway!(@prepaid, month)
      view |> element("button", "Retry") |> render_click()
      render_async(view, 5_000)
      assert view |> element("[data-role=credits-figure]") |> render() =~ "38.60 credits left"
      refute has_element?(view, "[data-role=credits-unavailable]")
    end

    # A gateway that answers when told to: each request says it is there and
    # waits for `:answer`, or for `:time_out`, which is what the client's own
    # 5 seconds end in.
    defp held_gateway!(balance, usage) do
      test_pid = self()

      Req.Test.stub(AgentUsage, fn conn ->
        name = Path.basename(conn.request_path)
        send(test_pid, {:asked, name, self()})

        receive do
          :answer -> Req.Test.json(conn, if(name == "usage", do: usage, else: balance))
          :time_out -> Req.Test.transport_error(conn, :timeout)
        end
      end)
    end

    defp both_asked do
      assert_receive {:asked, one, first}, 2_000
      assert_receive {:asked, two, second}, 2_000
      assert Enum.sort([one, two]) == ["balance", "usage"]
      [first, second]
    end

    test "L1: the first render asks the gateway nothing; connecting asks once, both calls at a time" do
      link!()
      held_gateway!(@prepaid, a_month!())

      html = admin_conn() |> get(~p"/control/usage") |> html_response(200)
      assert html =~ "Loading credits…"
      refute_receive {:asked, _, _}, 100

      {:ok, view, _html} = live(admin_conn(), ~p"/control/usage")
      # Neither has been answered yet, so neither waits for the other.
      asked = both_asked()
      refute_receive {:asked, _, _}, 100
      Enum.each(asked, &send(&1, :answer))
      assert render_async(view, 2_000) =~ "38.60 credits left"
      refute_receive {:asked, _, _}, 100
    end

    test "L2: with a gateway that never answers the page works at once, and shows no figure" do
      link!(%{billing_mode: "prepaid"})
      held_gateway!(@prepaid, a_month!())
      {:ok, view, _html} = live(admin_conn(), ~p"/control/usage")
      asked = both_asked()

      # It answers while both calls hang, so it isn't the page that waits.
      assert has_element?(view, "#credits-usage[data-status=loading]", "Loading credits…")
      assert page(view) =~ @only
      refute page(view) =~ "No credits used this month."
      refute page(view) =~ "can&#39;t be loaded"
      refute has_element?(view, "[data-role=credits-figure]")
      refute has_element?(view, "#credits-used")

      Enum.each(asked, &send(&1, :time_out))
      render_async(view, 2_000)
      assert page(view) =~ "Your balance can&#39;t be loaded right now."
      refute page(view) =~ "Loading credits"
    end

    test "L3: Retry reacts at once and asks once, however often it is pressed" do
      link!()
      Req.Test.stub(AgentUsage, &Plug.Conn.send_resp(&1, 503, "{}"))
      {view, _html} = loaded(admin_conn())

      held_gateway!(@prepaid, a_month!())
      html = view |> element("button", "Retry") |> render_click()
      assert html =~ "Loading credits…"
      refute has_element?(view, "button", "Retry")
      for _ <- 1..3, do: render_click(view, "credits_retry", %{})

      asked = both_asked()
      refute_receive {:asked, _, _}, 100
      Enum.each(asked, &send(&1, :answer))
      assert render_async(view, 2_000) =~ "38.60 credits left"

      # With the figures there, a late press changes nothing.
      render_click(view, "credits_retry", %{})
      refute_receive {:asked, _, _}, 100
    end

    test "L4: closing the page while it loads ends both calls" do
      link!()
      held_gateway!(@prepaid, a_month!())
      {:ok, view, _html} = live(admin_conn(), ~p"/control/usage")
      refs = for pid <- both_asked(), do: Process.monitor(pid)

      # What LiveView stops with when the browser is gone.
      Process.flag(:trap_exit, true)
      GenServer.stop(view.pid, {:shutdown, :closed})
      for ref <- refs, do: assert_receive({:DOWN, ^ref, :process, _, _}, 2_000)
    end

    test "an agent without a colour has the first slot's face; a long name breaks; calls are grouped" do
      agent = create_agent(%{name: String.duplicate("w", 54)})
      assert agent.color == nil
      link!()
      gateway!(@prepaid, usage([used(agent.id, 1_234_567_890, 41_234)], 0, 1_234_567_890))
      {view, html} = loaded(admin_conn())

      assert has_element?(view, "#credits-used .ba-por[data-agent-slot=blue]")
      assert has_element?(view, "#credits-used th .wrap-anywhere", agent.name)
      assert [agent.name, "1,234,567.89", "41,234"] in rows(html)
    end

    test "nothing used: one line under the figure and no table" do
      link!()
      gateway!(%{@prepaid | "balance_millicredits" => 50_000}, usage([], 0, 0))
      {view, _html} = loaded(admin_conn())

      assert view |> element("[data-role=credits-figure]") |> render() =~ "50 credits left"
      assert page(view) =~ "No credits used this month."
      assert page(view) =~ @only
      refute has_element?(view, "#credits-used")
    end

    test "postpaid: the admin panel's figure and caption, not a balance" do
      link!()
      gateway!(@postpaid, a_month!())
      {view, _html} = loaded(admin_conn())

      figure = view |> element("[data-role=credits-figure]") |> render()
      assert figure =~ "12.40 credits"
      refute figure =~ "left"

      assert view |> element("[data-role=credits-caption]") |> render() =~
               "used this month, of your 50 credits monthly limit"
    end
  end

  # `test "sidebar shows Usage nav item"` was deleted in task 019e389b Stage 3
  # — the icon-rail redesign intentionally drops Usage from primary nav. The
  # surface is still reachable directly at /control/usage; nav-discoverability
  # is parked until a future stack revisits the long-tail nav set.
end
