defmodule PlatformWeb.AdminAgentUsageTest do
  @moduledoc """
  The Agent usage panel in install admin (task 01a22e24 stage 4; canvas
  01a22e21 rev 11 "INSTALL ADMIN › Agent usage", ruling of 30 Nov 21:33Z:
  root-org admins raise the LIMIT up to the owner's CEILING).

  Mutants this names:

    * render a cached usage figure on fetch failure -> "usage unavailable
      shows no figure" goes red;
    * the postpaid fetch-failure line for every mode -> "prepaid: the
      balance line, Retry, no figure" goes red (task 01a22918 stage 5);
    * the quiet lines back on `text-subtle` -> "the quiet lines use the
      secondary slot" goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  import Platform.AgentUsageFixtures,
    only: [link!: 2, unlink!: 0, fp: 1, user!: 1, metered_agent!: 2]

  alias Platform.Hosting.{AgentGuard, AgentUsage}
  alias Platform.Repo

  @postpaid %{
    "mode" => "postpaid",
    "used_pct" => 24,
    "spent_millicredits" => 12_400,
    "monthly_limit_millicredits" => 50_000,
    "ceiling_millicredits" => 100_000,
    "period_start" => "2026-11-01"
  }

  @usage %{
    "by_agent" => [
      %{"agent_ref" => nil, "millicredits" => 1, "calls" => 1}
    ]
  }

  defp authed(user), do: build_conn() |> init_test_session(current_user_id: user.id)

  # The gateway: GETs answer `balance` / `usage`; PUT /limit records its body.
  defp gateway!(state, balance, usage \\ @usage) do
    test_pid = self()

    Req.Test.stub(AgentUsage, fn conn ->
      case {conn.method, conn.request_path} do
        {"GET", "/api/gateway/v1/balance"} ->
          Req.Test.json(conn, balance)

        {"GET", "/api/gateway/v1/usage"} ->
          Req.Test.json(conn, usage)

        {"GET", "/api/gateway/v1/models"} ->
          Req.Test.json(conn, Platform.AgentUsageFixtures.models_body())

        {"PUT", "/api/gateway/v1/limit"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          send(
            test_pid,
            {:put_limit, Jason.decode!(body), Platform.AgentUsageFixtures.auth_fp(conn)}
          )

          Req.Test.json(conn, %{"ok" => true})
      end
    end)

    state
  end

  setup do
    admin = Platform.TenancyFixtures.root_admin!()
    %{admin: admin}
  end

  test "no panel while metered usage is off", %{admin: admin} do
    unlink!()
    {:ok, view, html} = live(authed(admin), "/admin")
    refute has_element?(view, "[data-role=agent-usage-panel]")
    refute html =~ "Agent usage"
  end

  # Mutant: one text in both modes -> red.
  test "the usage card says what the usage page counts", %{admin: admin} do
    card = fn ->
      {:ok, view, _html} = live(authed(admin), "/admin")
      view |> element("[data-admin-card=usage]") |> render()
    end

    unlink!()
    assert card.() =~ "Usage / Cost Metering"
    assert card.() =~ "Per-task and per-agent usage events, latency, and cost rollups."

    gateway!(link!(%{}, @postpaid), @postpaid)
    assert card.() =~ ">Usage</h3>"
    assert card.() =~ "Credits used this month, by agent."
    refute card.() =~ ~r/cost/i
  end

  test "postpaid: the spend figure, the limit, Raise limit, the by-agent list", %{admin: admin} do
    state = link!(%{}, @postpaid)
    owner = user!("owner")
    {ada, _} = metered_agent!(owner, "Ada")

    gateway!(state, @postpaid, %{
      "by_agent" => [%{"agent_ref" => ada.id, "millicredits" => 12_400, "calls" => 31}]
    })

    {:ok, view, _html} = live(authed(admin), "/admin")
    panel = view |> element("[data-role=agent-usage-panel]") |> render()

    assert panel =~ "Agent usage"
    assert panel =~ "12.40 credits"
    assert panel =~ "used this month, of your 50 credits monthly limit"
    assert panel =~ "Resets on 1 December"
    assert panel =~ "When usage stops, these stop: Agents and transcription"
    assert has_element?(view, "[data-role=agent-usage-raise-limit]", "Raise limit")
    refute panel =~ "ceiling set by the install"
    assert view |> element("[data-role=agent-usage-by-agent]") |> render() =~ "Ada"
    assert view |> element("[data-role=agent-usage-by-agent]") |> render() =~ "31 calls"
  end

  test "Raise limit sets the limit up to the ceiling, with the held token", %{admin: admin} do
    state = link!(%{}, @postpaid)
    gateway!(state, @postpaid)
    {:ok, view, _html} = live(authed(admin), "/admin")

    view |> element("[data-role=agent-usage-raise-limit]") |> render_click()
    form = view |> element("#agent-usage-limit-form") |> render()
    refute form =~ "$"
    assert form =~ ~r/<input[^>]*name="limit"[^>]*>\s*<span[^>]*>credits<\/span>/

    assert render(view) =~
             "You can set up to 100 credits, the ceiling set by the install&#39;s owner."

    # Above the ceiling: refused here, no request.
    view |> form("#agent-usage-limit-form", %{limit: "150"}) |> render_submit()
    assert has_element?(view, "[data-role=agent-usage-limit-error]", "above the ceiling")
    refute_received {:put_limit, _, _}

    view |> form("#agent-usage-limit-form", %{limit: "80"}) |> render_submit()
    assert_received {:put_limit, %{"monthly_limit_millicredits" => 80_000}, auth}
    assert auth == fp(state.token)

    assert [event] =
             Repo.all(
               from(e in Platform.Audit.Event, where: e.event_type == "agent_usage.limit_changed")
             )

    assert event.actor_id == admin.id
    assert event.metadata["to_millicredits"] == 80_000
  end

  test "a non-admin cannot set the limit" do
    state = link!(%{}, @postpaid)
    gateway!(state, @postpaid)
    assert AgentUsage.set_limit(user!("member"), 60_000) == {:error, :forbidden}
    refute_received {:put_limit, _, _}
  end

  test "at the ceiling: the ceiling line, no Raise limit", %{admin: admin} do
    balance = %{@postpaid | "ceiling_millicredits" => 50_000}
    state = link!(%{}, balance)
    gateway!(state, balance)
    {:ok, view, _html} = live(authed(admin), "/admin")

    refute has_element?(view, "[data-role=agent-usage-raise-limit]")

    assert view |> element("[data-role=agent-usage-ceiling-line]") |> render() =~
             "Your limit is at the ceiling of 50 credits set by the install&#39;s owner. Ask the owner to raise it on the install-status page"
  end

  test "90%: the warning strap; 100%: the stopped line", %{admin: admin} do
    balance = %{@postpaid | "used_pct" => 92, "spent_millicredits" => 46_000}
    state = link!(%{}, balance)
    gateway!(state, balance)
    {:ok, view, _html} = live(authed(admin), "/admin")

    assert view |> element("[data-role=agent-usage-strap]") |> render() =~
             "This install has used 90% of its monthly limit of 50 credits. Agents stop at 50 credits."

    balance = %{@postpaid | "used_pct" => 100, "spent_millicredits" => 50_000}
    gateway!(state, balance)
    {:ok, view, _html} = live(authed(admin), "/admin")
    refute has_element?(view, "[data-role=agent-usage-strap]")

    assert view |> element("[data-role=agent-usage-stopped]") |> render() =~
             "Monthly limit reached. Agents are stopped until 1 December, or until you raise the limit."
  end

  test "usage unavailable shows no figure", %{admin: admin} do
    state = link!(%{billing_mode: "postpaid"}, @postpaid)
    gateway!(state, @postpaid)
    {:ok, view, _html} = live(authed(admin), "/admin")
    assert view |> element("[data-role=agent-usage-panel]") |> render() =~ "12.40 credits"

    Req.Test.stub(AgentUsage, fn conn -> Plug.Conn.send_resp(conn, 503, "{}") end)
    {:ok, view, _html} = live(authed(admin), "/admin")
    panel = view |> element("[data-role=agent-usage-panel]") |> render()

    assert panel =~ "This month&#39;s usage can&#39;t be loaded right now."
    refute panel =~ ~r/\d credits?/
    refute panel =~ "used this month"
    assert has_element?(view, "[data-role=agent-usage-unavailable] button", "Retry")
  end

  test "a paused agent is listed with Resume, which clears the pause", %{admin: admin} do
    state = link!(%{}, @postpaid)
    gateway!(state, @postpaid)
    {ada, _} = metered_agent!(user!("owner"), "Ada")
    {:ok, _} = AgentGuard.trip(ada, "spend")

    {:ok, view, _html} = live(authed(admin), "/admin")

    assert view |> element("[data-role=agent-usage-paused]") |> render() =~
             "Ada is paused: it used more than 5 credits in 10 minutes."

    view |> element("[data-role=agent-usage-paused] button", "Resume") |> render_click()
    refute AgentGuard.paused?(Repo.reload!(ada))
    refute has_element?(view, "[data-role=agent-usage-paused]")
  end

  # Mutant: always the credits sentence -> this goes red.
  test "a pause for too many requests says so and names no credits", %{admin: admin} do
    state = link!(%{}, @postpaid)
    gateway!(state, @postpaid)
    {ada, _} = metered_agent!(user!("owner"), "Ada")
    {:ok, _} = AgentGuard.trip(ada, "requests")

    {:ok, view, _html} = live(authed(admin), "/admin")
    paused = view |> element("[data-role=agent-usage-paused]") |> render()
    max = AgentGuard.config()[:max_requests_per_min]

    assert paused =~
             "Ada is paused: it made more than #{max} requests to its model in one minute."

    refute paused =~ "credits"
    assert paused =~ "Resume"
  end

  describe "stage 5: the figure is spent_millicredits" do
    test "ledger spend 4770 of 50000 shows 4.77 credits", %{admin: admin} do
      balance = %{@postpaid | "spent_millicredits" => 4_770, "used_pct" => 9}
      state = link!(%{}, balance)
      gateway!(state, balance)
      {:ok, view, _html} = live(authed(admin), "/admin")
      panel = view |> element("[data-role=agent-usage-panel]") |> render()

      assert panel =~ "4.77 credits"
      refute panel =~ "4.50"
    end

    test "no spent_millicredits: no figure, the unavailable line", %{admin: admin} do
      balance = Map.delete(@postpaid, "spent_millicredits")
      state = link!(%{}, balance)
      gateway!(state, balance)
      {:ok, view, _html} = live(authed(admin), "/admin")
      panel = view |> element("[data-role=agent-usage-panel]") |> render()

      assert panel =~ "This month&#39;s usage can&#39;t be loaded right now."
      refute panel =~ "used this month"
      refute panel =~ "12.40"
    end
  end

  describe "task 01a22918 stage 4: transcription refusals, suspension, credits off" do
    test "credits off on a hosted install: the device-only lines, no figure", %{admin: admin} do
      Application.put_env(:platform, :agent_credits_contact, "help@example.test")
      on_exit(fn -> Application.delete_env(:platform, :agent_credits_contact) end)
      link!(%{agent_credits: false, token: nil}, @postpaid)

      {:ok, view, _html} = live(authed(admin), "/admin")
      panel = view |> element("[data-role=agent-usage-panel]") |> render()

      assert panel =~ "Transcription runs on each person&#39;s device."

      assert panel =~
               "Burrow credits turn on server transcription. To turn them on, contact help@example.test."

      refute panel =~ ~r/\d credits?/
      refute panel =~ "own key"
      refute_received {:gateway_get, _, _}
    end

    test "credits off with no contact configured drops the contact sentence", %{admin: admin} do
      Application.delete_env(:platform, :agent_credits_contact)
      link!(%{agent_credits: false, token: nil}, @postpaid)
      {:ok, view, _html} = live(authed(admin), "/admin")
      panel = view |> element("[data-role=agent-usage-panel]") |> render()
      assert panel =~ "Burrow credits turn on server transcription."
      refute panel =~ "contact"
    end

    test "a self-hosted install shows no credits-off lines", %{admin: admin} do
      unlink!()
      {:ok, _view, html} = live(authed(admin), "/admin")
      refute html =~ "Transcription runs on each person"
      refute html =~ "Burrow credits turn on server transcription"
    end

    test "suspended: the figure stays, the invoice line, no Raise limit", %{admin: admin} do
      Application.put_env(:platform, :agent_credits_contact, "help@example.test")
      on_exit(fn -> Application.delete_env(:platform, :agent_credits_contact) end)
      state = link!(%{ai_usage_suspended: true}, @postpaid)
      gateway!(state, @postpaid)
      {:ok, view, _html} = live(authed(admin), "/admin")

      panel = view |> element("[data-role=agent-usage-panel]") |> render()
      assert panel =~ "12.40 credits"

      assert view |> element("[data-role=agent-usage-stopped]") |> render() =~
               "Agent usage is off for this install because an invoice is unpaid. " <>
                 "Agents and transcription are stopped."

      assert view |> element("[data-role=agent-usage-stop-contact]") |> render() =~
               "To pay the invoice, contact"

      refute has_element?(view, "[data-role=agent-usage-raise-limit]")
      refute has_element?(view, "[data-role=agent-usage-contact]")
    end

    test "a standing out_of_credits refusal reads as out of Burrow credits", %{admin: admin} do
      Application.delete_env(:platform, :agent_credits_contact)

      state =
        link!(
          %{refusal: %{code: :out_of_credits, action: "buy_agent_credits", notice: nil}},
          @postpaid
        )

      gateway!(state, @postpaid)
      {:ok, view, _html} = live(authed(admin), "/admin")

      assert view |> element("[data-role=agent-usage-stopped]") |> render() =~
               "Out of Burrow credits. Agents and transcription are stopped until credits are added."

      assert has_element?(view, "[data-role=agent-usage-contact]")

      assert view |> element("[data-role=agent-usage-contact]") |> render() =~
               "The install&#39;s owner adds credits on the install-status page; the link is " <>
                 "in the email they got when the install was set up."

      refute view |> element("[data-role=agent-usage-contact]") |> render() =~ "Questions:"
    end

    test "out of credits with a contact configured adds the Questions sentence",
         %{admin: admin} do
      Application.put_env(:platform, :agent_credits_contact, "help@example.test")
      on_exit(fn -> Application.delete_env(:platform, :agent_credits_contact) end)

      state =
        link!(
          %{refusal: %{code: :out_of_credits, action: "buy_agent_credits", notice: nil}},
          @postpaid
        )

      gateway!(state, @postpaid)
      {:ok, view, _html} = live(authed(admin), "/admin")
      contact = view |> element("[data-role=agent-usage-contact]") |> render()
      assert contact =~ "adds credits on the install-status page"
      assert contact =~ "Questions: help@example.test."
      refute contact =~ "To add credits, contact"
    end

    test "the dictation cap: the proposed line, owner-raised", %{admin: admin} do
      refusal = %{
        code: :monthly_cap_reached,
        limit: "dictation",
        raised_by: "owner",
        cap_millicredits: 20_000
      }

      state = link!(%{refusal: refusal}, @postpaid)
      gateway!(state, @postpaid)
      {:ok, view, _html} = live(authed(admin), "/admin")

      assert view |> element("[data-role=agent-usage-stopped]") |> render() =~
               "Monthly transcription limit of 20 credits reached. Transcription is stopped until 1 December. " <>
                 "Ask the install&#39;s owner to raise it on the install-status page"

      # One action per stop: the agent limit's Raise limit does not help here.
      refute has_element?(view, "[data-role=agent-usage-raise-limit]")
    end

    test "at the ceiling the stop line never offers to raise the limit", %{admin: admin} do
      balance = %{
        @postpaid
        | "used_pct" => 100,
          "spent_millicredits" => 50_000,
          "ceiling_millicredits" => 50_000
      }

      state = link!(%{}, balance)
      gateway!(state, balance)
      {:ok, view, _html} = live(authed(admin), "/admin")
      line = view |> element("[data-role=agent-usage-stopped]") |> render()

      assert line =~
               "Monthly limit reached. Agents are stopped until 1 December. " <>
                 "Ask the install&#39;s owner to raise the ceiling."

      refute line =~ "or until you raise the limit"
    end

    test "Raise limit is not the orange primary button", %{admin: admin} do
      state = link!(%{}, @postpaid)
      gateway!(state, @postpaid)
      {:ok, view, _html} = live(authed(admin), "/admin")
      button = view |> element("[data-role=agent-usage-raise-limit]") |> render()
      refute button =~ "btn-primary"
    end
  end

  describe "task 01a22918 stage 5: the fetch-failure line by billing mode, the quiet slot" do
    @prepaid %{"mode" => "prepaid", "balance_millicredits" => 18_200}

    defp unavailable_panel(admin, overrides, balance) do
      state = link!(overrides, balance)
      gateway!(state, balance)
      Req.Test.stub(AgentUsage, fn conn -> Plug.Conn.send_resp(conn, 503, "{}") end)
      {:ok, view, _html} = live(authed(admin), "/admin")
      {view, view |> element("[data-role=agent-usage-panel]") |> render()}
    end

    test "prepaid: the balance line, Retry, no figure", %{admin: admin} do
      {view, panel} = unavailable_panel(admin, %{billing_mode: "prepaid"}, @prepaid)

      assert view |> element("[data-role=agent-usage-unavailable]") |> render() =~
               "Your balance can&#39;t be loaded right now."

      refute panel =~ "This month&#39;s usage"
      refute panel =~ ~r/\d credits?/
      refute has_element?(view, "[data-role=agent-usage-figure]")
      assert has_element?(view, "[data-role=agent-usage-unavailable] button", "Retry")
    end

    test "postpaid: this month's usage line, Retry, no figure", %{admin: admin} do
      {view, panel} = unavailable_panel(admin, %{billing_mode: "postpaid"}, @postpaid)

      assert view |> element("[data-role=agent-usage-unavailable]") |> render() =~
               "This month&#39;s usage can&#39;t be loaded right now."

      refute panel =~ "Your balance"
      refute panel =~ ~r/\d credits?/
      refute has_element?(view, "[data-role=agent-usage-figure]")
      assert has_element?(view, "[data-role=agent-usage-unavailable] button", "Retry")
    end

    test "an unknown billing mode reads as prepaid (the default every install starts in)",
         %{admin: admin} do
      {view, panel} = unavailable_panel(admin, %{billing_mode: nil}, @prepaid)

      assert view |> element("[data-role=agent-usage-unavailable]") |> render() =~
               "Your balance can&#39;t be loaded right now."

      refute panel =~ ~r/\d credits?/
      assert AgentUsage.billing_mode() == :unknown
    end

    test "the quiet lines use the secondary slot", %{admin: admin} do
      state = link!(%{billing_mode: "prepaid"}, @prepaid)
      gateway!(state, @prepaid)
      {:ok, view, _html} = live(authed(admin), "/admin")

      figure = view |> element("[data-role=agent-usage-figure]") |> render()
      assert figure =~ ~r/18\.20 credits left/

      caption = view |> element("[data-role=agent-usage-quiet]") |> render()
      assert caption =~ ~r/Updated \d\d:\d\d/
      assert caption =~ "text-secondary"
      refute caption =~ "text-subtle"

      contact = view |> element("[data-role=agent-usage-contact]") |> render()
      assert contact =~ "text-secondary"
      refute contact =~ "text-subtle"

      state = link!(%{billing_mode: "postpaid"}, @postpaid)
      gateway!(state, @postpaid)
      {:ok, view, _html} = live(authed(admin), "/admin")

      quiet =
        view |> render() |> Floki.parse_document!() |> Floki.find("[data-role=agent-usage-quiet]")

      texts = Enum.map(quiet, &Floki.text/1)
      assert Enum.any?(texts, &(&1 =~ "used this month, of your 50 credits monthly limit"))
      assert Enum.any?(texts, &(&1 =~ "Resets on 1 December"))

      for node <- quiet do
        assert Floki.attribute(node, "class") |> hd() =~ "text-secondary"
      end
    end

    test "a standing invoice stop's contact line uses the secondary slot", %{admin: admin} do
      Application.put_env(:platform, :agent_credits_contact, "help@example.test")
      on_exit(fn -> Application.delete_env(:platform, :agent_credits_contact) end)
      state = link!(%{ai_usage_suspended: true, billing_mode: "postpaid"}, @postpaid)
      gateway!(state, @postpaid)
      {:ok, view, _html} = live(authed(admin), "/admin")
      line = view |> element("[data-role=agent-usage-stop-contact]") |> render()
      assert line =~ "text-secondary"
      refute line =~ "text-subtle"
    end
  end
end
