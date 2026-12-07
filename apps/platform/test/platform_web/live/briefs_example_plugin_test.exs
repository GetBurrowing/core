defmodule PlatformWeb.BriefsExamplePluginTest do
  @moduledoc """
  The Briefs example plugin (`examples/plugins/briefs`, task 01a249a1 stage
  4), loaded through the REAL loader: a person asks, the page mints a
  background space and seats the agent, the seated agent saves through the
  declared tool `save_brief` (called through `ToolCall.invoke/4` with a real
  runtime row, as `/mcp` would), and the page renders from the record.

  Mutation probes this file is built to kill:

    (a) the page ignoring `{:plugin_tool_outcome, ...}` events: "bad
        arguments show P7 ..." fails (the page stays working);
    (b) the page writing the brief record directly instead of calling
        `save_brief`: "a person's edit goes through save_brief ..." fails
        (an empty summary is stored instead of refused);
    (c) restoring the asked/working-only guard on the page's outcome
        handler (task 01a24e68): "a second save after the ask is done
        renders without a reload" fails (the first summary stays on the
        open page while a reload shows the second).

  NOT async: the plugins directory and the active plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.AgentRuntime
  alias Platform.Chat.AttentionRouter
  alias Platform.CodeModeFixtures
  alias Platform.Federation.ToolCall
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Loader, Spaces, Store}
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  defmodule StubAgentChat do
    def chat(_message, _opts), do: {:ok, %{content: "On it.", model: "stub", usage: %{}}}
  end

  defp member!(org_id) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "briefs-#{n}@example.com",
        name: "Briefs reader #{n}",
        oidc_sub: "briefs-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: org_id, role: "member"})
    |> Repo.insert!()

    user
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(100) && eventually(fun, tries - 1)
    end
  end

  setup %{conn: conn} do
    previous_module = Application.get_env(:platform, :chat_agent_module)
    previous_mode = Application.get_env(:platform, :chat_agent_dispatch_mode)
    Application.put_env(:platform, :chat_agent_module, StubAgentChat)
    Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)

    on_exit(fn ->
      Application.put_env(:platform, :chat_agent_module, previous_module)
      Application.put_env(:platform, :chat_agent_dispatch_mode, previous_mode)
    end)

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), router)

    store =
      Process.whereis(Platform.Chat.ActiveAgentStore) ||
        start_supervised!({Platform.Chat.ActiveAgentStore, []})

    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), store)

    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_example!(root, "briefs")
    assert {:ok, Plugins.Briefs.Extension} = Loader.load(root, "briefs")

    org = Platform.TenancyFixtures.acme_org_id()
    reader = member!(org)

    # The researching agent's runtime is owned by a member (plugin_call is
    # under agents.manage_own, which a guest never holds), default profile.
    agent = CodeModeFixtures.insert_agent!()

    {runtime, _} =
      CodeModeFixtures.insert_runtime!(
        agent,
        AgentRuntime.default_tool_profile(),
        member!(org).id
      )

    %{conn: init_test_session(conn, current_user_id: reader.id), agent: agent, runtime: runtime}
  end

  defp page(conn) do
    {:ok, view, _html} = live(conn, "/m/briefs")
    {view, find_live_child(view, "ext-page-briefs")}
  end

  defp choose(agent),
    do: {:ok, _} = Store.put("briefs", "settings", "agent", %{"agent_id" => agent.id})

  defp ask!(page, topic) do
    page |> form("#briefs-ask", %{"topic" => topic}) |> render_submit()
    {:ok, [%{id: id}]} = Store.list("briefs", "asks")
    id
  end

  defp ask_for!(page, topic) do
    page |> form("#briefs-ask", %{"topic" => topic}) |> render_submit()
    {:ok, asks} = Store.list("briefs", "asks")
    [%{id: id}] = Enum.filter(asks, &(&1.body["topic"] == topic))
    id
  end

  # Every outcome event is broadcast before `plugin_call` returns; a
  # synchronous call to the page's process after it means the page has
  # handled the event, and any record it wrote is in the store.
  defp settle(page) do
    :sys.get_state(page.pid)
    render(page)
  end

  defp plugin_call(runtime, space, args) do
    ToolCall.invoke(
      "plugin_call",
      %{"space_id" => space.id, "plugin" => "briefs", "tool" => "save_brief", "args" => args},
      runtime
    )
  end

  @good %{
    "summary" => "Bees turn nectar into honey.",
    "key_points" => ["Nectar is collected", "Water evaporates in the comb"],
    "sources" => [%{"title" => "A beekeeping primer", "url" => "https://example.com/honey"}]
  }

  test "with no agent the page says so and has no ask control (P8)", %{conn: conn} do
    {_view, page} = page(conn)
    html = render(page)
    assert html =~ "This needs an agent, and none is set up yet."
    assert has_element?(page, "a[href='#briefs-agent']", "Choose an agent")
    refute has_element?(page, "button", "Research this")
  end

  test "asking creates the background space, seats the agent and posts the topic",
       %{conn: conn, agent: agent} do
    choose(agent)
    {_view, page} = page(conn)
    assert has_element?(page, "button", "Research this")

    id = ask!(page, "How bees make honey")

    space = Spaces.get("briefs", id)
    assert %{kind: "background", owner: "plugin:briefs", owner_key: ^id} = space
    assert Platform.Chat.get_agent_participant(space.id, agent.id)
    assert [request | _] = Spaces.messages(space)
    assert request.content =~ "Topic: How bees make honey"
    assert request.content =~ space.id

    # P2 then P3: the control is the status, focusable and busy.
    eventually(fn -> render(page) =~ "#{agent.name} is working · 0 min" end)
    assert has_element?(page, "button[aria-busy='true'][aria-disabled='true']")
    refute has_element?(page, "##{id} button", "Ask again")
  end

  test "a seated agent's save_brief through plugin_call renders the stamp and key points, no reload",
       %{conn: conn, agent: agent, runtime: runtime} do
    choose(agent)
    {_view, page} = page(conn)
    id = ask!(page, "How bees make honey")
    space = Spaces.get("briefs", id)

    assert {:ok, %{tool: "save_brief", result: %{"saved" => ^id}}} =
             plugin_call(runtime, space, @good)

    eventually(fn -> render(page) =~ "Nectar is collected" end)
    html = render(page)
    assert html =~ "Researched by"
    assert html =~ ~r/#{agent.name} · \d\d:\d\d/
    assert html =~ "Bees turn nectar into honey"
    assert html =~ "Water evaporates in the comb"
    assert has_element?(page, "a[href='https://example.com/honey']", "A beekeeping primer")
    assert has_element?(page, "##{id} button", "Ask again")

    assert {:ok, %{body: %{"agent_id" => agent_id, "key_points" => [_, _]}}} =
             Store.get("briefs", "briefs", id)

    assert agent_id == agent.id

    # P10: a new ask keeps the earlier results, labelled, until new ones land.
    page |> element("##{id} button", "Ask again") |> render_click()
    html = render(page)
    assert html =~ "Showing earlier results from"
    assert html =~ "Nectar is collected"
    refute html =~ "Researched by"
  end

  describe "a save after the ask is done (task 01a24e68)" do
    test "a second save after the ask is done renders without a reload",
         %{conn: conn, agent: agent, runtime: runtime} do
      choose(agent)
      {_view, page} = page(conn)
      id = ask!(page, "How bees make honey")
      space = Spaces.get("briefs", id)

      {:ok, _} = plugin_call(runtime, space, @good)
      eventually(fn -> render(page) =~ "Bees turn nectar into honey." end)

      second =
        @good
        |> Map.put("summary", "Honey is nectar the bees have dried.")
        |> Map.put("key_points", ["Fanning wings dry the nectar"])

      assert {:ok, %{tool: "save_brief", result: %{"saved" => ^id}}} =
               plugin_call(runtime, space, second)

      eventually(fn -> render(page) =~ "Honey is nectar the bees have dried." end)
      html = render(page)
      assert html =~ "Fanning wings dry the nectar"
      refute html =~ "Bees turn nectar into honey."
      refute html =~ "is working"
      assert has_element?(page, "##{id} button", "Ask again")
      assert {:ok, %{body: %{"status" => "done"}}} = Store.get("briefs", "asks", id)

      # The open page shows what a reload shows.
      {_view, fresh} = page(conn)
      fresh_html = render(fresh)
      assert fresh_html =~ "Honey is nectar the bees have dried."
      refute fresh_html =~ "Bees turn nectar into honey."
    end

    test "a refused call after the ask is done leaves the page and status alone",
         %{conn: conn, agent: agent, runtime: runtime} do
      choose(agent)
      {_view, page} = page(conn)
      id = ask!(page, "How bees make honey")
      space = Spaces.get("briefs", id)

      {:ok, _} = plugin_call(runtime, space, @good)
      eventually(fn -> render(page) =~ "Bees turn nectar into honey." end)

      assert {:error, %{code: "invalid_arguments"}} =
               plugin_call(runtime, space, Map.delete(@good, "key_points"))

      html = settle(page)
      assert html =~ "Bees turn nectar into honey."
      refute html =~ "couldn&#39;t be used"
      refute html =~ "is working"
      assert {:ok, %{body: %{"status" => "done"}}} = Store.get("briefs", "asks", id)
    end

    test "a save for another ask leaves the open ask's results alone",
         %{conn: conn, agent: agent, runtime: runtime} do
      choose(agent)
      {_view, page} = page(conn)

      a = ask_for!(page, "How bees make honey")
      {:ok, _} = plugin_call(runtime, Spaces.get("briefs", a), @good)
      eventually(fn -> render(page) =~ "Bees turn nectar into honey." end)

      b = ask_for!(page, "Why wax is hexagonal")

      {:ok, _} =
        plugin_call(
          runtime,
          Spaces.get("briefs", b),
          Map.put(@good, "summary", "Hexagons tile with the least wax.")
        )

      eventually(fn -> render(page) =~ "Hexagons tile with the least wax." end)

      {:ok, _} =
        plugin_call(
          runtime,
          Spaces.get("briefs", a),
          Map.put(@good, "summary", "Honey is nectar the bees have dried.")
        )

      eventually(fn ->
        has_element?(page, "##{a}", "Honey is nectar the bees have dried.")
      end)

      refute has_element?(page, "##{a}", "Bees turn nectar into honey.")
      assert has_element?(page, "##{b}", "Hexagons tile with the least wax.")
      refute has_element?(page, "##{b}", "Honey is nectar the bees have dried.")
    end
  end

  test "the summary is a kit markdown block in reading density: headings under the topic, no script (task 01a24f2c)",
       %{conn: conn, agent: agent, runtime: runtime} do
    choose(agent)
    {_view, page} = page(conn)
    id = ask!(page, "How bees make honey")

    summary =
      "# Colonies\n\nBees turn nectar into honey.\n\n## Frames\n\n" <>
        "| Colony | Frames |\n|---|---|\n| North | 6 |\n\n<script>window.stung = true</script>"

    assert {:ok, _} =
             plugin_call(runtime, Spaces.get("briefs", id), Map.put(@good, "summary", summary))

    eventually(fn -> render(page) =~ "Nectar is collected" end)

    assert has_element?(page, "##{id} .pk-markdown.pk-reading.br-summary")
    # The page's h1 and the topic's h2 sit above: an agent's # is an h3.
    assert has_element?(page, "##{id} .pk-markdown h3", "Colonies")
    assert has_element?(page, "##{id} .pk-markdown h4", "Frames")
    refute has_element?(page, "##{id} .pk-markdown h1")
    refute has_element?(page, "##{id} .pk-markdown h2")
    assert has_element?(page, "##{id} .pk-markdown .pk-scroll table")

    html = render(page)
    refute html =~ "<script"
    refute html =~ "window.stung"
    assert html |> LazyHTML.from_fragment() |> LazyHTML.query("h1") |> Enum.count() == 1
  end

  test "bad arguments show P7 and create no record", %{conn: conn, agent: agent, runtime: runtime} do
    choose(agent)
    {_view, page} = page(conn)
    id = ask!(page, "How bees make honey")
    space = Spaces.get("briefs", id)

    assert {:error, %{code: "invalid_arguments", fields: fields}} =
             plugin_call(runtime, space, Map.delete(@good, "key_points"))

    assert Enum.any?(fields, &String.starts_with?(&1, "#/key_points: "))

    eventually(fn -> render(page) =~ "answer couldn&#39;t be used" end)
    assert render(page) =~ "#{agent.name}&#39;s answer couldn&#39;t be used. Ask again."
    refute render(page) =~ "is working"
    assert Store.get("briefs", "briefs", id) == {:error, :not_found}
  end

  test "unloading the plugin shows core's unavailable line", %{conn: conn, agent: agent} do
    choose(agent)
    {view, _page} = page(conn)
    :ok = Loader.unload("briefs")
    assert render(view) =~ "Briefs is unavailable right now."
    refute find_live_child(view, "ext-page-briefs")
  end

  test "a person's edit goes through save_brief: bad input is refused the same way, good input extends the stamp",
       %{conn: conn, agent: agent, runtime: runtime} do
    choose(agent)
    {_view, page} = page(conn)
    id = ask!(page, "How bees make honey")
    {:ok, _} = plugin_call(runtime, Spaces.get("briefs", id), @good)
    eventually(fn -> render(page) =~ "Nectar is collected" end)

    page |> element("##{id} button", "Edit summary") |> render_click()
    page |> form("##{id} form", %{"brief_id" => id, "summary" => ""}) |> render_submit()

    assert render(page) =~ "Not saved: #/summary: "

    assert {:ok, %{body: %{"summary" => "Bees turn nectar into honey."}}} =
             Store.get("briefs", "briefs", id)

    page
    |> form("##{id} form", %{
      "brief_id" => id,
      "summary" => "Bees turn nectar into honey and store it."
    })
    |> render_submit()

    html = render(page)
    assert html =~ "Bees turn nectar into honey and store it."
    assert html =~ "edited by Briefs reader"

    assert {:ok,
            %{
              body: %{"summary" => "Bees turn nectar into honey and store it.", "agent_id" => aid}
            }} =
             Store.get("briefs", "briefs", id)

    assert aid == agent.id
  end
end
