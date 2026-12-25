defmodule PlatformWeb.CreditsOfferTest do
  @moduledoc """
  "Add credits" on pages that are already open (task 01a29583 stage 7): it goes when
  somebody else pays and comes back when that payment fails, without a reload, in chat,
  in the New agent dialog and in a meeting. Many lines in a chat cost no more database
  queries than one.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AgentUsageFixtures, only: [link!: 2, unlink!: 0]

  alias Platform.AgentHost.Reconciler
  alias Platform.{Chat, Meetings, Repo}
  alias Platform.Hosting.AgentUsage.GatewayStub
  alias Platform.Hosting.GatewayRoute
  alias Platform.Meetings.ServiceState
  alias Platform.Meetings.State, as: MeetingState

  @empty %{"mode" => "prepaid", "balance_millicredits" => 0}
  @topic_owner Platform.PubSub

  setup context do
    Req.Test.set_req_test_to_shared(context)
    link!(%{}, @empty)
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "Off #{n}", slug: "off-#{n}", kind: "channel"})
    %{admin: Platform.TenancyFixtures.root_admin!(), space: space}
  end

  defp news!(changes) do
    GatewayStub.set(Map.merge(GatewayStub.state(), changes))
    GatewayRoute.broadcast()
  end

  defp payment(state),
    do: %{credit_purchase: %{id: "p1", state: state, since: DateTime.utc_now()}}

  defp open!(user, path, store_app \\ false) do
    {:ok, view, _html} =
      build_conn()
      |> init_test_session(current_user_id: user.id)
      |> put_connect_params(%{"store_app" => store_app})
      |> live(path)

    view
  end

  # Another admin's payment, as this page hears of it, in both directions.
  defp follows!(offered?, settle \\ fn -> :ok end) do
    check = fn expected, at ->
      settle.()
      assert {at, offered?.()} == {at, expected}
    end

    check.(true, :opened)

    for state <- [:confirming, :unresolved] do
      news!(payment(state))
      check.(false, state)
      news!(payment(:failed))
      check.(true, {:failed_after, state})
    end

    news!(%{ai_usage_suspended: true})
    check.(false, :suspended)
  end

  # ── Chat ───────────────────────────────────────────────────────────────

  # `count` lines of as many agents. "plain" is an ordinary message.
  defp refusals!(space, count, cause \\ "out_of_credits") do
    n = System.unique_integer([:positive])

    {:ok, from} =
      Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: Ecto.UUID.generate(),
        display_name: "Sender #{n}",
        joined_at: DateTime.utc_now()
      })

    for _ <- 1..count//1 do
      i = System.unique_integer([:positive])

      agent =
        Repo.insert!(
          Platform.Agents.Agent.changeset(%Platform.Agents.Agent{}, %{
            slug: "off-#{i}",
            name: "Off #{i}",
            status: "active"
          })
        )

      {:ok, _} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: from.id,
          content_type: if(cause == "plain", do: "text", else: "system"),
          content: "x",
          metadata:
            if(cause == "plain",
              do: %{},
              else: %{"kind" => "reply_failure", "cause" => cause, "agent_id" => agent.id}
            )
        })
    end
  end

  @line "[data-role=usage-refusal-action]"
  @shown "#chat-message-scroller[data-offer-credits=true] #{@line}"

  # Mutants: the page doesn't hear the news; the lines don't read its value -> red.
  test "chat: the lines that are there follow the payment", %{admin: admin, space: space} do
    refusals!(space, 3)
    view = open!(admin, ~p"/chat/#{space.slug}")

    count = fn selector ->
      view |> render() |> LazyHTML.from_document() |> LazyHTML.query(selector) |> Enum.count()
    end

    assert count.(@line) == 3

    # Hidden, not only unmarked: the class that shows it needs the page's yes.
    [class | _] =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query(@line)
      |> LazyHTML.attribute("class")

    assert class =~ "hidden in-data-[offer-credits=true]:inline-flex"
    follows!(fn -> count.(@shown) == 3 end)
  end

  # Mutants: the agent looked up per line; the admin looked up per line -> red.
  test "chat: many such lines cost as many queries as few", %{admin: admin} do
    # All with 25 messages, and all there from the start: the page reads more than its
    # own chat. One line at each end, because the page may read its messages in two parts.
    [few, all] =
      for between <- ["plain", "out_of_credits"] do
        n = System.unique_integer([:positive])
        {:ok, space} = Chat.create_space(%{name: "Q #{n}", slug: "q-#{n}", kind: "channel"})
        refusals!(space, 1)
        refusals!(space, 23, between)
        refusals!(space, 1)
        space
      end

    # Each once before: what is read once and kept, and where a person has read up to.
    _ = {queries(admin, few, 2), queries(admin, all, 25)}
    {few, few_news} = queries(admin, few, 2)
    {many, many_news} = queries(admin, all, 25)

    # What one page asks more than the other, so that a failure names it.
    assert {many -- few, few -- many} == {[], []}
    assert {many_news -- few_news, few_news -- many_news} == {[], []}
  end

  # The queries of a page: to open `space`, which has `lines` such lines, and for one
  # piece of news.
  defp queries(user, space, lines) do
    test = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:platform, :repo, :query],
      fn _event, _times, meta, _config ->
        send(test, {:query, self(), meta.source, meta.query})
      end,
      nil
    )

    view = open!(user, ~p"/chat/#{space.slug}")

    assert view |> render() |> String.split("data-role=\"usage-refusal-line\"") |> length() ==
             lines + 1

    opened = drain(view.pid, [])
    news!(payment(:open))
    _ = render(view)
    news = drain(view.pid, [])
    :telemetry.detach(id)
    GenServer.stop(view.pid)
    {opened, news}
  end

  defp drain(pid, acc) do
    receive do
      {:query, ^pid, source, query} -> drain(pid, [{source, query} | acc])
      {:query, _other, _source, _query} -> drain(pid, acc)
    after
      0 -> acc
    end
  end

  defp member! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "off-#{n}@example.com",
        name: "Off #{n}",
        oidc_sub: "oidc-off-#{n}"
      })

    %Platform.Tenancy.OrgMembership{}
    |> Platform.Tenancy.OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  # Mutant: subscribed whoever looks, or without Burrow Cloud -> red.
  test "chat: who can never be offered it hears nothing and gets no button", ctx do
    refusals!(ctx.space, 1)
    path = ~p"/chat/#{ctx.space.slug}"
    topics = fn view -> Registry.keys(@topic_owner, view.pid) end
    assert "hosting:entitlement" in topics.(open!(ctx.admin, path))
    member = member!()

    for {user, store_app} <- [{ctx.admin, true}, {ctx.admin, nil}, {member, false}] do
      view = open!(user, path, store_app)
      refute "hosting:entitlement" in topics.(view)
      assert has_element?(view, "[data-role=usage-refusal-line]")
      refute has_element?(view, @line)
    end

    unlink!()
    refute "hosting:entitlement" in topics.(open!(ctx.admin, path))
  end

  # ── New agent dialog ───────────────────────────────────────────────────

  defp one_maker! do
    [model | _] = Platform.AgentUsageFixtures.models_body()["models"]
    other = Map.merge(model, %{"model" => "fake-other", "is_default" => false})

    Req.Test.stub(Platform.Hosting.AgentUsage, fn conn ->
      if String.ends_with?(conn.request_path, "/models"),
        do: Req.Test.json(conn, %{"models" => [model, other]}),
        else: Req.Test.json(conn, @empty)
    end)
  end

  # Mutant: the dialog doesn't hear the news -> red.
  test "the New agent dialog follows the payment; the name and the model stay", ctx do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-offer")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})
    one_maker!()
    view = open!(ctx.admin, "/control")
    view |> element("#add-agent-btn-sidebar") |> render_click()
    view |> element("#ba-advanced") |> render_click()
    view |> element("#choose-native") |> render_click()
    _ = render_async(view, 2_000)
    form = "#native-agent-form"
    # The form says so itself, also with one maker: without that, news would undo it.
    chosen = %{"name" => "Typed", "model" => "fake-other"}
    view |> form(form, %{"native" => chosen}) |> render_change()

    follows!(
      fn -> has_element?(view, "#{form} [data-role=picker-add-credits]") end,
      fn -> render_async(view, 2_000) end
    )

    assert has_element?(view, "#native-agent-name[value=Typed]")
    assert has_element?(view, "#{form} input[value=fake-other][checked]")
  end

  # ── Meeting ────────────────────────────────────────────────────────────

  # Mutant: the notice isn't drawn again -> red.
  test "a meeting's notice follows the payment", %{admin: admin, space: space} do
    saved =
      for key <- [:livekit, :meetings_rendered], do: {key, Application.fetch_env(:platform, key)}

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    Application.put_env(:platform, :meetings_rendered, %{
      transcription: "on",
      stt_primary: "local"
    })

    Platform.Meetings.Readiness.Cache.clear()

    on_exit(fn ->
      for {key, value} <- saved do
        case value do
          {:ok, v} -> Application.put_env(:platform, key, v)
          :error -> Application.delete_env(:platform, key)
        end
      end

      Platform.Meetings.Readiness.Cache.clear()
    end)

    {:ok, room} = Meetings.ensure_room(space.id)

    on_exit(fn ->
      ServiceState.reset(room.id)
      MeetingState.broadcast_left(admin.id)
    end)

    view = open!(admin, ~p"/chat/#{space.slug}")
    render_click(view, "meeting_join", %{})
    :ok = ServiceState.stt_refused(:out_of_credits, %{action: "buy_agent_credits"})

    follows!(fn ->
      has_element?(view, "[data-role=meeting-service-notice-action]", "Add credits")
    end)

    # The line itself stays: transcription is still stopped.
    assert render(view) =~ "Transcription stopped: this install is out of Burrow credits."
  end
end
