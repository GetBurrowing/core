defmodule PlatformWeb.ConnectAiCreditsTest do
  @moduledoc """
  Connect your AI leads with Burrow credits on a hosted install (task 01a29583
  stage 5). The host is `Platform.AgentHost.FakeHost`, the gateway a stub, and
  Burrow Cloud's news is the gateway stub's state. Each test names its mutant.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AsyncAssertions
  import Platform.AgentUsageFixtures, only: [link_codex!: 1, unlink!: 0]

  alias Platform.AgentHost.{FakeHost, Reconciler}
  alias Platform.Agents.{Burrow, NativeAgents}
  alias Platform.Hosting.AgentUsage.GatewayStub
  alias Platform.Hosting.{AgentUsage, CloudLink, GatewayRoute}
  alias Platform.Repo

  @path "/setup/connect-ai"
  @off %{agent_credits: false, token: nil}
  @card "#credits-card"
  @prepaid %{"mode" => "prepaid", "balance_millicredits" => 25_000}
  @golden "test/support/connect_ai_goldens/unlinked.html"

  setup context do
    Req.Test.set_req_test_to_shared(context)
    fake = start_supervised!({FakeHost, report_after_ms: 0})
    assert_eventually(fn -> Reconciler.host_pid() == fake end, 3_000)
    test = self()

    Req.Test.stub(CloudLink, fn conn ->
      send(test, {:cloud, conn.request_path})
      Req.Test.json(conn, %{})
    end)

    unlink!()
    %{admin: Platform.TenancyFixtures.root_admin!()}
  end

  # The gateway: credits as `state` says, with `balance`; `models` nil can't be read.
  defp hosted!(state, balance \\ @prepaid, models \\ :offer) do
    link_codex!(state)

    Req.Test.stub(AgentUsage, fn conn ->
      case {conn.request_path, models} do
        {"/api/gateway/v1/models", nil} -> Plug.Conn.send_resp(conn, 500, "")
        {"/api/gateway/v1/models", []} -> Req.Test.json(conn, %{"models" => []})
        {"/api/gateway/v1/models", _} -> Req.Test.json(conn, offer())
        {"/api/gateway/v1/balance", _} -> Req.Test.json(conn, balance)
        _ -> Plug.Conn.send_resp(conn, 404, "")
      end
    end)
  end

  defp offer do
    body = Platform.AgentUsageFixtures.codex_models_body()
    %{body | "models" => Enum.reject(body["models"], &(&1["provider"] == "openrouter"))}
  end

  defp purchase(state, seconds \\ 0),
    do: %{id: "p1", state: state, since: DateTime.add(DateTime.utc_now(), -seconds, :second)}

  defp news!(changes) do
    GatewayStub.set(Map.merge(GatewayStub.state(), changes))
    GatewayRoute.broadcast()
  end

  defp conn(user, store_app) do
    build_conn()
    |> init_test_session(current_user_id: user.id)
    |> put_connect_params(%{"store_app" => store_app})
  end

  defp open!(user, path \\ @path, store_app \\ false) do
    {:ok, view, _html} = live(conn(user, store_app), path)
    render_async(view, 2_000)
    view
  end

  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp squeeze(html), do: String.replace(html, ~r/\s*([<>])\s*/u, "\\1")

  defp ids(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("[id]")
    |> LazyHTML.attribute("id")
  end

  defp list?(view), do: has_element?(view, "#connect-credits-form")

  defp connect!(view, model) do
    view |> form("#connect-credits-form", %{"model" => model}) |> render_submit()
    render_async(view, 2_000)
    view
  end

  # Mutant: no button -> red. The other places: support_contact_test.exs.
  test "no models: Contact support, where Burrow Cloud sent an address", %{admin: admin} do
    link = "#{@card} [data-role=picker-contact-support]"

    for address <- ["mailto:help@example.test", nil] do
      AgentUsage.reset_cache()
      hosted!(%{support_contact: address}, @prepaid, [])
      view = open!(admin)
      assert text(view, @card) =~ "No models are available on this install yet."

      if address,
        do: assert(has_element?(view, ~s(#{link}[href="#{address}"]), "Contact support")),
        else: refute(text(view, @card) =~ ~r/contact/i)
    end
  end

  # T1. Mutant: the card after the options -> red.
  test "credits come first and the other three routes are all there", %{admin: admin} do
    hosted!(@off)
    view = open!(admin)
    assert text(view, "h1") == "Connect your AI"

    assert text(view, @card) ==
             "Burrow credits Buy credits, then pick a model. Buy Burrow credits"

    assert text(view, "#connect-ai-or") == "Or use something you already have"

    order = ids(view)
    place = fn id -> Enum.find_index(order, &(&1 == id)) end

    places =
      Enum.map(
        ~w(credits-card connect-ai-or connect-ai-option-codex connect-ai-option-claude_subscription connect-ai-api-key-link),
        place
      )

    assert places == Enum.sort(places)
    refute nil in places

    # Buy is the one orange thing.
    assert view
           |> render()
           |> LazyHTML.from_document()
           |> LazyHTML.query("#connect-ai-options, .btn-primary")
           |> Enum.count() == 2

    refute has_element?(view, ".radio-primary")

    # Each of the others opens its own panel.
    view |> form("#connect-ai-options") |> render_change(%{"provider" => "codex"})
    assert has_element?(view, "#provider-panel-codex #connect-ai-codex-card")
    assert has_element?(view, @card)
    # Mutant: its sign-in button orange beside Buy -> red.
    assert has_element?(view, "#connect-ai-codex-open.btn-outline:not(.btn-primary)")
    assert has_element?(view, "#{@card} [data-role=credits-buy].btn-primary")
    view |> element("#connect-ai-api-key-link") |> render_click()
    assert has_element?(view, "#provider-panel-api_key")
    view |> form("#connect-ai-options") |> render_change(%{"provider" => "claude_subscription"})
    assert has_element?(view, "#provider-panel-claude_subscription")
  end

  # T2. Mutant: the page without its :self_hosted check -> red.
  test "an unlinked install is unchanged", %{admin: admin} do
    view = open!(admin)
    assert_eventually(fn -> has_element?(view, "#connect-ai-code", "FAKE-1234") end, 3_000)

    page =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("div.mx-auto.w-full")
      |> LazyHTML.to_html()

    # The markup of the page before this stage; line breaks between tags apart.
    assert squeeze(page) == squeeze(File.read!(@golden))
    refute_received {:cloud, _}
  end

  # T3. Mutant: the first provider selected -> red.
  test "opening the page starts nothing", %{admin: admin} do
    for state <- [@off, %{}] do
      hosted!(state)
      view = open!(admin)
      assert Burrow.get() == nil
      refute has_element?(view, "#connect-ai-options input[checked]")
      assert NativeAgents.list() == []
    end

    # A Burrow its owner stopped stays stopped.
    {:ok, agent, runtime} = NativeAgents.create(admin.id, %{name: "Burrow", harness: "codex"})
    view = open!(admin)
    assert Repo.reload!(runtime).desired_state == "stopped"
    refute has_element?(view, "#connect-ai-options input[checked]")
    assert Burrow.get().id == agent.id
  end

  test "it asks Burrow Cloud for news when it opens", %{admin: admin} do
    hosted!(@off)
    Application.put_env(:platform, :burrow_cloud_link, url: "https://c.test", token: "t-connect")
    on_exit(fn -> Application.delete_env(:platform, :burrow_cloud_link) end)
    start_supervised!({CloudLink, poll_ms: 3_600_000})
    _ = :sys.get_state(CloudLink)
    assert_received {:cloud, "/api/installs/v1/link"}
    refute_received {:cloud, _}
    # The last look is a minute old.
    :sys.replace_state(CloudLink, &%{&1 | polled_at: &1.polled_at - 60_000})
    open!(admin)
    assert_receive {:cloud, "/api/installs/v1/link"}
  end

  # T4. Mutant: no subscription -> red.
  test "buy, wait, pick, done in one card without a reload", %{admin: admin} do
    hosted!(@off)
    view = open!(admin)
    assert has_element?(view, "#{@card} [data-role=credits-buy]")
    html = view |> element("[data-role=credits-buy]") |> render()
    assert html =~ URI.encode_www_form("to=%2Fsetup%2Fconnect-ai")

    news!(%{credit_purchase: purchase(:confirming)})

    assert text(view, @card) ==
             "Burrow credits Confirming your payment. This page updates by itself."

    # Credits on isn't the signal.
    hosted!(%{credit_purchase: purchase(:confirming)})
    GatewayRoute.broadcast()
    render_async(view, 2_000)
    refute list?(view)

    news!(%{credit_purchase: purchase(:credited)})
    render_async(view, 2_000)
    assert list?(view)
    refute has_element?(view, "[data-role=credits-buy]")
    assert text(view, "#connect-credits-connect") == "Connect"

    connect!(view, "fake-claude")
    assert_eventually(fn -> has_element?(view, "#connect-credits-continue") end, 3_000)

    assert text(view, @card) ==
             "Burrow credits Connected to Burrow credits Fake Claude Continue"

    assert text(view, "h1") == "Connect your AI"
    assert view |> element("#connect-credits-continue") |> render() =~ ~s(href="/chat/getting-)
    # The other routes stay.
    assert has_element?(view, "#connect-ai-option-codex")
    assert has_element?(view, "#connect-ai-api-key-link")
  end

  # T5. Mutant: a flat list -> red.
  test "both makers, the default checked, no price", %{admin: admin} do
    hosted!(%{})
    view = open!(admin)

    headings =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("#connect-credits-models [data-role=group-heading]")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

    assert headings == ["Anthropic", "OpenAI"]
    assert has_element?(view, "#connect-credits-models input[value=fake-claude][checked]")
    refute text(view, @card) =~ ~r/[$\d]/
    refute text(view, @card) =~ "Codex"
    refute text(view, @card) =~ "Claude Code"
  end

  # T6. Mutant: the list from credits-on alone -> red.
  test "each stop reason hides the list and has one action", %{admin: admin} do
    empty = %{"mode" => "prepaid", "balance_millicredits" => 0}

    cap = %{
      "mode" => "postpaid",
      "used_pct" => 100,
      "spent_millicredits" => 50_000,
      "monthly_limit_millicredits" => 50_000,
      "ceiling_millicredits" => 100_000,
      "period_start" => "2026-12-01"
    }

    refused = fn code, more -> %{refusal: Map.merge(%{code: code, notice: nil}, more)} end

    for {state, balance, line, action} <- [
          {%{}, empty, "Out of Burrow credits.", "[data-role=credits-buy]"},
          {refused.(:out_of_credits, %{}), %{}, "Out of Burrow credits.",
           "[data-role=credits-buy]"},
          {refused.(:insufficient_credits_for_estimate, %{}), @prepaid,
           "Not enough Burrow credits to continue.", "[data-role=credits-buy]"},
          {%{}, cap, "Monthly limit reached.", "[data-role=connect-credits-raise-limit]"},
          {refused.(:out_of_credits, %{notice: "reload_card_declined"}), empty,
           "auto-reload couldn't charge your card.",
           "The owner can update the card with the link in the newest email about this Burrow."},
          {%{ai_usage_suspended: true}, @prepaid, "because an invoice is unpaid.",
           "They start again once it's paid."},
          {Map.put(refused.(:ai_usage_suspended, %{}), :credit_purchase, purchase(:failed)),
           @prepaid, "because an invoice is unpaid.", "They start again once it's paid."},
          # The balance says so before the last check does.
          {%{credit_purchase: purchase(:failed)}, Map.put(empty, "ai_usage_suspended", true),
           "because an invoice is unpaid.", "They start again once it's paid."}
        ] do
      hosted!(state, balance)
      view = open!(admin)
      said = text(view, @card)
      assert said =~ line
      # The line first, then what to do about it.
      refute said =~ ~r/(Add credits|Raise limit) \S/
      refute list?(view), line

      if String.starts_with?(action, "["),
        do: assert(has_element?(view, "#{@card} #{action}"), line),
        else: assert(said =~ action)

      actions =
        view
        |> element(@card)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a, button")
        |> Enum.count()

      assert actions == if(String.starts_with?(action, "["), do: 1, else: 0), line
    end

    # A limit on transcription alone stops no agent.
    hosted!(refused.(:monthly_cap_reached, %{limit: "dictation", raised_by: "owner"}))
    assert list?(open!(admin))
  end

  # T7. Mutant: Done on press -> red.
  test "Continue only once the agent is on credits; the words are never running or online", %{
    admin: admin
  } do
    hosted!(%{})
    view = open!(admin)

    # The offer is withdrawn between the list and the press, and slow to say so.
    AgentUsage.reset_cache()
    test = self()

    Req.Test.stub(AgentUsage, fn conn ->
      send(test, {:asked, self()})

      receive do
        :answer -> :ok
      after
        5_000 -> :ok
      end

      Req.Test.json(conn, %{"models" => [], "mode" => "prepaid", "balance_millicredits" => 5_000})
    end)

    view |> form("#connect-credits-form", %{"model" => "fake-gpt"}) |> render_submit()
    # Pressed: the button says so and keeps its place; the list is locked.
    assert text(view, "#connect-credits-connect") == "Connecting…"
    assert has_element?(view, "#connect-credits-connect[aria-disabled=true]")
    refute has_element?(view, "#connect-credits-connect[disabled]")
    assert has_element?(view, "#connect-credits-form fieldset[disabled]")
    refute has_element?(view, "#connect-credits-continue")

    # The connecting, then the offer read again (the balance; its
    # models are known by now).
    answer = fn ->
      assert_receive {:asked, pid}, 3_000
      send(pid, :answer)
    end

    for _ <- 1..2, do: answer.()
    render_async(view, 2_000)
    refute has_element?(view, "#connect-credits-continue")
    assert text(view, "[data-role=connect-credits-status]") =~ "Couldn't connect."
    assert Burrow.get() == nil

    hosted!(%{})
    AgentUsage.reset_cache()
    GatewayRoute.broadcast()
    render_async(view, 2_000)
    assert text(view, "#connect-credits-connect") == "Try again"
    connect!(view, "fake-gpt")
    assert_eventually(fn -> has_element?(view, "#connect-credits-continue") end, 3_000)

    said = text(view, @card)
    assert said == "Burrow credits Connected to Burrow credits Fake GPT Continue"
    refute said =~ ~r/running|online/i
    assert Burrow.get().metadata["usage"]["model"] == "fake-gpt"
  end

  test "a model that isn't on the list, or no list at all: nothing happens", %{admin: admin} do
    hosted!(%{})
    view = open!(admin)
    render_hook(view, "credits_connect", %{"model" => "fake-weird"})
    render_hook(view, "credits_connect", %{})
    render_async(view, 2_000)
    assert text(view, "#connect-credits-connect") == "Connect"
    refute text(view, @card) =~ "Couldn't connect."

    hosted!(@off)
    view = open!(admin)
    render_hook(view, "credits_connect", %{"model" => "fake-gpt"})
    render_async(view, 2_000)
    assert Burrow.get() == nil
  end

  # T9, on the page. The rights behind the button: join_credits_test.exs.
  test "someone who isn't an admin doesn't get the page" do
    hosted!(%{})
    member = Platform.AgentUsageFixtures.user!("member")
    assert {:error, {_, %{to: "/access-denied?module=admin"}}} = live(conn(member, false), @path)
  end

  # Mutant: the agent as it was when the page opened -> red.
  test "two admins look at it: the other's page is done as well", %{admin: admin} do
    hosted!(%{})
    {:ok, _, _} = NativeAgents.create(admin.id, %{name: "Burrow", harness: "codex"})
    first = open!(admin)
    second = open!(Platform.TenancyFixtures.root_admin!())
    connect!(first, "fake-gpt")

    assert_eventually(
      fn -> has_element?(second, "[data-role=connect-credits-model]", "Fake GPT") end,
      3_000
    )
  end

  test "the models can't be read: the line and Retry", %{admin: admin} do
    hosted!(%{}, @prepaid, nil)
    view = open!(admin)
    assert text(view, @card) == "Burrow credits Couldn't load models. Retry"
    hosted!(%{})
    view |> element("#connect-credits-retry") |> render_click()
    render_async(view, 2_000)
    assert list?(view)
  end

  # T12. Mutant: failed outranks the list -> red.
  test "a failed payment with credits on keeps the list", %{admin: admin} do
    hosted!(%{credit_purchase: purchase(:failed)})
    view = open!(admin)
    said = text(view, @card)
    assert said =~ ~r/Your payment didn't go through\. Add credits Pick a model/
    assert list?(view)
  end

  # Mutants: the refusal read when the card is drawn, or counted beside credits -> red.
  test "a refusal for having no credits is over once there are some", %{admin: admin} do
    empty = %{code: :out_of_credits, notice: nil}
    hosted!(%{refusal: empty})
    view = open!(admin)
    assert list?(view)

    # Refused after the balance was read: the card says so at the next reading.
    news!(%{refusal: %{code: :insufficient_credits_for_estimate, notice: nil}})
    render_async(view, 2_000)
    refute list?(view)

    news!(%{refusal: nil})
    render_async(view, 2_000)
    assert list?(view)
    GatewayStub.set(%{GatewayStub.state() | refusal: %{code: :monthly_cap_reached, notice: nil}})
    view |> element("#connect-credits-form") |> render_change(%{"model" => "fake-gpt"})
    assert list?(view)
  end

  # Mutant: a list that can't be read again keeps the old balance -> red.
  test "models that can't be read again don't keep an old stop", %{admin: admin} do
    hosted!(%{}, %{"mode" => "prepaid", "balance_millicredits" => 0})
    view = open!(admin)
    refute list?(view)
    hosted!(%{}, @prepaid, nil)
    AgentUsage.reset_cache()
    GatewayRoute.broadcast()
    render_async(view, 2_000)
    assert list?(view)
  end

  # T13. Mutant: may_buy? for the card -> red.
  test "in a phone app with credits off there is no card and no buy link; with credits on the model list is there",
       %{admin: admin} do
    hosted!(@off)
    view = open!(admin, @path, true)
    refute has_element?(view, @card)
    refute render(view) =~ "Buy"
    assert text(view, "h1") == "Which subscription do you use?"
    assert has_element?(view, "#connect-ai-option-codex")
    assert Burrow.get() == nil

    # Paid elsewhere: how it goes shows, without a button.
    news!(%{credit_purchase: purchase(:confirming)})

    assert text(view, @card) ==
             "Burrow credits Confirming your payment. This page updates by itself."

    hosted!(%{})
    view = open!(admin, @path, true)
    assert list?(view)
    refute has_element?(view, "[data-role=credits-buy]")
    connect!(view, "fake-gpt")
    assert_eventually(fn -> has_element?(view, "#connect-credits-continue") end, 3_000)
  end

  # Mutants: nothing under the heading; it stays; no live region -> red.
  test "before the page has connected it says what it is and that it loads", %{admin: admin} do
    hosted!(%{})
    html = admin |> conn(false) |> get(@path) |> html_response(200)
    assert html =~ "Connect your AI"
    refute html =~ "Burrow credits"
    refute html =~ "Which subscription do you use?"
    refute html =~ "connect-ai-options"

    loading = html |> LazyHTML.from_document() |> LazyHTML.query("#connect-ai-loading")
    assert LazyHTML.text(loading) == "Loading…"
    assert LazyHTML.attribute(loading, "role") == ["status"]

    view = open!(admin)
    refute has_element?(view, "#connect-ai-loading")
    assert has_element?(view, @card)
  end

  test "an agent that runs on its owner's own plan keeps the connected page", %{
    admin: admin
  } do
    hosted!(%{})
    {:ok, agent} = Burrow.ensure(admin.id, "codex")
    :ok = FakeHost.complete(agent.id)
    assert_eventually(fn -> Burrow.running?(agent) end, 3_000)
    view = open!(admin)
    assert text(view, "h1") == "Your AI is connected"
    refute has_element?(view, @card)
  end

  test "leaving credits again from here: the sign-in code, and the list is back", %{admin: admin} do
    hosted!(%{})
    view = open!(admin)
    connect!(view, "fake-gpt")
    assert_eventually(fn -> has_element?(view, "#connect-credits-continue") end, 3_000)

    view |> form("#connect-ai-options") |> render_change(%{"provider" => "codex"})
    refute Map.has_key?(Repo.reload!(Burrow.get()).metadata, "usage")
    assert has_element?(view, "#provider-panel-codex")
    assert list?(view)
  end
end
