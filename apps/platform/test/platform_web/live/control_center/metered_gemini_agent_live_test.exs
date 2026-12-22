defmodule PlatformWeb.ControlCenter.MeteredGeminiAgentLiveTest do
  @moduledoc """
  A metered Gemini agent on Agent Resources and on its configuration page (task
  01a29ad3 stage 5). It runs on the `openai_compatible` harness, but the endpoint
  is Burrow's: the agent is named by its model, and nobody is offered an endpoint
  to look at or change. An owner's own endpoint agent on the same harness reads as
  it always did (`OpenaiCompatibleAgentLiveTest`, and the control here).

  Mutant these name: label a metered agent as an own-endpoint one -> "the row, the
  header and the configuration page name the model" goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.AgentUsageFixtures

  alias Platform.Agents.{Agent, NativeAgents}
  alias Platform.Doctor
  alias Platform.Hosting.AgentUsage
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @unreachable "endpoint_unreachable: connect ECONNREFUSED http://core.test:4000/api/agents/llm"

  setup %{conn: conn} do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a29ad3-s5")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    link_gemini!()
    host = agent_host!()
    owner = user!("gemini-owner")

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: owner.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    %{conn: init_test_session(conn, current_user_id: owner.id), owner: owner, host: host}
  end

  defp running!(agent, host, detail \\ nil) do
    {:ok, _} = NativeAgents.set_desired_state(agent, "running")
    :ok = host_reports!(host, agent.id, "running", detail)
  end

  # Nothing about an endpoint: not its name, an address, a key or a test.
  defp refute_endpoint(html) do
    refute html =~ ~r/openai.compatible|endpoint|base url|test connection|connect your ai/i
    refute html =~ "api/agents/llm"
    refute html =~ "ECONNREFUSED"
  end

  for {model, label} <- [
        {"gemini-helium", "Gemini Helium"},
        {"gemini-4-neon", "Gemini 4 Neon"},
        {"gemini-4-carbon", "Gemini 4 Carbon"}
      ] do
    test "the row, the header and the configuration page name the model: #{model}", %{
      conn: conn,
      owner: owner,
      host: host
    } do
      {agent, _} = metered_gemini_agent!(owner, "Gem", unquote(model))
      running!(agent, host)

      {:ok, view, _html} = live(conn, ~p"/control")
      row = view |> element("#agent-row-#{agent.slug}") |> render()
      assert row =~ "#{unquote(label)} on this server"
      refute_endpoint(row)

      {:ok, view, _html} = live(conn, ~p"/control/#{agent.slug}")
      assert has_element?(view, "#native-agent-meta", "#{unquote(label)} on this server")
      refute has_element?(view, "#native-agent-condition")
      refute_endpoint(render(view))
      refute render(view) =~ "Claude login"

      {:ok, view, _html} = live(conn, ~p"/control/#{agent.slug}/config")
      assert has_element?(view, "#agent-config-header h1", "· #{unquote(label)}")
      refute_endpoint(render(view))
    end
  end

  test "with no label kept, the model's id is shown", %{conn: conn, owner: owner, host: host} do
    {agent, _} = metered_gemini_agent!(owner)
    assert agent.metadata["usage"]["model_label"] == "Gemini 4 Carbon"
    {_, metadata} = pop_in(agent.metadata, ["usage", "model_label"])
    agent = agent |> Agent.changeset(%{metadata: metadata}) |> Repo.update!()
    running!(agent, host)

    {:ok, view, _html} = live(conn, ~p"/control/#{agent.slug}")
    assert has_element?(view, "#native-agent-meta", "gemini-4-carbon on this server")
  end

  test "showing the agent asks the gateway nothing", %{conn: conn, owner: owner, host: host} do
    {agent, _} = metered_gemini_agent!(owner)
    running!(agent, host)
    AgentUsage.reset_cache()
    flush_gateway()

    {:ok, _view, html} = live(conn, ~p"/control/#{agent.slug}")
    assert html =~ "Gemini 4 Carbon on this server"
    refute_received {:gateway_get, "/api/gateway/v1/models", _}
  end

  defp flush_gateway do
    receive do
      {:gateway_get, _, _} -> flush_gateway()
    after
      0 -> :ok
    end
  end

  test "an unreachable model says so and offers no endpoint to check", %{
    conn: conn,
    owner: owner,
    host: host
  } do
    {agent, _} = metered_gemini_agent!(owner)
    running!(agent, host, @unreachable)

    {:ok, view, _html} = live(conn, ~p"/control")
    row = "#agent-row-#{agent.slug}"
    assert has_element?(view, "#{row} [data-role=row-tag].bg-warning", "Model unreachable")

    {:ok, view, _html} = live(conn, ~p"/control/#{agent.slug}")

    assert view |> element("#native-agent-condition-explanation") |> render() |> text() ==
             "The model service can't be reached."

    assert has_element?(view, "#native-agent-condition .hero-exclamation-triangle.text-warning")
    refute_endpoint(render(view))

    finding = Enum.find(Doctor.checkup().agents, &(&1.agent_id == agent.id))
    assert finding.condition == {:model_unreachable, nil}
  end

  test "an owner's own endpoint agent beside it is unchanged", %{
    conn: conn,
    owner: owner,
    host: host
  } do
    {:ok, own, _} = NativeAgents.create(owner.id, %{name: "Own", harness: "openai_compatible"})
    running!(own, host, @unreachable)

    {:ok, view, _html} = live(conn, ~p"/control/#{own.slug}")
    assert has_element?(view, "#native-agent-meta", "OpenAI-compatible endpoint on this server")
    assert has_element?(view, "#native-agent-condition[data-condition=endpoint_unreachable]")
    assert has_element?(view, "#native-agent-condition-explanation", "ECONNREFUSED")
    assert has_element?(view, "#native-agent-condition-fix", "Check that the endpoint is up")

    {:ok, view, _html} = live(conn, ~p"/control/#{own.slug}/config")
    assert has_element?(view, "#agent-config-header h1", "OpenAI-compatible endpoint")
  end

  test "its instructions file names the model, an own endpoint agent's does not", %{owner: owner} do
    {gemini, _} = metered_gemini_agent!(owner)
    {:ok, own, _} = NativeAgents.create(owner.id, %{name: "Own", harness: "openai_compatible"})
    {claude, _} = metered_agent!(owner)

    line = fn agent, key ->
      %{content: content} = Enum.find(NativeAgents.list_files(agent), &(&1.file_key == key))
      content |> String.split("\n") |> Enum.find(&(&1 =~ "You run"))
    end

    assert line.(gemini, "AGENTS.md") =~ "You run Gemini 4 Carbon on this"
    assert line.(own, "AGENTS.md") =~ "You run an OpenAI-compatible agent harness on this"
    assert line.(claude, "CLAUDE.md") =~ "You run Claude Code on this"
  end

  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.trim()
end
