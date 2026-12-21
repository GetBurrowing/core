defmodule PlatformWeb.ControlCenter.MeteredPickerLiveTest do
  @moduledoc """
  The New agent dialog's Model picker for metered agent usage (task
  01a22e24 stage 4; canvas 01a22e27 rev 9, billing copy 01a22e21 rev 11).

  The Burrow Cloud link is `Platform.Hosting.AgentUsage.GatewayStub`; the
  gateway's `/models` and `/balance` are `Req.Test` stubs
  (`Platform.AgentUsageFixtures.link!/2`). The agent host is this test
  process (`Reconciler.host_joined/2`).

  Mutants these name:

    * render the picker when `metered_available?` is false -> "self-host
      renders no trace of metered usage" goes red;
    * show the limit amount to a member -> "members never see an amount"
      goes red;
    * render a cached usage figure on fetch failure -> "usage unavailable
      shows no figure" goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AgentUsageFixtures, only: [link!: 0, link!: 2, unlink!: 0, models_body: 0]

  alias Platform.Accounts.User
  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.Agent
  alias Platform.Hosting.AgentUsage
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @postpaid %{
    "mode" => "postpaid",
    "used_pct" => 24,
    "spent_millicredits" => 12_400,
    "monthly_limit_millicredits" => 50_000,
    "ceiling_millicredits" => 100_000
  }

  defp user!(role) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "metered-lv-#{role}-#{n}@example.com",
        name: "Metered LV #{role} #{n}",
        oidc_sub: "oidc-metered-lv-#{role}-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: role
    })
    |> Repo.insert!()

    user
  end

  defp as(conn, user), do: init_test_session(conn, current_user_id: user.id)

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a22e24-s4")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    previous_provider = Application.get_env(:platform, :agent_usage_provider)
    Application.put_env(:platform, :agent_usage_provider, "Acme Hosting")

    on_exit(fn ->
      if previous_provider,
        do: Application.put_env(:platform, :agent_usage_provider, previous_provider),
        else: Application.delete_env(:platform, :agent_usage_provider)
    end)

    :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})
    %{admin: user!("admin"), member: user!("member")}
  end

  # Opens "Run on this server" and waits for the picker's async load.
  defp open_native(conn, user) do
    {:ok, view, _html} = live(as(conn, user), ~p"/control")
    view |> element("#add-agent-btn-sidebar") |> render_click()
    view |> element("#ba-advanced") |> render_click()
    view |> element("#choose-native") |> render_click()
    _ = render_async(view)
    view
  end

  defp form_html(view), do: view |> element("#native-agent-form") |> render()

  describe "self-host and usage off" do
    test "self-host renders no trace of metered usage", %{conn: conn, admin: admin} do
      unlink!()
      view = open_native(conn, admin)
      html = form_html(view)

      assert html =~ "Harness"
      assert has_element?(view, ~s{#native-agent-form input[value=claude_code]})
      refute html =~ "Model"
      refute html =~ "radiogroup"
      refute html =~ "short reply"
      refute html =~ "monthly limit"
      refute html =~ "$"
      refute has_element?(view, "[data-role=metered-picker]")
      refute render(view) =~ "New agent"
      refute_received {:gateway_get, _, _}
    end

    test "with agent credits off or usage suspended the form is today's", %{
      conn: conn,
      admin: admin
    } do
      for overrides <- [%{agent_credits: false}, %{ai_usage_suspended: true}] do
        link!(overrides, @postpaid)
        view = open_native(conn, admin)
        refute has_element?(view, "[data-role=metered-picker]")
        assert form_html(view) =~ "Harness"
      end
    end
  end

  describe "the picker" do
    test "lists the gateway's models with price hints, default selected", %{
      conn: conn,
      admin: admin
    } do
      link!(%{}, @postpaid)
      view = open_native(conn, admin)
      html = form_html(view)

      assert render(view) =~ "New agent"

      assert has_element?(
               view,
               ~s{fieldset[role=radiogroup][aria-labelledby=metered-model-label]}
             )

      refute html =~ "Harness"
      assert has_element?(view, ~s{input[name="native[model]"][value="fake-claude"][checked]})
      assert has_element?(view, ~s{input[name="native[model]"][value="fake-claude-big"]})
      assert html =~ "Fake Claude"
      assert html =~ "Everyday chat"
      # 1250 micros = $0.001; the accessible name carries the hint too.
      assert html =~ "about $0.001 a short reply"
      assert has_element?(view, ~s{input[aria-label="Fake Claude, about $0.001 a short reply"]})
      assert html =~ "Long conversations and tool use cost more per reply."
      assert html =~ "How prices work"
      assert html =~ "Input: $3.75"
      assert html =~ "Use your own model subscription instead"
      assert has_element?(view, "[data-role=create-agent]:not([aria-disabled])", "Create agent")
    end

    test "admins see the limit sentence with amounts and Raise limit below the ceiling",
         %{conn: conn, admin: admin} do
      link!(%{}, @postpaid)
      html = conn |> open_native(admin) |> form_html()

      assert html =~
               "$12.40 used this month. Agents stop at your $50 monthly limit. " <>
                 "Agents can stop before this limit if there isn&#39;t enough left to cover the next reply. " <>
                 "If a reply costs more than reserved, the full cost is charged and that model is paused."

      assert html =~ "Raise limit"
      refute html =~ "ceiling set by the install"
    end

    test "reservation wording preserves a non-default limit and configured currency", %{
      conn: conn,
      admin: admin
    } do
      previous = Application.fetch_env(:platform, :agent_usage_currency)
      Application.put_env(:platform, :agent_usage_currency, "€")

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:platform, :agent_usage_currency, value)
          :error -> Application.delete_env(:platform, :agent_usage_currency)
        end
      end)

      link!(%{}, %{@postpaid | "monthly_limit_millicredits" => 75_000})
      view = open_native(conn, admin)

      assert has_element?(
               view,
               "[data-role=limit-sentence]",
               "€12.40 used this month. Agents stop at your €75 monthly limit. " <>
                 "Agents can stop before this limit if there isn't enough left to cover the next reply. " <>
                 "If a reply costs more than reserved, the full cost is charged and that model is paused."
             )

      assert has_element?(view, "[data-role=limit-sentence] a", "Raise limit")
      refute form_html(view) =~ "$"
    end

    test "prepaid admin and member retain their credit balance boundaries", %{
      conn: conn,
      admin: admin,
      member: member
    } do
      link!(%{}, %{"mode" => "prepaid", "balance_millicredits" => 18_200})
      view = open_native(conn, admin)

      assert has_element?(
               view,
               "[data-role=limit-sentence]",
               "$18.20 in agent credits. Agents and transcription stop when they run out, " <>
                 "so you're never charged more than you've added."
             )

      refute form_html(view) =~ "Raise limit"
      refute form_html(view) =~ "more than reserved"

      member_view = open_native(build_conn(), member)

      assert has_element?(
               member_view,
               "[data-role=limit-sentence]",
               "Agents stop replying if this install runs out of agent credits."
             )

      member_line = member_view |> element("[data-role=limit-sentence]") |> render()
      refute member_line =~ ~r/[$€\d]/
      refute member_line =~ "more than reserved"
    end

    test "at the ceiling the ceiling line replaces Raise limit", %{conn: conn, admin: admin} do
      link!(%{}, Map.put(@postpaid, "ceiling_millicredits", 50_000))
      html = conn |> open_native(admin) |> form_html()

      refute html =~ "Raise limit"
      assert html =~ "Your limit is at the $50 ceiling set by the install&#39;s owner."
    end

    test "members never see an amount", %{conn: conn, member: member} do
      link!(%{}, @postpaid)
      view = open_native(conn, member)
      html = view |> element("[data-role=limit-sentence]") |> render()

      assert html =~ "Agents stop replying when this install reaches its monthly limit."
      refute html =~ "$"
      refute html =~ ~r/\d/
      refute form_html(view) =~ "Raise limit"
      refute form_html(view) =~ "$50"
    end

    test "usage unavailable shows no figure", %{conn: conn, admin: admin} do
      link!(%{}, @postpaid)

      # /models answers, /balance fails.
      Req.Test.stub(AgentUsage, fn conn ->
        case conn.request_path do
          "/api/gateway/v1/models" -> Req.Test.json(conn, models_body())
          _ -> Plug.Conn.send_resp(conn, 503, "{}")
        end
      end)

      AgentUsage.reset_cache()
      html = conn |> open_native(admin) |> form_html()

      assert html =~ "This month&#39;s usage is unavailable right now."
      refute html =~ "$12.40"
      refute html =~ "$50"
      refute html =~ "used this month"
      refute html =~ "more than reserved"
      refute html =~ "Raise limit"
    end

    test "limit reached: the stopped line, Create aria-disabled with it as the description",
         %{conn: conn, admin: admin, member: member} do
      link!(%{}, %{@postpaid | "used_pct" => 100, "spent_millicredits" => 50_000})
      view = open_native(conn, admin)

      assert has_element?(
               view,
               ~s{[data-role=create-agent][aria-disabled=true][aria-describedby=metered-blocked]}
             )

      assert view |> element("#metered-blocked") |> render() =~ "Monthly limit reached."

      view = open_native(build_conn(), member)
      blocked = view |> element("#metered-blocked") |> render()
      assert blocked =~ "New agents can&#39;t reply right now. Ask an admin."
      refute blocked =~ "$"
    end

    test "models failed: Couldn't load models with Retry; none: by role", %{
      conn: conn,
      admin: admin,
      member: member
    } do
      link!(%{}, @postpaid)
      Req.Test.stub(AgentUsage, fn conn -> Plug.Conn.send_resp(conn, 503, "{}") end)
      AgentUsage.reset_cache()

      view = open_native(conn, admin)
      assert has_element?(view, "[data-role=models-failed]", "Couldn't load models.")
      assert has_element?(view, "[data-role=create-agent][aria-disabled=true]")

      Req.Test.stub(AgentUsage, fn conn ->
        case conn.request_path do
          "/api/gateway/v1/models" -> Req.Test.json(conn, %{"models" => []})
          _ -> Req.Test.json(conn, @postpaid)
        end
      end)

      AgentUsage.reset_cache()
      view |> element("[data-role=models-failed] button", "Retry") |> render_click()
      _ = render_async(view)

      assert has_element?(
               view,
               "[data-role=models-none]",
               "No models are available on this install yet. Contact Acme Hosting."
             )

      AgentUsage.reset_cache()
      view = open_native(build_conn(), member)
      assert has_element?(view, "[data-role=models-none]", "No models are available yet.")
    end

    test "an empty name errors on submit and Create stays enabled", %{conn: conn, admin: admin} do
      link!(%{}, @postpaid)
      view = open_native(conn, admin)

      view |> form("#native-agent-form", native: %{name: "  "}) |> render_submit()
      assert has_element?(view, "[data-role=name-error]", "Give the agent a name.")
      assert has_element?(view, "[data-role=create-agent]:not([aria-disabled])")
      refute Repo.get_by(Agent, name: "")
    end

    test "creates a metered agent on the chosen model, starts it, and opens it",
         %{conn: conn, admin: admin} do
      link!(%{}, @postpaid)
      view = open_native(conn, admin)

      view
      |> form("#native-agent-form", native: %{name: "Ada", model: "fake-claude-big"})
      |> render_submit()

      agent = Repo.get_by!(Agent, name: "Ada")
      assert_patch(view, ~p"/control/#{agent.slug}")
      assert %{"mode" => "metered", "model" => "fake-claude-big"} = agent.metadata["usage"]
      assert_receive {:agent_host_push, "agent.start", %{"agent_id" => id, "env" => env}}
      assert id == agent.id
      assert env["ANTHROPIC_MODEL"] == "fake-claude-big"

      # The same name again: the taken line, nothing created.
      view = open_native(build_conn(), admin)
      view |> form("#native-agent-form", native: %{name: "Ada"}) |> render_submit()
      assert has_element?(view, "[data-role=name-error]", "An agent called Ada already exists.")
    end

    test "Use your own model subscription instead opens today's harness form", %{
      conn: conn,
      admin: admin
    } do
      link!(%{}, @postpaid)
      view = open_native(conn, admin)
      view |> element("[data-role=own-login-link]") |> render_click()

      refute has_element?(view, "[data-role=metered-picker]")
      assert form_html(view) =~ "Harness"
    end
  end

  describe "stage 5: spend from the ledger, the ceiling split when stopped" do
    # Mutant: derive spend from floor(used_pct) -> "$4.77" goes red ($4.50).
    test "the spend figure is spent_millicredits, never used_pct math", %{
      conn: conn,
      admin: admin
    } do
      link!(%{}, %{@postpaid | "spent_millicredits" => 4_770, "used_pct" => 9})
      html = conn |> open_native(admin) |> form_html()

      assert html =~ "$4.77 used this month."
      refute html =~ "$4.50"
    end

    test "without spent_millicredits the sentence has no spend figure", %{
      conn: conn,
      admin: admin
    } do
      link!(%{}, Map.delete(@postpaid, "spent_millicredits"))
      html = conn |> open_native(admin) |> element("[data-role=limit-sentence]") |> render()

      assert html =~ "Agents stop at your $50 monthly limit."
      refute html =~ "used this month"
      refute html =~ "$12"
      refute html =~ "more than reserved"
      refute html =~ "Raise limit"
    end

    test "limit reached below the ceiling: the stopped line and Raise limit", %{
      conn: conn,
      admin: admin
    } do
      link!(%{}, %{@postpaid | "used_pct" => 100, "spent_millicredits" => 50_000})
      view = open_native(conn, admin)

      assert has_element?(view, "[data-role=limit-reached-raise]", "Raise limit")
      refute view |> element("#metered-blocked") |> render() =~ "raise the ceiling"
    end

    # Mutant: always show Raise limit -> this goes red.
    test "limit reached at the ceiling: the ceiling ask, no Raise limit", %{
      conn: conn,
      admin: admin,
      member: member
    } do
      balance = %{
        @postpaid
        | "used_pct" => 100,
          "spent_millicredits" => 50_000,
          "ceiling_millicredits" => 50_000
      }

      link!(%{}, balance)
      view = open_native(conn, admin)

      refute has_element?(view, "[data-role=limit-reached-raise]")

      # At the ceiling the admin cannot raise the limit, so the line never
      # offers to (task 01a22918 stage 4, the step 3 review's finding).
      blocked = view |> element("#metered-blocked") |> render()
      assert blocked =~ "Agents are stopped until"
      assert blocked =~ ". Ask the install&#39;s owner to raise the ceiling."
      refute blocked =~ "or until you raise the limit"

      member_view = open_native(build_conn(), member)
      blocked = member_view |> element("#metered-blocked") |> render()
      assert blocked =~ "New agents can&#39;t reply right now. Ask an admin."
      refute blocked =~ "$"
      refute blocked =~ "ceiling"
      refute has_element?(member_view, "[data-role=limit-reached-raise]")
    end

    test "while models load no limit sentence shows (not even 'unavailable')", %{admin: admin} do
      picker = PlatformWeb.ControlCenter.MeteredPicker.loading(true)
      html = render_component(&PlatformWeb.ControlCenter.MeteredPicker.form/1, picker: picker)

      assert html =~ "Loading models"
      refute html =~ "unavailable"
      refute html =~ "data-role=\"limit-sentence\""
      assert admin
    end
  end
end
