defmodule PlatformWeb.SummariesPluginPageTest do
  @moduledoc """
  The generic Summaries fixture plugin (`test/fixtures/plugins/summaries/`,
  task 01a246e2 stage 4), the worked example the authoring skill teaches,
  loaded through the real loader: its bundled skill is listed by
  `skill_list`, and its page at `/m/summaries` walks the agent states of the
  skill's visual rule 6 over a real background space.

  The agent is a stub chat module (as in `spaces_test.exs`), dispatched
  synchronously; its chat reply is ignored. Results arrive only through the
  declared tool `save_summary` (task 01a249a1 stage 5), called here as the
  seated agent through `Platform.Plugins.ToolCalls.invoke/4`.

  NOT async: the plugins directory and the active plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat.AttentionRouter
  alias Platform.CodeModeFixtures
  alias Platform.PluginFixtures
  alias Platform.Plugins.{Loader, Registry, Spaces, Store, ToolCalls}
  alias Platform.Repo
  alias Platform.Skills.ToolHandlers
  alias Platform.Tenancy.OrgMembership

  defmodule StubAgentChat do
    def chat(_message, _opts),
      do: {:ok, %{content: "A short summary.", model: "stub", usage: %{}}}
  end

  defp member! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "summaries-#{n}@example.com",
        name: "Summaries reader #{n}",
        oidc_sub: "summaries-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.tenant_org_id("summaries-#{n}"),
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  # The reply comes back through the router, so the page may see it a moment
  # after the click returns.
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
    PluginFixtures.copy_fixture!(root, "summaries")
    assert {:ok, Plugins.Summaries.Extension} = Loader.load(root, "summaries")

    %{conn: init_test_session(conn, current_user_id: member!().id)}
  end

  test "loads on, in More, with its bundled skill listed by skill_list" do
    assert Registry.status("summaries").status == :on
    assert Registry.status("summaries").skills_declared == ["Summarising documents"]
    assert Registry.status("summaries").skills_invalid == []
    assert Enum.any?(Platform.Extensions.rail_items(), &(&1.key == :summaries))

    {:ok, %{skills: skills}} = ToolHandlers.list(%{}, %{})

    assert %{plugin: "summaries", slug: "summarising-documents"} =
             Enum.find(skills, &(&1.name == "Summarising documents"))
  end

  test "with no agent chosen the page says so and has no ask control (P8)", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/m/summaries")
    page = find_live_child(view, "ext-page-summaries")
    assert page

    {:ok, _} = Store.put("summaries", "docs", "1", %{"title" => "Plan", "text" => "Words."})
    {:ok, view, _html} = live(conn, "/m/summaries")
    page = find_live_child(view, "ext-page-summaries")

    assert render(page) =~ "This needs an agent, and none is set up yet."
    assert has_element?(page, "#doc-1")
    refute has_element?(page, "button", "Summarise this doc")
  end

  test "asking mints one space per document, seats the agent and renders its reply under the stamp (P5, P10)",
       %{conn: conn} do
    agent = CodeModeFixtures.insert_agent!()
    {:ok, _} = Store.put("summaries", "settings", "agent", %{"agent_id" => agent.id})
    {:ok, _} = Store.put("summaries", "docs", "1", %{"title" => "Plan", "text" => "Words."})

    {:ok, view, _html} = live(conn, "/m/summaries")
    page = find_live_child(view, "ext-page-summaries")
    refute render(page) =~ "This needs an agent"

    page |> element("#doc-1 button", "Summarise this doc") |> render_click()

    space = Spaces.get("summaries", "doc-1")
    assert %{kind: "background", owner: "plugin:summaries", owner_key: "doc-1"} = space
    assert [request | _] = Spaces.messages(space)
    assert request.content == "Summarise this doc.\n\nWords."

    # The stub's chat reply is not a result.
    refute render(page) =~ "Summarised by"

    assert {:ok, %{result: %{"saved" => "1"}}} =
             ToolCalls.invoke("summaries", "save_summary", %{"summary" => "A short summary."}, %{
               kind: :agent,
               agent_id: agent.id,
               space_id: space.id
             })

    eventually(fn -> render(page) =~ "A short summary." end)
    html = render(page)
    assert html =~ "Summarised by"
    assert html =~ "#{agent.name} · "
    assert html =~ "A short summary."
    assert has_element?(page, "#doc-1 button", "Ask again")

    assert {:ok, %{body: %{"status" => "done", "summary" => "A short summary."}}} =
             Store.get("summaries", "summaries", "1")

    # P10: a new ask keeps the earlier result, labelled, until the new one lands.
    {:ok, _} =
      Store.put("summaries", "summaries", "1", %{
        "status" => "asked",
        "asked_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "agent_name" => agent.name,
        "earlier" => %{"summary" => "A short summary.", "summarised_at" => "2026-12-05T14:02:00Z"}
      })

    {:ok, view, _html} = live(conn, "/m/summaries")
    html = view |> find_live_child("ext-page-summaries") |> render()
    assert html =~ "#{agent.name} is working · 0 min"
    assert html =~ "Showing earlier results from 05 Dec 14:02"
    assert html =~ "A short summary."
    refute html =~ "Summarise this doc"

    # The same key finds the same space: still one background space.
    assert Spaces.count("summaries") == 1
  end

  test "a save_summary refused invalid_arguments is shown as an answer that couldn't be used (P7)",
       %{conn: conn} do
    agent = CodeModeFixtures.insert_agent!()
    {:ok, _} = Store.put("summaries", "settings", "agent", %{"agent_id" => agent.id})
    {:ok, _} = Store.put("summaries", "docs", "2", %{"title" => "Notes", "text" => "More."})
    {:ok, space} = Spaces.get_or_create("summaries", "doc-2")
    {:ok, _seat} = Spaces.add_agent(space, agent.id)

    {:ok, _} =
      Store.put("summaries", "summaries", "2", %{
        "status" => "asked",
        "asked_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "agent_name" => agent.name
      })

    {:ok, view, _html} = live(conn, "/m/summaries")
    page = find_live_child(view, "ext-page-summaries")
    assert render(page) =~ "#{agent.name} is working"

    assert {:error, %{code: "invalid_arguments", fields: fields}} =
             ToolCalls.invoke("summaries", "save_summary", %{"summary" => ""}, %{
               kind: :agent,
               agent_id: agent.id,
               space_id: space.id
             })

    assert Enum.any?(fields, &String.starts_with?(&1, "#/summary: "))

    eventually(fn -> render(page) =~ "answer couldn&#39;t be used" end)
    assert render(page) =~ "#{agent.name}&#39;s answer couldn&#39;t be used. Ask again."
    assert has_element?(page, "#doc-2 button", "Ask again")
    assert {:ok, %{body: %{"status" => "unusable"}}} = Store.get("summaries", "summaries", "2")
  end
end
