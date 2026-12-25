defmodule PlatformWeb.CreditsBuyingTest do
  @moduledoc """
  Buying Burrow credits from the app (task 01a29583 stage 4): the way out to
  Burrow Cloud and back, and the card on the Agent usage panel and the usage
  page. Burrow Cloud is a `Req.Test` stub, and what it told is the gateway stub's
  state. Each test names the mutant it turns red.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import Platform.AsyncAssertions
  import Platform.AgentUsageFixtures, only: [link!: 1, link!: 2, unlink!: 0, user!: 1]

  alias Platform.Hosting.AgentUsage.GatewayStub
  alias Platform.Hosting.{CloudLink, GatewayRoute}
  alias Platform.Repo
  alias PlatformWeb.Components.AgentUsagePanel
  alias PlatformWeb.ControlCenter.MeteredPicker

  @purchase "https://cloud.buying.test/credits/open/purchase-code-1a2b3c"
  @prepaid %{"mode" => "prepaid", "balance_millicredits" => 18_200, "used_pct" => 10}
  @usage %{"by_agent" => [], "by_kind" => %{"transcription" => 0, "messages" => 0}}
  @contact "mailto:help@example.test"
  @off %{agent_credits: false, token: nil}

  @waiting "Confirming your payment. This page updates by itself."
  @still_waiting "Your payment is taking longer than usual. Don't pay again."
  @no_answer "We can't confirm this payment. Contact support before you pay again."
  @no_answer_alone "We don't know yet if your payment went through. Don't pay again. Check back in a few minutes."
  @failed "Your payment didn't go through."

  setup context do
    Req.Test.set_req_test_to_shared(context)

    put_config(:burrow_cloud_link,
      url: "https://cloud.buying.test",
      token: "link-token-buying-test"
    )

    put_config(:credit_purchase_refresh_waits_ms, [0])
    unlink!()
    cloud!()
    %{admin: Platform.TenancyFixtures.root_admin!(), member: user!("member")}
  end

  defp put_config(key, value) do
    before = Application.fetch_env(:platform, key)
    Application.put_env(:platform, key, value)

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:platform, key, value)
        :error -> Application.delete_env(:platform, key)
      end
    end)
  end

  defp cloud!(answer \\ fn conn -> Req.Test.json(conn, %{url: @purchase}) end) do
    test = self()

    Req.Test.stub(CloudLink, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:cloud, conn.request_path, body})
      answer.(conn)
    end)
  end

  defp refusing!(code) do
    cloud!(fn conn ->
      conn |> Plug.Conn.put_status(409) |> Req.Test.json(%{error: %{code: code}})
    end)
  end

  # `balance` may be a function, called when the balance is asked for.
  defp prepaid!(overrides, balance \\ @prepaid) do
    link!(overrides, @prepaid)

    Req.Test.stub(Platform.Hosting.AgentUsage, fn conn ->
      case conn.request_path do
        "/api/gateway/v1/balance" ->
          Req.Test.json(conn, if(is_function(balance), do: balance.(), else: balance))

        "/api/gateway/v1/usage" ->
          Req.Test.json(conn, @usage)

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)
  end

  defp purchase(state, seconds \\ 0, id \\ "p1"),
    do: %{id: id, state: state, since: DateTime.add(DateTime.utc_now(), -seconds, :second)}

  # As if the last poll were a minute old.
  defp minute_later! do
    :sys.replace_state(CloudLink, &%{&1 | polled_at: &1.polled_at - 60_000})
  end

  # What the next poll would bring.
  defp news!(changes) do
    GatewayStub.set(Map.merge(GatewayStub.state(), changes))
    GatewayRoute.broadcast()
  end

  defp authed(user), do: build_conn() |> init_test_session(current_user_id: user.id)

  defp browser(user, store_app),
    do: user |> authed() |> put_connect_params(%{"store_app" => store_app})

  defp open!(user, path, store_app \\ false) do
    {:ok, view, _html} = live(browser(user, store_app), path)
    render_async(view)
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

  # The card as a person finds it: its line and its buttons. From one picture of the page,
  # which may change by itself at any time.
  defp card(view) do
    card = view |> element("[data-role=credits-card]") |> render() |> LazyHTML.from_fragment()

    find = fn role ->
      for found <- LazyHTML.query(card, "[data-role=#{role}]"),
          do: found |> LazyHTML.text() |> String.replace(~r/\s+/u, " ") |> String.trim()
    end

    [line] = find.("credits-card-status")

    buttons =
      for {role, label} <- [
            {"credits-buy", nil},
            {"credits-contact", "Contact support"},
            {"credits-check", "Check again"}
          ],
          said <- find.(role) do
        if label, do: assert(said == label)
        said
      end

    {line, buttons}
  end

  defp card?(view), do: has_element?(view, "[data-role=credits-card]")

  # ── Out ────────────────────────────────────────────────────────────────

  describe "GET /hosting/credits/buy" do
    @returned "/hosting/credits/returned?to=%2Fadmin%23agent-usage"

    defp buy(conn, return_to \\ @returned),
      do: get(conn, "/hosting/credits/buy", return_to: return_to)

    test "an admin goes to the purchase page, which learns the way back", %{admin: admin} do
      conn = admin |> authed() |> buy()
      assert redirected_to(conn) == @purchase
      assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
      assert_received {:cloud, "/api/installs/v1/link/purchase", body}
      assert Jason.decode!(body) == %{"return_to" => @returned}
    end

    # T1. Mutants: may_buy? without support_vendor; the session not asked -> red.
    test "nobody in a support session, by the user or by the session", %{admin: admin} do
      with_session = init_test_session(authed(admin), support_session_id: Ecto.UUID.generate())
      assert redirected_to(buy(with_session)) == "/access-denied?module=admin"

      vendor = admin |> Ecto.Changeset.change(support_vendor: true) |> Repo.update!()
      refute Platform.Hosting.CreditPurchases.may_buy?(vendor)
      refute Platform.Hosting.CreditPurchases.may_buy?(vendor.id)
      refute Platform.Hosting.CreditPurchases.offer_buy?(vendor, false)
      refute_received {:cloud, _, _}
    end

    # T2. Mutant: may_buy? true for everyone -> red.
    test "no member, and nobody signed out", %{member: member} do
      assert redirected_to(member |> authed() |> buy()) == "/access-denied?module=admin"
      assert redirected_to(buy(build_conn())) == "/auth/login"
      refute_received {:cloud, _, _}
    end

    # T3. Mutant: one line for all -> red.
    test "each answer comes back to the page and has its own line there", %{admin: admin} do
      link!(@off)

      for {code, line, buttons} <- [
            {"sales_off", "Burrow credits can't be bought right now.", []},
            {"install_needs_update", "This install needs an update before you can buy credits.",
             []},
            {"install_cannot_be_checked",
             "We can't check this install right now. Please try again later.", []},
            {"a_code_from_the_future", "Couldn't open the purchase page. Try again in a minute.",
             ["Buy Burrow credits"]}
          ] do
        refusing!(code)
        conn = admin |> authed() |> buy()
        path = redirected_to(conn)
        assert %URI{path: "/admin", fragment: "agent-usage"} = URI.parse(path)
        assert Phoenix.Flash.get(conn.assigns.flash, :error) == nil

        assert {code, card(open!(admin, path))} == {code, {line, buttons}}
      end
    end

    test "not linked: the line, and the way to support where there is one", %{admin: admin} do
      put_config(:burrow_cloud_link, [])
      link!(Map.put(@off, :support_contact, @contact))
      path = admin |> authed() |> buy() |> redirected_to()

      line = "This install isn't linked to Burrow Cloud, so it can't buy credits."
      assert card(open!(admin, path)) == {line, ["Contact support"]}
    end

    # Mutant: purchase_pending as an error word -> red.
    test "a payment under way needs no word of its own", %{admin: admin} do
      refusing!("purchase_pending")
      assert admin |> authed() |> buy() |> redirected_to() == "/admin#agent-usage"
    end

    test "a way back off this install sends nothing and leads to the panel", %{admin: admin} do
      conn = admin |> authed() |> buy("/a?to=%252F%252Fevil.test")
      assert redirected_to(conn) == "/admin?credits=invalid_return"
      refute_received {:cloud, _, _}
    end

    # T13. Mutant: log the url -> red.
    test "the purchase link is in no log line", %{admin: admin} do
      level = Logger.level()
      Logger.configure(level: :debug)
      on_exit(fn -> Logger.configure(level: level) end)

      log =
        capture_log(fn -> assert admin |> authed() |> buy() |> redirected_to() == @purchase end)

      refute log =~ "purchase-code"
      refute log =~ "link-token-buying-test"
    end
  end

  # ── Back ───────────────────────────────────────────────────────────────

  describe "GET /hosting/credits/returned" do
    test "signed in: on to the page, which looks again", %{admin: admin} do
      conn = get(authed(admin), "/hosting/credits/returned", to: "/admin#agent-usage")
      assert redirected_to(conn) == "/admin?credits=returned#agent-usage"
    end

    # T11. Mutant: name the install on the page -> red.
    test "signed out: a way back to the app and nothing about this install" do
      Platform.Branding.get()
      conn = get(build_conn(), "/hosting/credits/returned", to: "/control/usage")
      html = html_response(conn, 200)
      page = html |> LazyHTML.from_document() |> LazyHTML.query("body")

      assert page |> LazyHTML.text() |> String.replace(~r/\s+/u, " ") |> String.trim() ==
               "You can close this page and go back to Burrow. Sign in here instead"

      assert page |> LazyHTML.query("a") |> LazyHTML.attribute("href") == ["/control/usage"]
      refute html =~ "www.example.com"

      assert html |> LazyHTML.from_document() |> LazyHTML.query("title") |> LazyHTML.text() ==
               "Burrow"
    end

    # The architect's addition. Mutant: `to` used as it comes -> red.
    test "`to` is checked at every step of decoding, signed in or out", %{admin: admin} do
      for bad <- [
            "https://evil.test",
            "//evil.test",
            "/\\evil.test",
            "/%2Fevil.test",
            "/%252Fevil.test",
            "/%5Cevil.test",
            "/a%0d%0ab",
            "javascript:alert(1)"
          ] do
        conn = get(authed(admin), "/hosting/credits/returned", to: bad)
        assert {bad, redirected_to(conn)} == {bad, "/admin?credits=returned"}

        html = build_conn() |> get("/hosting/credits/returned", to: bad) |> html_response(200)

        links =
          html |> LazyHTML.from_document() |> LazyHTML.query("a") |> LazyHTML.attribute("href")

        assert {bad, links} == {bad, ["/admin"]}
      end
    end
  end

  # ── The card ───────────────────────────────────────────────────────────

  describe "the card on the Agent usage panel" do
    test "credits off: Buy Burrow credits, a real link that leads back here", %{admin: admin} do
      link!(@off)
      view = open!(admin, "/admin")
      assert card(view) == {"Buy credits, then pick a model.", ["Buy Burrow credits"]}

      [href] =
        view
        |> element("[data-role=credits-buy]")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.attribute("href")

      assert %URI{path: "/hosting/credits/buy", query: query} = URI.parse(href)
      assert %{"return_to" => @returned} = URI.decode_query(query)
    end

    test "credits on: Add credits whatever the balance", %{admin: admin} do
      prepaid!(%{})
      assert card(open!(admin, "/admin")) == {"", ["Add credits"]}
    end

    # T5. Mutant: settled as soon as credits are on -> red.
    test "a second purchase stays Waiting until it is credited itself", %{admin: admin} do
      prepaid!(%{credit_purchase: purchase(:confirming, 0, "p2")})
      view = open!(admin, "/admin?credits=returned")
      assert card(view) == {@waiting, []}
      # T12: the balance keeps its figure, with its time.
      assert text(view, "[data-role=agent-usage-figure]") =~
               ~r/18\.20 credits left Updated \d\d:\d\d/

      news!(%{agent_credits: true})
      assert card(view) == {@waiting, []}

      news!(%{credit_purchase: purchase(:credited, 0, "p2")})
      assert card(view) == {"", ["Add credits"]}
    end

    # T6. Mutant: credits=returned shows Waiting -> red.
    test "the way back proves nothing by itself", %{admin: admin} do
      link!(@off)
      view = open!(admin, "/admin?credits=returned")
      assert card(view) == {"Buy credits, then pick a model.", ["Buy Burrow credits"]}

      for state <- [:open, :closed] do
        news!(%{credit_purchase: purchase(state)})
        assert {"Buy credits, then pick a model.", ["Buy Burrow credits"]} == card(view)
      end
    end

    test "thirty seconds later the wait has another line, by itself", %{admin: admin} do
      link!(Map.put(@off, :credit_purchase, purchase(:confirming, 29)))
      view = open!(admin, "/admin")
      assert card(view) == {@waiting, []}
      Process.sleep(1_200)
      assert card(view) == {@still_waiting, ["Check again"]}
    end

    # T7. Mutant: failed kept as settling -> red.
    test "a declined card gives the button back", %{admin: admin} do
      link!(Map.put(@off, :credit_purchase, purchase(:failed)))
      view = open!(admin, "/admin")
      assert card(view) == {@failed, ["Buy Burrow credits"]}
      assert has_element?(view, "[data-role=credits-card-status] .hero-x-circle.text-error")

      prepaid!(%{credit_purchase: purchase(:failed)})
      assert card(open!(admin, "/admin")) == {@failed, ["Add credits"]}
    end

    # T8. Mutant: a buy button beside No answer -> red.
    test "No answer: support first, no way to pay twice; Check again asks", %{admin: admin} do
      link!(Map.merge(@off, %{credit_purchase: purchase(:unresolved), support_contact: @contact}))
      view = open!(admin, "/admin?credits=sales_off")
      assert card(view) == {@no_answer, ["Contact support", "Check again"]}
      assert view |> element("[data-role=credits-contact]") |> render() =~ ~s(href="#{@contact}")

      view |> element("[data-role=credits-check]") |> render_click()
      assert_receive {:cloud, "/api/installs/v1/link/purchase/check", _}, 5_000
    end

    # T16. Mutants: the button without an address; the sentence that asks for it -> red.
    test "no way to support: no button for it, and no line that asks for it", %{admin: admin} do
      link!(Map.put(@off, :credit_purchase, purchase(:unresolved)))
      assert card(open!(admin, "/admin")) == {@no_answer_alone, ["Check again"]}

      prepaid!(%{credit_purchase: purchase(:unresolved)})
      assert card(open!(admin, "/admin")) == {@no_answer_alone, ["Check again"]}
      assert card(open!(admin, "/control/usage")) == {@no_answer_alone, ["Check again"]}
    end

    # Every state and every refusal of the card, with a way to support and without:
    # the word is there exactly where the button is.
    for {state, contact?} <- [
          buy: false,
          waiting: false,
          still_waiting: false,
          no_answer: true,
          failed: false,
          unreachable: false,
          sales_off: false,
          not_linked: true,
          install_needs_update: false,
          install_cannot_be_checked: false
        ] do
      test "the card names support only where it leads there: #{state}" do
        {state, contact?} = {unquote(state), unquote(contact?)}

        for contact <- [nil, @contact], credits_on? <- [false, true] do
          buying = %{
            state:
              if(state in ~w(buy waiting still_waiting no_answer failed)a, do: state, else: :buy),
            error:
              if(state in ~w(buy waiting still_waiting no_answer failed)a, do: nil, else: state),
            offer?: true,
            credits_on?: credits_on?,
            suspended?: false,
            support_contact: contact,
            href: "/hosting/credits/buy"
          }

          html =
            render_component(&PlatformWeb.Components.CreditsCard.card/1,
              buying: buying,
              focus: "x"
            )

          link? = html =~ ~s(data-role="credits-contact")
          assert {contact, link?} == {contact, contact? and contact != nil}
          said = html |> LazyHTML.from_fragment() |> LazyHTML.text()
          assert {contact, said =~ ~r/support/i} == {contact, link?}
        end
      end
    end

    test "a refusal goes when there is news", %{admin: admin} do
      link!(@off)
      view = open!(admin, "/admin?credits=sales_off")
      assert card(view) == {"Burrow credits can't be bought right now.", []}
      news!(%{credit_purchase: purchase(:open)})
      assert card(view) == {"Buy credits, then pick a model.", ["Buy Burrow credits"]}
    end

    test "credits switched on: the figures come without a reload", %{admin: admin} do
      link!(@off)
      view = open!(admin, "/admin")
      prepaid!(%{credit_purchase: purchase(:credited)})
      GatewayRoute.broadcast()
      render_async(view)
      assert text(view, "[data-role=agent-usage-figure]") =~ "18.20 credits left"
      assert card(view) == {"", ["Add credits"]}
    end

    # Mutant: offer_buy? without the suspension -> red for every place here.
    test "an unpaid invoice comes first: no button anywhere", %{admin: admin} do
      prepaid!(%{ai_usage_suspended: true})
      assert {"/admin", card(open!(admin, "/admin"))} == {"/admin", {"", []}}
      assert page_value(admin, false) == false
      # What the model pickers and the meeting notice ask.
      refute Platform.Hosting.CreditPurchases.offer_buy?(admin, false)
      refute Platform.Hosting.CreditPurchases.offer_buy?(admin.id, false)
    end

    # Mutant: offer_buy? without the payment under way -> red for chat, and for what the
    # model pickers and the meeting notice ask.
    test "while a payment is under way nothing offers to buy or add, credits on or off",
         %{admin: admin} do
      for on <- [%{}, %{agent_credits: false, token: nil}],
          payment <- [purchase(:confirming), purchase(:confirming, 60), purchase(:unresolved)] do
        prepaid!(Map.put(on, :credit_purchase, payment))
        assert {_said, buttons} = card(open!(admin, "/admin"))
        assert buttons -- ["Check again"] == []
        assert page_value(admin, false) == false
        refute Platform.Hosting.CreditPurchases.offer_buy?(admin, false)
        refute Platform.Hosting.CreditPurchases.offer_buy?(admin.id, false)
        # What the credits card asks.
        refute Platform.Hosting.CreditPurchases.offer_unless_refused?(admin, false)
      end

      for state <- [:open, :credited, :failed, :closed] do
        prepaid!(%{credit_purchase: purchase(state)})
        assert Platform.Hosting.CreditPurchases.offer_buy?(admin, false), inspect(state)
      end
    end

    test "an unpaid invoice comes first on the usage page too", %{admin: admin} do
      prepaid!(%{ai_usage_suspended: true})
      assert card(open!(admin, "/control/usage")) == {"", []}

      # Paid: the button comes back without a reload.
      prepaid!(%{ai_usage_suspended: true})
      view = open!(admin, "/control/usage")
      news!(%{ai_usage_suspended: false})
      assert card(view) == {"", ["Add credits"]}
    end

    # Mutant: only the last check counts -> red for both pages and the picker.
    # Mutant: only the live answer counts -> red in "comes first" above.
    test "a balance that says an invoice is unpaid hides the button before the next check",
         %{admin: admin} do
      prepaid!(%{}, Map.put(@prepaid, "ai_usage_suspended", true))
      assert Platform.Hosting.CreditPurchases.offer_buy?(admin, false)
      assert card(open!(admin, "/admin")) == {"", []}
      assert card(open!(admin, "/control/usage")) == {"", []}

      empty = %{"mode" => "prepaid", "balance_millicredits" => 0}

      unpaid = Map.put(empty, "ai_usage_suspended", true)

      # Mutant: the picker says "until credits are added" of an unpaid invoice -> red.
      for {usage, refused?, shown?} <- [
            {empty, false, true},
            {unpaid, false, false},
            {empty, true, false},
            {Map.put(empty, "ai_usage_suspended", false), true, true}
          ],
          admin? <- [true, false] do
        picker = MeteredPicker.loading(admin?, admin?)
        picker = %{picker | usage: usage, refused?: refused?, status: :ready}
        html = render_component(&MeteredPicker.add_credits/1, picker: picker)
        assert html =~ "Add credits" == (shown? and admin?)
        said = MeteredPicker.blocked_reason(picker)

        cond do
          not admin? -> assert said == "New agents can't reply right now. Ask an admin."
          shown? -> assert said =~ "Out of Burrow credits."
          true -> assert said =~ "because an invoice is unpaid."
        end
      end
    end

    # Mutant: the open page doesn't hear that the refusal is another one -> red.
    test "a refusal that is replaced or ends is off the open page without a reload",
         %{admin: admin} do
      stopped = "[data-role=agent-usage-stopped]"

      for path <- ["/admin", "/control/usage"] do
        prepaid!(%{refusal: %{code: :ai_usage_suspended, notice: nil}})
        view = open!(admin, path)
        assert text(view, stopped) =~ "because an invoice is unpaid"
        news!(%{refusal: %{code: :monthly_cap_reached, notice: nil}})
        render_async(view)
        refute render(view) =~ "because an invoice is unpaid"
        news!(%{refusal: nil})
        render_async(view)
        refute has_element?(view, stopped)
      end
    end

    # Mutant: a sentence of its own, or none -> red.
    test "the usage page explains an unpaid invoice in the panel's words", %{admin: admin} do
      stopped = "[data-role=agent-usage-stopped]"
      ends = "[data-role=agent-usage-stop-ends]"

      for {overrides, balance} <- [
            {%{ai_usage_suspended: true}, @prepaid},
            {%{}, Map.put(@prepaid, "ai_usage_suspended", true)}
          ] do
        prepaid!(overrides, balance)
        panel = open!(admin, "/admin")
        page = open!(admin, "/control/usage")
        assert text(page, stopped) =~ "because an invoice is unpaid"
        assert text(page, stopped) == text(panel, stopped)
        assert text(page, ends) == text(panel, ends)
      end

      # The figures can't be read: the last check still says why.
      prepaid!(%{ai_usage_suspended: true}, %{})
      page = open!(admin, "/control/usage")
      assert has_element?(page, "[data-role=credits-unavailable]")
      assert has_element?(page, stopped)

      prepaid!(%{})
      refute has_element?(open!(admin, "/control/usage"), stopped)
    end

    # A call was refused over the invoice after the last check said all was well.
    # Mutants: the refusal shows the sentence and not the button's end, or the other
    # way round; a balance that says "not suspended" doesn't override it -> red.
    test "a refusal over the invoice: the sentence or the button, never both", %{admin: admin} do
      stopped = "[data-role=agent-usage-stopped]"
      refusal = %{refusal: %{code: :ai_usage_suspended, notice: nil}}

      for {balance, unpaid?} <- [
            # The balance doesn't say, or can't be read.
            {@prepaid, true},
            {:unavailable, true},
            {Map.put(@prepaid, "ai_usage_suspended", true), true},
            {Map.put(@prepaid, "ai_usage_suspended", false), false}
          ],
          path <- ["/admin", "/control/usage"] do
        if balance == :unavailable do
          prepaid!(refusal)
          Req.Test.stub(Platform.Hosting.AgentUsage, &Plug.Conn.send_resp(&1, 500, ""))
        else
          prepaid!(refusal, balance)
        end

        view = open!(admin, path)
        shown = {has_element?(view, stopped), has_element?(view, "[data-role=credits-buy]")}
        assert {path, balance, shown} == {path, balance, {unpaid?, not unpaid?}}
      end

      # Where no balance is read the refusal alone decides.
      refute Platform.Hosting.CreditPurchases.offer_buy?(admin, false)
      assert page_value(admin, false) == false

      # The next answer ends it, and the open page hears of it.
      prepaid!(refusal)
      view = open!(admin, "/control/usage")
      news!(%{refusal: nil})
      render_async(view)
      assert card(view) == {"", ["Add credits"]}
    end

    # Mutant: the refusal counts whatever is left -> red.
    test "out of credits is over once a prepaid balance is above zero", %{admin: admin} do
      stopped = "[data-role=agent-usage-stopped]"

      for notice <- [nil, "reload_card_declined"],
          {left, shown?} <- [{18_200, false}, {0, true}] do
        prepaid!(
          %{refusal: %{code: :out_of_credits, notice: notice}},
          %{@prepaid | "balance_millicredits" => left}
        )

        view = open!(admin, "/admin")
        assert {notice, left, has_element?(view, stopped)} == {notice, left, shown?}
      end

      # Not enough for the next call is something else: it can stand beside credits.
      prepaid!(%{refusal: %{code: :insufficient_credits_for_estimate, notice: nil}})
      assert text(open!(admin, "/admin"), stopped) =~ "Not enough Burrow credits"
    end

    # Mutant: the refusal read after the balance -> red.
    test "the balance is the newer of the two: the refusal is read first" do
      prepaid!(%{refusal: %{code: :out_of_credits, notice: nil}}, fn ->
        GatewayStub.set(%{GatewayStub.state() | refusal: %{code: :monthly_cap_reached}})
        @prepaid
      end)

      assert %{status: :ok, refusal: %{code: :out_of_credits}} = AgentUsagePanel.load()
    end

    # Mutants: always, never, or the page waits for the answer -> red.
    test "the panel looks again later, only while the last check says unpaid",
         %{admin: admin} do
      test = self()

      cloud!(fn conn ->
        send(test, {:asked, self()})

        receive do
          :fail -> :ok
        after
          3_000 -> send(test, :nobody_answered)
        end

        Plug.Conn.send_resp(conn, 500, "")
      end)

      start_supervised!({CloudLink, poll_ms: 3_600_000})
      assert_receive {:asked, pid}, 5_000
      send(pid, :fail)
      minute_later!()

      # Every page asks when it opens. This one has nothing to look for later.
      prepaid!(%{refusal: %{code: :out_of_credits, notice: nil}})
      open!(admin, "/admin")
      assert_receive {:asked, pid}, 5_000
      send(pid, :fail)
      assert :sys.get_state(CloudLink).recheck == nil
      minute_later!()

      # The answer is still out, and the page is here.
      prepaid!(%{ai_usage_suspended: true})
      view = open!(admin, "/admin")
      assert_receive {:asked, pid}, 5_000
      before = text(view, "#agent-usage")
      assert before =~ "because an invoice is unpaid"
      refute_received :nobody_answered

      # It fails: the page keeps what it had.
      send(pid, :fail)
      assert :sys.get_state(CloudLink).recheck != nil
      assert text(view, "#agent-usage") == before

      # Only a refused call says so: it looks again as well.
      minute_later!()
      prepaid!(%{refusal: %{code: :ai_usage_suspended, notice: nil}})
      open!(admin, "/admin")
      assert_receive {:asked, pid}, 5_000
      send(pid, :fail)
      assert :sys.get_state(CloudLink).recheck != nil
    end

    # Each of `buyers` opened a purchase link. Answers the open pages of two admins, and
    # what sets Burrow Cloud's latest purchase, which goes the whole way here through the
    # stored state.
    defp paying!(buyers) do
      put_config(Platform.Hosting.AgentUsage, [])
      put_config(:burrow_cloud_link, url: "https://cloud.test", token: "t-back")
      GatewayRoute.reset_cache()
      on_exit(fn -> GatewayRoute.reset_cache() end)
      latest = start_supervised!({Agent, fn -> %{id: "p0", state: "credited"} end})

      cloud!(fn conn ->
        if conn.request_path == "/api/installs/v1/link" do
          Req.Test.json(conn, %{
            agent_credits: true,
            gateway: %{base_url: "https://cloud.test/gw", token: "bgw_back-test"},
            credit_purchase: Map.put(Agent.get(latest, & &1), :age_seconds, 1)
          })
        else
          Req.Test.json(conn, %{url: @purchase})
        end
      end)

      start_supervised!({CloudLink, poll_ms: 3_600_000, pace: [{100, 60_000}]})
      _ = :sys.get_state(CloudLink)
      other = Platform.TenancyFixtures.root_admin!()

      pages = [
        open!(hd(buyers), "/admin"),
        open!(other, "/admin"),
        open!(other, "/control/usage")
      ]

      for page <- pages, do: assert(card(page) == {"", ["Add credits"]})
      for buyer <- buyers, do: assert(buyer |> authed() |> buy() |> redirected_to() == @purchase)
      # It has heard of the links before anybody pays.
      _ = :sys.get_state(CloudLink)
      {pages, fn id, state -> Agent.update(latest, fn _ -> %{id: id, state: state} end) end}
    end

    # Every page shows it by itself: nobody comes back, nobody presses anything.
    defp all_show!(pages, card) do
      for page <- pages, do: assert_eventually(fn -> card(page) == card end, 5_000)
    end

    # Mutants: the interval stays the regular one; only the buyer's own page hears -> red.
    test "paid, and then Back instead of the way back: the button goes everywhere", ctx do
      {pages, next!} = paying!([ctx.admin])
      next!.("p1", "confirming")
      all_show!(pages, {@waiting, []})
      next!.("p1", "credited")
      all_show!(pages, {"", ["Add credits"]})
    end

    # Mutant: the first credited purchase ends the looking -> red.
    test "two pay, each on their own page: the second payment is noticed too", ctx do
      {pages, next!} = paying!([ctx.admin, Platform.TenancyFixtures.root_admin!()])
      next!.("p1", "confirming")
      all_show!(pages, {@waiting, []})
      next!.("p1", "credited")
      all_show!(pages, {"", ["Add credits"]})
      next!.("p2", "confirming")
      all_show!(pages, {@waiting, []})
    end

    # Mutant: a failed purchase ends the looking -> red.
    test "a declined card, and then another try on the same page", ctx do
      {pages, next!} = paying!([ctx.admin])
      next!.("p1", "failed")
      all_show!(pages, {@failed, ["Add credits"]})
      next!.("p2", "confirming")
      all_show!(pages, {@waiting, []})
    end

    # Mutant: each page asks for itself -> red.
    test "ten pages that open at once ask once", %{admin: admin} do
      prepaid!(%{})
      cloud!(fn conn -> Req.Test.json(conn, %{agent_credits: false}) end)
      start_supervised!({CloudLink, poll_ms: 3_600_000})
      _ = :sys.get_state(CloudLink)
      assert_received {:cloud, _, _}

      for path <- ["/admin", "/control/usage"] do
        # Within 10 seconds of the last look nobody asks.
        open!(admin, path)
        _ = :sys.get_state(CloudLink)
        refute_received {:cloud, _, _}

        minute_later!()
        for _ <- 1..10, do: open!(admin, path)
        _ = :sys.get_state(CloudLink)
        assert_received {:cloud, "/api/installs/v1/link", _}
        refute_received {:cloud, _, _}
      end
    end

    test "without Burrow Cloud nobody is asked, whoever opens what", %{admin: admin} do
      unlink!()
      put_config(:burrow_cloud_link, [])
      assert CloudLink.start_link() == :ignore
      for path <- ["/admin", "/control/usage"], do: open!(admin, path)
      assert {:error, :not_linked} = CloudLink.purchase_url("/admin")
      :ok = CloudLink.refresh_async()
      refute_receive {:cloud, _, _}, 200
    end

    test "a page that is seen again looks again, once in five seconds", %{admin: admin} do
      link!(@off)
      cloud!(fn conn -> Req.Test.json(conn, %{agent_credits: false}) end)
      start_supervised!({CloudLink, poll_ms: 3_600_000})
      _ = :sys.get_state(CloudLink)
      view = open!(admin, "/admin")
      assert_received {:cloud, "/api/installs/v1/link", _}
      minute_later!()
      hook = element(view, "#credits-card")
      render_hook(hook, "credits_visible", %{})
      assert_receive {:cloud, "/api/installs/v1/link", _}, 5_000
      render_hook(hook, "credits_visible", %{})
      refute_receive {:cloud, "/api/installs/v1/link", _}, 200
    end

    # T14. Mutant: a dollar amount in any state -> red.
    test "no amount and no dollar sign in any state", %{admin: admin} do
      for base <- [@off, %{}],
          state <- [nil | ~w(open confirming unresolved credited failed closed)a],
          age <- [0, 60],
          error <- ["", "?credits=sales_off", "?credits=not_linked", "?credits=unreachable"] do
        overrides =
          Map.merge(base, %{
            support_contact: @contact,
            credit_purchase: state && purchase(state, age)
          })

        if base == @off, do: link!(overrides), else: prepaid!(overrides)
        view = open!(admin, "/admin" <> error)
        refute text(view, "#agent-usage") =~ "$"
        {line, _} = card(view)
        refute line =~ ~r/\d/
      end
    end
  end

  # ── The usage page ─────────────────────────────────────────────────────

  describe "the usage page" do
    # T12. Mutant: the button beside a settling payment -> red.
    test "the same button and lines under the balance", %{admin: admin, member: member} do
      prepaid!(%{})
      view = open!(admin, "/control/usage")
      assert card(view) == {"", ["Add credits"]}
      assert text(view, "[data-role=credits-figure]") == "18.20 credits left"

      news!(%{credit_purchase: purchase(:confirming)})
      render_async(view)
      assert card(view) == {@waiting, []}
      assert text(view, "[data-role=credits-figure]") == "18.20 credits left"
      assert has_element?(view, "#credits-updated")

      refute card?(open!(member, "/control/usage"))
    end

    test "a read that fails while a payment settles keeps the figure", %{admin: admin} do
      prepaid!(%{})
      view = open!(admin, "/control/usage")

      Req.Test.stub(Platform.Hosting.AgentUsage, &Plug.Conn.send_resp(&1, 500, ""))
      news!(%{credit_purchase: purchase(:credited)})
      render_async(view)
      assert text(view, "[data-role=credits-figure]") == "18.20 credits left"
    end

    test "its button leads back to it", %{admin: admin} do
      prepaid!(%{})
      html = admin |> open!("/control/usage") |> element("[data-role=credits-buy]") |> render()
      assert html =~ URI.encode_www_form("/hosting/credits/returned?to=%2Fcontrol%2Fusage")
    end
  end

  # ── Who and where ──────────────────────────────────────────────────────

  test "the vendor's support user sees how a payment goes and no button", %{admin: admin} do
    link!(@off)
    vendor = admin |> Ecto.Changeset.change(support_vendor: true) |> Repo.update!()
    socket = %Phoenix.LiveView.Socket{}

    socket =
      Phoenix.Component.assign(socket, current_user_record: vendor, store_app: false)
      |> then(&%{&1 | private: Map.put(&1.private, :lifecycle, %Phoenix.LiveView.Lifecycle{})})
      |> PlatformWeb.CreditsBuying.init(%{}, "/admin")

    refute socket.assigns.buying.offer?
  end

  describe "in the iPhone and Android apps" do
    # T15. Mutants: the app not asked; one surface not asking; the link before the
    # page has connected -> red.
    test "nothing offers to buy, and a payment made elsewhere still shows", %{admin: admin} do
      link!(@off)
      view = open!(admin, "/admin", true)
      assert card(view) == {"", []}
      refute text(view, "#agent-usage") =~ "Buy"
      refute has_element?(view, "#credits-card h4")

      news!(%{credit_purchase: purchase(:confirming)})
      assert card(view) == {@waiting, []}
      news!(%{credit_purchase: purchase(:failed)})
      assert card(view) == {@failed, []}
      news!(%{credit_purchase: purchase(:unresolved), support_contact: @contact})
      assert card(view) == {@no_answer, ["Contact support", "Check again"]}

      prepaid!(%{})
      assert card(open!(admin, "/admin", true)) == {"", []}
      assert card(open!(admin, "/control/usage", true)) == {"", []}
    end

    test "no link before the page has connected, or from a page that doesn't say", %{admin: admin} do
      prepaid!(%{})

      for path <- ["/admin", "/control/usage"] do
        html = admin |> authed() |> get(path) |> html_response(200)
        assert html =~ "credits-card-status"
        refute html =~ "Add credits"
      end

      {:ok, view, _} = live(authed(admin), "/admin")
      assert card(view) == {"", []}
    end

    test "with the switch on they offer it like a browser", %{admin: admin} do
      put_config(:credits_buy_in_phone_apps, true)
      prepaid!(%{})
      assert card(open!(admin, "/admin", true)) == {"", ["Add credits"]}
    end
  end

  describe "the other places that name it" do
    # What a chat page opened now keeps (`PlatformWeb.CreditsOffer`).
    defp page_value(viewer, store_app) do
      socket = %Phoenix.LiveView.Socket{
        private: %{live_temp: %{}, lifecycle: %Phoenix.LiveView.Lifecycle{}}
      }

      socket
      |> Phoenix.Component.assign(
        current_user_record: viewer,
        root_admin?: Platform.Tenancy.root_admin?(viewer),
        store_app: store_app
      )
      |> PlatformWeb.CreditsOffer.attach()
      |> then(& &1.assigns.offer_credits)
    end

    defp refused_row(viewer, store_app) do
      msg = %{
        id: Ecto.UUID.generate(),
        metadata: %{"kind" => "reply_failure", "cause" => "out_of_credits", "agent_id" => nil}
      }

      render_component(&PlatformWeb.Components.ReplyFailureRow.row/1,
        msg: msg,
        viewer_user_id: viewer.id,
        offer_credits: page_value(viewer, store_app)
      )
    end

    # Mutant: chat not asking offer_buy? -> red.
    test "chat: Add credits opens the panel, for an admin in a browser", ctx do
      prepaid!(%{})
      html = refused_row(ctx.admin, false)
      assert html =~ "Add credits"
      assert html =~ ~s(href="/admin#agent-usage")
      refute html =~ "install-status page"

      for html <- [
            refused_row(ctx.admin, true),
            refused_row(ctx.admin, nil),
            refused_row(ctx.member, false)
          ],
          do: refute(html =~ "Add credits")
    end

    # Mutant: the picker not asking offer_buy? -> red.
    test "the picker: beside the out-of-credits line, where it is offered" do
      alias PlatformWeb.ControlCenter.{CharacterWays, MeteredPicker}

      picker = %{
        MeteredPicker.loading(true, true)
        | status: :none,
          usage: %{"mode" => "prepaid", "balance_millicredits" => 0}
      }

      for render <- [
            &render_component(fn a -> MeteredPicker.form(a) end, picker: &1),
            &render_component(fn a -> CharacterWays.model_choices(a) end,
              id: "m",
              picker: &1,
              retry: "r"
            )
          ] do
        assert render.(%{picker | status: :failed}) =~ "picker-add-credits"
        refute render.(%{picker | status: :failed, offer_credits?: false}) =~ "Add credits"

        refute render.(%{picker | status: :failed, usage: @prepaid}) =~ "Add credits"
      end
    end
  end
end
