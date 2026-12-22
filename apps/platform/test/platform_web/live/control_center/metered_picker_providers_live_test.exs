defmodule PlatformWeb.ControlCenter.MeteredPickerProvidersLiveTest do
  @moduledoc """
  Provider groups in the New agent dialog's Model picker (task 01a22e45
  stage 4; canvas 01a22e47, an addendum to step 3's canvas 01a22e27).

  The gateway's `/models` is a `Req.Test` stub
  (`Platform.AgentUsageFixtures.link!/2`, then re-stubbed with the body
  under test). The agent host is this test process.

  Mutants these name:

    * show headings with one provider -> "a single provider renders no
      group heading" goes red;
    * name the harness on a card -> "the picker never names the harness"
      goes red;
    * drop ", typical" from OpenRouter cards -> "OpenRouter prices say
      typical" goes red;
    * return a price hint for Google -> "Google's cards and the price list name
      no price" goes red;
    * preselect the first Google model -> "Google's group comes after Anthropic
      and changes no default" goes red;
    * skip `AgentUsage.harness_for/1` in the offer -> "with no agent host that
      can run them, Google's models are nowhere" goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import Platform.AgentUsageFixtures,
    only: [gemini_models_body: 0, link!: 2, models_body: 0]

  alias Platform.Accounts.User
  alias Platform.AgentHost.Reconciler
  alias Platform.Hosting.AgentUsage
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @balance %{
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
        email: "metered-groups-#{role}-#{n}@example.com",
        name: "Metered groups #{role} #{n}",
        oidc_sub: "oidc-metered-groups-#{role}-#{n}"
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

  setup context do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a22e45-s4")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    previous_cap = Application.get_env(:platform, :agent_picker_models_per_group)
    Application.delete_env(:platform, :agent_picker_models_per_group)

    on_exit(fn ->
      if previous_cap,
        do: Application.put_env(:platform, :agent_picker_models_per_group, previous_cap),
        else: Application.delete_env(:platform, :agent_picker_models_per_group)
    end)

    hello = %{"profile" => "contained", "features" => context[:host_features] || []}
    :ok = Reconciler.host_joined(self(), hello)
    %{admin: user!("admin")}
  end

  defp gpt(model, label, position, extra \\ %{}) do
    Map.merge(
      %{
        "provider" => "openai",
        "provider_label" => "OpenAI",
        "wire" => "openai_responses",
        "lab" => nil,
        "typical" => false,
        "model" => model,
        "label" => label,
        "good_for" => "Everyday chat",
        "is_default" => false,
        "position" => position,
        "short_reply_charged_micros" => "200000",
        "price_per_million_micros" => %{"input_token" => "1250000", "output_token" => "5000000"}
      },
      extra
    )
  end

  defp lab(model, lab, label, position) do
    %{
      "provider" => "openrouter",
      "provider_label" => "OpenRouter",
      "wire" => "openai_responses",
      "lab" => lab,
      "typical" => true,
      "model" => model,
      "label" => label,
      "good_for" => "Longer, harder work",
      "is_default" => false,
      "position" => position,
      "short_reply_charged_micros" => "100000",
      "price_per_million_micros" => %{"input_token" => "625000", "output_token" => "2500000"}
    }
  end

  # Three providers, served out of the fixed order on purpose: OpenRouter
  # (4 models, over the default cap of 3), then OpenAI (2), then Anthropic
  # (step 3's 2). Plus a duplicate and a wire core has no harness for.
  defp three_providers_body do
    anthropic = models_body()["models"]

    openrouter = [
      lab("labd/model-d", "Labd", "Model D", 4),
      lab("laba/model-a", "Laba", "Model A", 1),
      lab("labb/model-b", "Labb", "Model B", 2),
      lab("labc/model-c", "Labc", "Model C", 3)
    ]

    openai = [gpt("fake-gpt", "Fake GPT", 1), gpt("fake-gpt-big", "Fake GPT Big", 2)]

    weird = %{
      "provider" => "elsewhere",
      "provider_label" => "Elsewhere",
      "wire" => "carrier_pigeon",
      "model" => "fake-weird",
      "label" => "Fake Weird",
      "short_reply_charged_micros" => "1",
      "price_per_million_micros" => %{}
    }

    %{
      "default_model" => "fake-claude",
      "models" => openrouter ++ openai ++ anthropic ++ [hd(openai), weird]
    }
  end

  defp stub_models!(body) do
    link!(%{}, @balance)
    test_pid = self()

    Req.Test.stub(AgentUsage, fn conn ->
      send(test_pid, {:gateway_get, conn.request_path})

      case conn.request_path do
        "/api/gateway/v1/models" -> Req.Test.json(conn, body)
        "/api/gateway/v1/balance" -> Req.Test.json(conn, @balance)
        "/api/gateway/v1/usage" -> Req.Test.json(conn, %{"by_agent" => []})
        _ -> Plug.Conn.send_resp(conn, 404, "")
      end
    end)
  end

  defp open_native(conn, user) do
    {:ok, view, _html} = live(as(conn, user), ~p"/control")
    view |> element("#add-agent-btn-sidebar") |> render_click()
    view |> element("#ba-advanced") |> render_click()
    view |> element("#choose-native") |> render_click()
    _ = render_async(view)
    view
  end

  defp form_html(view), do: view |> element("#native-agent-form") |> render()

  defp doc(view), do: view |> form_html() |> LazyHTML.from_fragment()

  defp texts(doc, selector) do
    doc
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp card_models(doc, selector \\ "[data-role=model-card]") do
    doc |> LazyHTML.query(selector) |> LazyHTML.attribute("data-model")
  end

  describe "one provider" do
    test "a single provider renders no group heading", %{conn: conn, admin: admin} do
      stub_models!(models_body())
      view = open_native(conn, admin)
      doc = doc(view)

      assert texts(doc, "legend") == ["Model"]
      assert texts(doc, "[data-role=group-heading]") == []
      refute has_element?(view, "[data-role=model-groups]")
      refute has_element?(view, "[data-role=show-all]")
      # Step 3's picker: one radiogroup fieldset, every model, no OpenRouter copy.
      assert has_element?(
               view,
               ~s{fieldset[role=radiogroup][aria-labelledby=metered-model-label]}
             )

      assert card_models(doc) == ["fake-claude", "fake-claude-big"]
      refute form_html(view) =~ "OpenRouter"
      refute has_element?(view, "[data-role=openrouter-prices]")
      refute has_element?(view, "#native-agent-form[phx-change]")
    end

    # burrow-cloud main 8150580a (`Gateway.Models.entry/4`) lists only
    # providers with a Messages adapter and sends exactly these keys: no
    # provider_label, wire, lab or typical. Core may merge before the gateway
    # side of this task, so the picker must stay step 3's against that answer.
    test "a gateway that predates providers (8150580a's /models keys) gets step 3's picker",
         %{conn: conn, admin: admin} do
      row = fn model, label, default?, position ->
        %{
          "provider" => "anthropic",
          "model" => model,
          "label" => label,
          "good_for" => "Everyday chat",
          "is_default" => default?,
          "position" => position,
          "short_reply_input_tokens" => 400,
          "short_reply_output_tokens" => 100,
          "short_reply_charged_micros" => "3375",
          "micros_per_credit" => 1000,
          "price_per_million_micros" => %{
            "input_token" => "3750000",
            "output_token" => "18750000"
          }
        }
      end

      stub_models!(%{
        "default_model" => "fake-claude",
        "models" => [
          row.("fake-claude", "Fake Claude", true, 1),
          row.("fake-claude-big", "Fake Claude Big", false, 2)
        ]
      })

      view = open_native(conn, admin)
      doc = doc(view)

      assert texts(doc, "legend") == ["Model"]
      assert texts(doc, "[data-role=group-heading]") == []
      refute has_element?(view, "[data-role=model-groups]")
      refute has_element?(view, "[data-role=show-all]")

      assert has_element?(
               view,
               ~s{fieldset[role=radiogroup][aria-labelledby=metered-model-label]}
             )

      assert card_models(doc) == ["fake-claude", "fake-claude-big"]
      assert has_element?(view, ~s{input[name="native[model]"][value="fake-claude"][checked]})
      refute form_html(view) =~ "OpenRouter"
    end
  end

  describe "three providers" do
    test "three nested fieldsets in the fixed order, inside one Model fieldset", %{
      conn: conn,
      admin: admin
    } do
      stub_models!(three_providers_body())
      view = open_native(conn, admin)
      doc = doc(view)

      assert texts(doc, "[data-role=model-groups] > legend") == ["Model"]

      assert texts(doc, "[data-role=model-group] > legend") ==
               ["Anthropic", "OpenAI", "Other labs, via OpenRouter"]

      assert doc
             |> LazyHTML.query("[data-role=model-group]")
             |> LazyHTML.attribute("data-provider") ==
               ["anthropic", "openai", "openrouter"]

      # Nested fieldsets give the groups; no radiogroup role around them.
      refute has_element?(view, "#native-agent-form [role=radiogroup]")

      # One set of radios across every group.
      names = doc |> LazyHTML.query("input[type=radio]") |> LazyHTML.attribute("name")
      assert names != [] and Enum.uniq(names) == ["native[model]"]
    end

    test "the default is pre-selected inside its own group and does not move it", %{
      conn: conn,
      admin: admin
    } do
      body = three_providers_body()

      models =
        Enum.map(body["models"], fn m ->
          Map.put(m, "is_default", m["model"] == "fake-gpt-big")
        end)

      stub_models!(%{body | "models" => models})
      view = open_native(conn, admin)
      doc = doc(view)

      assert texts(doc, "[data-role=model-group] > legend") ==
               ["Anthropic", "OpenAI", "Other labs, via OpenRouter"]

      assert has_element?(
               view,
               ~s{[data-role=model-group][data-provider=openai] input[value=fake-gpt-big][checked]}
             )

      assert card_models(doc, "[data-provider=openai] [data-role=model-card]") ==
               ["fake-gpt", "fake-gpt-big"]

      assert doc |> LazyHTML.query("input[type=radio][checked]") |> Enum.count() == 1
    end

    test "each model is listed once; a wire with no harness is not listed", %{
      conn: conn,
      admin: admin
    } do
      stub_models!(three_providers_body())
      view = open_native(conn, admin)
      models = card_models(doc(view))

      assert Enum.frequencies(models)["fake-gpt"] == 1
      assert models == Enum.uniq(models)
      refute "fake-weird" in models
      refute form_html(view) =~ "Elsewhere"
    end

    test "OpenRouter cards name the lab first and are described as via OpenRouter", %{
      conn: conn,
      admin: admin
    } do
      stub_models!(three_providers_body())
      view = open_native(conn, admin)
      doc = doc(view)

      assert texts(doc, "[data-provider=openrouter] [data-role=model-name]") ==
               ["Laba Model A", "Labb Model B", "Labc Model C"]

      assert texts(doc, "[data-provider=openai] [data-role=model-name]") ==
               ["Fake GPT", "Fake GPT Big"]

      for input <- LazyHTML.query(doc, "[data-provider=openrouter] input[type=radio]") do
        assert LazyHTML.attribute(input, "aria-describedby") == ["metered-via-openrouter"]
      end

      assert texts(doc, "#metered-via-openrouter.sr-only") == ["via OpenRouter"]

      # Direct-provider cards carry no such description.
      assert doc
             |> LazyHTML.query("[data-provider=openai] input[aria-describedby]")
             |> Enum.count() == 0
    end

    test "OpenRouter prices say typical", %{conn: conn, admin: admin} do
      stub_models!(three_providers_body())
      view = open_native(conn, admin)
      html = form_html(view)
      doc = LazyHTML.from_fragment(html)

      assert html =~ "about $0.10 a short reply, typical"

      assert doc
             |> LazyHTML.query(~s{input[value="laba/model-a"]})
             |> LazyHTML.attribute("aria-label") ==
               ["Laba Model A, about $0.10 a short reply, typical"]

      # Direct providers are never "typical".
      assert html =~ "about $0.20 a short reply"
      refute html =~ "about $0.20 a short reply, typical"

      assert texts(doc, "[data-role=openrouter-prices]") == [
               "Prices for these models vary with how each call is routed. These are typical. You're charged what each call actually costs."
             ]
    end

    test "the picker never names the harness", %{conn: conn, admin: admin} do
      stub_models!(three_providers_body())
      view = open_native(conn, admin)
      html = form_html(view)

      for word <- ["Codex", "codex", "Claude Code", "claude_code", "Harness", "harness"],
          do: refute(html =~ word, word)
    end

    test "unchanged copy: the cost note, the limit sentence and the own-login link", %{
      conn: conn,
      admin: admin
    } do
      stub_models!(three_providers_body())
      view = open_native(conn, admin)
      html = form_html(view)

      assert html =~ "Long conversations and tool use cost more per reply."
      assert has_element?(view, "[data-role=limit-sentence]")

      assert has_element?(
               view,
               "[data-role=own-login-link]",
               "Use your own model subscription instead"
             )

      refute html =~ "search"
      refute html =~ "<img"
    end
  end

  # What a hosted install is offered: Anthropic's models and Google's three.
  defp anthropic_and_google do
    body = gemini_models_body()
    %{body | "models" => Enum.filter(body["models"], &(&1["provider"] in ~w(anthropic google)))}
  end

  @gemini ["gemini-helium", "gemini-4-neon", "gemini-4-carbon"]

  describe "Google's models (task 01a29ad3)" do
    @describetag host_features: ["claude_login", "gemini_wire"]

    test "Google's group comes after Anthropic and changes no default", %{
      conn: conn,
      admin: admin
    } do
      body = anthropic_and_google()
      # Served first on purpose: neither the order nor the default follows it.
      stub_models!(%{body | "models" => Enum.reverse(body["models"])})
      view = open_native(conn, admin)
      doc = doc(view)

      assert texts(doc, "[data-role=model-groups] > legend") == ["Model"]
      assert texts(doc, "[data-role=model-group] > legend") == ["Anthropic", "Google"]

      assert doc |> LazyHTML.query("input[type=radio][checked]") |> LazyHTML.attribute("value") ==
               ["fake-claude"]

      cards = "[data-role=model-group][data-provider=google] [data-role=model-card]"
      assert Enum.sort(card_models(doc, cards)) == Enum.sort(@gemini)

      assert Enum.sort(texts(doc, "[data-provider=google] [data-role=model-name]")) ==
               ["Gemini 4 Carbon", "Gemini 4 Neon", "Gemini Helium"]

      # Three fit the group: nothing is hidden behind a button.
      refute has_element?(view, "[data-role=show-all]")
      refute form_html(view) =~ ~r/harness|endpoint|openai.compatible/i
    end

    test "between OpenAI and the other labs, under Google with no provider_label", %{
      conn: conn,
      admin: admin
    } do
      Application.put_env(:platform, :agent_picker_models_per_group, 2)
      body = gemini_models_body()

      stub_models!(%{
        body
        | "models" => Enum.map(body["models"], &Map.delete(&1, "provider_label"))
      })

      view = open_native(conn, admin)
      doc = doc(view)

      assert texts(doc, "[data-role=model-group] > legend") ==
               ["Anthropic", "OpenAI", "Google", "Other labs, via OpenRouter"]

      assert texts(doc, "[data-role=show-all]") == ["Show all 3 Google models"]
    end

    test "Google's cards and the price list name no price", %{conn: conn, admin: admin} do
      stub_models!(anthropic_and_google())
      doc = conn |> open_native(admin) |> doc()

      card = fn model ->
        doc
        |> LazyHTML.query(~s([data-role=model-card][data-model="#{model}"]))
        |> LazyHTML.to_html()
      end

      # The control: the same render does show a price, for another provider.
      assert card.("fake-claude") =~ "$"
      assert card.("fake-claude") =~ "a short reply"

      for model <- @gemini do
        html = card.(model)
        assert html =~ "Everyday chat"

        for word <- ["$", "short reply", "per million"],
            do: refute(html =~ word, "#{model}: #{word}")
      end

      assert doc
             |> LazyHTML.query(~s(input[value="gemini-4-neon"]))
             |> LazyHTML.attribute("aria-label") ==
               ["Gemini 4 Neon"]

      [prices] = texts(doc, "[data-role=price-disclosure]")
      assert prices =~ "Fake Claude, per million tokens:"
      refute prices =~ "Gemini"
    end

    test "with only Google's models there is no price list at all", %{conn: conn, admin: admin} do
      body = anthropic_and_google()

      stub_models!(%{
        body
        | "models" => Enum.filter(body["models"], &(&1["provider"] == "google"))
      })

      view = open_native(conn, admin)

      assert Enum.sort(card_models(doc(view))) == Enum.sort(@gemini)
      refute has_element?(view, "[data-role=price-disclosure]")
      refute form_html(view) =~ "per million"
    end

    # Connected, but too old to say it can run the wire.
    @tag host_features: ["claude_login"]
    test "with no agent host that can run them, Google's models are nowhere", %{
      conn: conn,
      admin: admin
    } do
      stub_models!(anthropic_and_google())
      view = open_native(conn, admin)

      assert card_models(doc(view)) == ["fake-claude", "fake-claude-big"]
      refute has_element?(view, "[data-role=model-groups]")
      refute form_html(view) =~ ~r/google|gemini/i
    end
  end

  describe "Show all" do
    test "an over-cap group gets its own button after it; activating expands it and focuses the first new model",
         %{conn: conn, admin: admin} do
      stub_models!(three_providers_body())
      view = open_native(conn, admin)
      doc = doc(view)

      # Cap 3, position order; the 4th OpenRouter model is hidden.
      assert card_models(doc, "[data-provider=openrouter] [data-role=model-card]") ==
               ["laba/model-a", "labb/model-b", "labc/model-c"]

      assert texts(doc, "[data-role=show-all]") == ["Show all 4 models from other labs"]
      # A button, not a radio: Tab reaches it, arrow keys do not.
      assert has_element?(
               view,
               ~s{button[type=button][data-role=show-all][data-provider=openrouter]}
             )

      refute has_element?(view, "[data-role=model-group] [data-role=show-all]")

      html = view |> element("[data-role=show-all]") |> render_click()
      doc = LazyHTML.from_fragment(html)

      assert card_models(doc, "[data-provider=openrouter] [data-role=model-card]") ==
               ["laba/model-a", "labb/model-b", "labc/model-c", "labd/model-d"]

      refute has_element?(view, "[data-role=show-all]")

      focused = LazyHTML.query(doc, "input[phx-mounted]")
      assert LazyHTML.attribute(focused, "value") == ["labd/model-d"]
      assert [js] = LazyHTML.attribute(focused, "phx-mounted")
      assert js =~ "focus"
    end

    test "each group's button names its group, at the configured cap", %{
      conn: conn,
      admin: admin
    } do
      Application.put_env(:platform, :agent_picker_models_per_group, 1)
      stub_models!(three_providers_body())
      view = open_native(conn, admin)

      assert texts(doc(view), "[data-role=show-all]") == [
               "Show all 2 Anthropic models",
               "Show all 2 OpenAI models",
               "Show all 4 models from other labs"
             ]

      view |> element(~s{[data-role=show-all][data-provider=openai]}) |> render_click()
      doc = doc(view)

      assert card_models(doc, "[data-provider=openai] [data-role=model-card]") ==
               ["fake-gpt", "fake-gpt-big"]

      # Only that group expanded.
      assert texts(doc, "[data-role=show-all]") == [
               "Show all 2 Anthropic models",
               "Show all 4 models from other labs"
             ]
    end

    test "the chosen model and the typed name survive Show all", %{conn: conn, admin: admin} do
      stub_models!(three_providers_body())
      view = open_native(conn, admin)

      view
      |> element("#native-agent-form")
      |> render_change(%{"native" => %{"name" => "Lab", "model" => "labb/model-b"}})

      view |> element("[data-role=show-all]") |> render_click()

      assert has_element?(view, ~s{input[value="labb/model-b"][checked]})
      refute has_element?(view, ~s{input[value=fake-claude][checked]})
      assert has_element?(view, ~s{#native-agent-name[value=Lab]})
    end
  end
end
