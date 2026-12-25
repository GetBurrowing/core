defmodule PlatformWeb.ControlCenter.ModelListLiveTest do
  @moduledoc """
  The one model list (`MeteredPicker.model_list/1`, task 01a29583 stage 1;
  canvas 01a29f47 rev 3) on its three surfaces: the New agent dialog, the
  builder's model step and a saved agent's connect step. The gateway's
  `/models` answers two makers with four priced models each.

  Mutants these name:

    * render a price on a row again -> "no price in any picker" goes red;
    * a fixed maker order -> "the default's maker leads and its default is
      first and checked" goes red;
    * always show headings -> "one maker shows no heading" goes red;
    * cut a maker at three -> "all four models of a maker are listed" goes
      red.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AgentUsageFixtures, only: [link!: 0, link!: 1]

  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.Character
  alias Platform.Hosting.AgentUsage

  @surfaces [:dialog, :builder, :connect]
  @claudes ["claude-a", "claude-b", "claude-c", "claude-d"]
  @gpts ["gpt-a", "gpt-b", "gpt-c", "gpt-d"]

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a29583-s1")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})
    %{admin: Platform.TenancyFixtures.root_admin!()}
  end

  defp row(id, provider, provider_label, wire, position, default) do
    %{
      "provider" => provider,
      "provider_label" => provider_label,
      "wire" => wire,
      "lab" => nil,
      "typical" => false,
      "model" => id,
      "label" => label(id),
      "good_for" => "Everyday chat",
      "is_default" => id == default,
      "position" => position,
      "short_reply_charged_micros" => "200000",
      "price_per_million_micros" => %{
        "input_token" => "1250000",
        "output_token" => "5000000",
        "cache_write_token" => "4687500",
        "cache_read_token" => "375000"
      }
    }
  end

  defp label(id), do: id |> String.split("-") |> Enum.map_join(" ", &String.capitalize/1)

  # Served with the other maker first and each maker's models backwards, so an
  # order on screen is the list's own.
  defp eight(default) do
    claudes =
      for {id, n} <- Enum.with_index(@claudes, 1),
          do: row(id, "anthropic", "Anthropic", "anthropic_messages", n, default)

    gpts =
      for {id, n} <- Enum.with_index(@gpts, 1),
          do: row(id, "openai", "OpenAI", "openai_responses", n, default)

    Enum.reverse(claudes ++ gpts)
  end

  defp offer!(models, credits_left \\ 18_200, link? \\ true) do
    if link?, do: link!()

    Req.Test.stub(AgentUsage, fn conn ->
      case conn.request_path do
        "/api/gateway/v1/models" ->
          Req.Test.json(conn, %{"models" => models})

        "/api/gateway/v1/balance" ->
          Req.Test.json(conn, %{"mode" => "prepaid", "balance_millicredits" => credits_left})

        "/api/gateway/v1/usage" ->
          Req.Test.json(conn, %{"by_agent" => []})
      end
    end)

    AgentUsage.reset_cache()
  end

  # Opens `surface`'s model step; answers {the form's selector, the list's}.
  # `store_app`: whether the page says it runs in a phone app.
  defp open(surface, user, store_app \\ nil)

  defp open(:dialog, user, store_app) do
    view = control(user, "/control", store_app)
    view |> element("#add-agent-btn-sidebar") |> render_click()
    view |> element("#ba-advanced") |> render_click()
    view |> element("#choose-native") |> render_click()
    _ = render_async(view)
    {view, "#native-agent-form", "#metered-model"}
  end

  defp open(:builder, user, store_app) do
    view = control(user, "/control?create=1&step=name", store_app)
    view |> form("#ba-name-form") |> render_change(%{"n" => "Wren #{unique()}"})
    for _ <- 1..5, do: view |> element("#ba-next") |> render_click()
    view |> form("#ba-life-form", %{"way" => "metered"}) |> render_submit()
    _ = render_async(view)
    {view, "#ba-models", "#ba-model-list"}
  end

  defp open(:connect, user, store_app) do
    {:ok, %{agent: agent}} =
      Character.create(%{Character.new("scout") | n: "Wren #{unique()}"}, user)

    view = control(user, "/control/#{agent.slug}", store_app)
    view |> element("#character-connect-open") |> render_click()
    view |> form("#character-connect-form", %{"way" => "metered"}) |> render_submit()
    _ = render_async(view)
    {view, "#character-connect-model-form", "#character-connect-models"}
  end

  defp control(user, path, store_app) do
    {:ok, view, _html} =
      build_conn()
      |> init_test_session(current_user_id: user.id)
      |> put_connect_params(%{"store_app" => store_app})
      |> live(path)

    view
  end

  defp unique, do: System.unique_integer([:positive])

  defp q(view, selector),
    do: view |> render() |> LazyHTML.from_document() |> LazyHTML.query(selector)

  defp texts(view, selector),
    do: view |> q(selector) |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

  defp values(view, selector), do: view |> q(selector) |> LazyHTML.attribute("value")

  test "no price in any picker", %{admin: admin} do
    models = eight("claude-a")
    offer!(models)

    # Control: every row the gateway sends carries prices.
    for m <- models do
      assert m["short_reply_charged_micros"] == "200000"
      assert m["price_per_million_micros"]["input_token"] == "1250000"
    end

    for surface <- @surfaces do
      {view, form, list} = open(surface, admin)
      html = view |> element(form) |> render()
      # Control: this is the step with the eight models on it.
      assert length(values(view, "#{list} input[type=radio]")) == 8, inspect(surface)

      for word <- [
            "$",
            "short reply",
            "per million",
            "How prices work",
            "cost more",
            "Everyday chat",
            "monthly limit",
            "Raise limit",
            "0.20",
            "1.25"
          ],
          do: refute(html =~ word, "#{surface}: #{word}")

      # A row and its accessible name are the model's name and nothing else.
      names = Enum.map(@claudes ++ @gpts, &label/1)
      assert texts(view, "#{list} label") == names, inspect(surface)
      assert view |> q("#{list} input") |> LazyHTML.attribute("aria-label") == names
    end
  end

  test "the default's maker leads and its default is first and checked", %{admin: admin} do
    for {default, headings, order} <- [
          {"claude-c", ["Anthropic", "OpenAI"],
           ["claude-c", "claude-a", "claude-b", "claude-d"] ++ @gpts},
          {"gpt-b", ["OpenAI", "Anthropic"], ["gpt-b", "gpt-a", "gpt-c", "gpt-d"] ++ @claudes}
        ],
        surface <- @surfaces do
      offer!(eight(default))
      {view, _form, list} = open(surface, admin)
      at = inspect({default, surface})

      assert texts(view, "#{list} [data-role=group-heading]") == headings, at
      assert values(view, "#{list} input[type=radio]") == order, at
      assert values(view, "#{list} input[type=radio][checked]") == [default], at
    end
  end

  # Task 01a29583 stage 4. Mutant: a surface that doesn't ask offer_buy? -> red.
  test "out of credits: Add credits opens the panel, except in a phone app", %{admin: admin} do
    offer!(eight("claude-a"), 0)

    for surface <- @surfaces do
      {view, form, _list} = open(surface, admin, false)
      link = view |> element("#{form} [data-role=picker-add-credits]") |> render()
      assert link =~ "Add credits"
      assert link =~ ~s(href="/admin#agent-usage")

      {view, form, _list} = open(surface, admin, true)
      html = view |> element(form) |> render()
      assert html =~ "Out of Burrow credits.", inspect(surface)
      refute html =~ "Add credits", inspect(surface)
    end

    # A payment is under way: not again.
    link!(%{credit_purchase: %{id: "p1", state: :confirming, since: DateTime.utc_now()}})
    offer!(eight("claude-a"), 0, false)

    for surface <- @surfaces do
      {view, form, _list} = open(surface, admin, false)
      html = view |> element(form) |> render()
      assert html =~ "Out of Burrow credits.", inspect(surface)
      refute html =~ "Add credits", inspect(surface)
    end
  end

  test "one maker shows no heading", %{admin: admin} do
    offer!(Enum.filter(eight("claude-a"), &(&1["provider"] == "anthropic")))

    for surface <- @surfaces do
      {view, _form, list} = open(surface, admin)
      assert values(view, "#{list} input[type=radio]") == @claudes, inspect(surface)
      assert texts(view, "#{list} [data-role=group-heading]") == [], inspect(surface)
      refute has_element?(view, "#{list} [role=group]")
      refute render(element(view, list)) =~ "Anthropic"
    end
  end

  test "all four models of a maker are listed", %{admin: admin} do
    offer!(eight("claude-a"))

    for surface <- @surfaces do
      {view, _form, list} = open(surface, admin)

      for {maker, ids} <- [{"anthropic", @claudes}, {"openai", @gpts}],
          do:
            assert(
              values(view, "#{list} [data-provider=#{maker}] input") == ids,
              inspect({surface, maker})
            )

      refute has_element?(view, "[data-role=show-all]")
    end
  end

  test "a radiogroup labelled Pick a model, its maker headings label groups", %{admin: admin} do
    offer!(eight("claude-a"))

    for surface <- @surfaces do
      {view, _form, list} = open(surface, admin)

      assert has_element?(view, "#{list}[role=radiogroup][aria-labelledby='#{bare(list)}-label']")
      assert texts(view, "#{list}-label") == ["Pick a model"]

      for {maker, heading} <- [{"anthropic", "Anthropic"}, {"openai", "OpenAI"}] do
        id = "#{bare(list)}-#{maker}-heading"
        assert has_element?(view, "#{list} [role=group][aria-labelledby='#{id}']")
        assert texts(view, "##{id}") == [heading]
      end

      # Rows are at least 44 px tall and the list has no scroll area.
      for class <- view |> q("#{list} label") |> LazyHTML.attribute("class"),
          do: assert(class =~ "min-h-11")

      refute view |> element(list) |> render() =~ "overflow"
    end
  end

  defp bare("#" <> id), do: id
end
