defmodule PlatformWeb.ControlCenter.CreatePathGatesTest do
  @moduledoc """
  One gate per create path (task 01a285eb stage 2).

  Owned paths (Federate, Run on this server) end in an agent whose runtime
  row carries `agent_runtimes.owner_user_id` = the member, and answer to
  `Platform.Access.Agents.may_add?/1`. Ownerless paths (Import, Create
  Custom, External Agent, the legacy From a Template) answer to
  `may_create_ownerless?/1` under either "who can add agents" setting. There
  is no `agents.owner_user_id` column.

  Mutants these name:

    * swap `may_create_ownerless?` for `may_add?` on submit_external (map it
      to an owned path) → "forged ownerless submits write nothing" goes red
      under "everyone": the member's external agent is written;
    * drop the gate on create_from_template (map it to `:ui`) → the same
      case goes red: the member's template agent is written;
    * point the admins-only chooser's ownerless cards at their own line →
      "admins: everything locked" goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Platform.InsightFixtures

  alias Platform.Access
  alias Platform.Access.Agents, as: AccessAgents
  alias Platform.Access.Scope
  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.{AddPolicy, Agent, AgentRuntime}
  alias Platform.Repo
  alias PlatformWeb.ControlCenter.OnboardingEvents

  @restricted "Only admins can add agents on this install."
  @chooser_line ~s(Only admins can use "Import", "Create Custom" and "External Agent".)

  defp as(conn, user), do: init_test_session(conn, current_user_id: user.id)

  defp set!(who), do: {:ok, _} = AddPolicy.update(person!("admin"), %{who_can_add: who})

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp forged_submits do
    template = hd(OnboardingEvents.role_templates())
    n = System.unique_integer([:positive])

    [
      {:import, "submit_import", %{}, nil},
      {:custom, "create_agent",
       %{"create_agent" => %{"name" => "Forged Custom #{n}", "slug" => "forged-custom-#{n}"}},
       nil},
      {:external, "submit_external",
       %{
         "external_agent" => %{
           "name" => "Forged External #{n}",
           "slug" => "",
           "endpoint_kind" => "openai_compat",
           "base_url" => "https://api.example.test/v1",
           "model" => "model-a",
           "default_behavior" => "chat",
           "vault_mode" => "paste",
           "vault_key" => "",
           "secret" => "",
           "save_to_vault" => "false"
         }
       }, nil},
      # select_template is :ui, so a forged create_from_template reaches the
      # insert with a template in hand unless its own gate stops it.
      {:template, "create_from_template", %{"template" => %{"name" => "Forged Template #{n}"}},
       template.id}
    ]
  end

  for who <- ~w(everyone admins) do
    @who who

    test "#{who}: a member's forged ownerless submits write nothing and say why", %{conn: conn} do
      member = person!("member")
      set!(@who)
      {:ok, view, _html} = live(as(conn, member), ~p"/control")

      for {path, event, params, template_id} <- forged_submits() do
        if template_id, do: render_click(view, "select_template", %{"template_id" => template_id})

        before = Repo.aggregate(Agent, :count)
        html = render_hook(view, event, params)

        assert Repo.aggregate(Agent, :count) == before, "#{event} wrote an agent under #{@who}"

        message = AccessAgents.ownerless_locked_message(path)

        assert html =~ Phoenix.HTML.html_escape(message) |> Phoenix.HTML.safe_to_string(),
               "#{event} gave no reason under #{@who}"
      end
    end
  end

  test "the gates by path: owned paths follow the setting, ownerless paths never open to members" do
    member = person!("member")
    admin = person!("admin")
    m = Scope.for_user(member)
    a = Scope.for_user(admin)

    for path <- AccessAgents.owned_create_paths() do
      assert AccessAgents.may_create?(m, path)
      assert AccessAgents.may_create?(a, path)
    end

    for path <- AccessAgents.ownerless_create_paths() do
      refute AccessAgents.may_create?(m, path)
      assert AccessAgents.may_create?(a, path)
    end

    set!("admins")

    for path <- AccessAgents.owned_create_paths() ++ AccessAgents.ownerless_create_paths() do
      refute AccessAgents.may_create?(m, path)
      assert AccessAgents.may_create?(a, path)
    end

    refute AccessAgents.may_create?(a, :no_such_path)
  end

  describe "everyone: a member's own agents are owned through agent_runtimes" do
    test "Federate", %{conn: conn} do
      member = person!("member")
      {:ok, view, _html} = live(as(conn, member), ~p"/control")
      n = System.unique_integer([:positive])

      render_hook(view, "submit_federate", %{
        "federate" => %{"runtime_id" => "owned-fed-#{n}", "agent_name" => "Owned Fed #{n}"}
      })

      runtime = Repo.get_by!(AgentRuntime, runtime_id: "owned-fed-#{n}")
      assert runtime.owner_user_id == member.id
      agent = Repo.get!(Agent, runtime.agent_id)
      assert agent.name == "Owned Fed #{n}"
      assert AccessAgents.manage?(Scope.for_user(member), agent)
    end

    test "Run on this server", %{conn: conn} do
      member = person!("member")
      :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})
      {:ok, view, _html} = live(as(conn, member), ~p"/control")

      render_hook(view, "submit_native", %{
        "native" => %{"name" => "Owned Native", "harness" => "claude_code"}
      })

      agent = Repo.get_by!(Agent, name: "Owned Native")

      assert [%AgentRuntime{owner_user_id: owner_id, managed_by: "install"}] =
               Repo.all(from(r in AgentRuntime, where: r.agent_id == ^agent.id))

      assert owner_id == member.id
    end

    test "a member's agent scope is no wider than the member vocabulary ∩ the member's permissions",
         %{conn: conn} do
      member = person!("member")
      {:ok, view, _html} = live(as(conn, member), ~p"/control")
      n = System.unique_integer([:positive])

      render_hook(view, "submit_federate", %{
        "federate" => %{"runtime_id" => "capped-fed-#{n}", "agent_name" => "Capped Fed #{n}"}
      })

      runtime = Repo.get_by!(AgentRuntime, runtime_id: "capped-fed-#{n}")

      # The shadow `mcp.*` bundle names are compatibility data, not
      # permissions (`Scope.for_runtime/2`); everything else is capped.
      agent_perms =
        Scope.for_runtime(runtime).permissions
        |> Map.keys()
        |> Enum.reject(&String.starts_with?(&1, "mcp."))
        |> MapSet.new()

      vocabulary =
        Access.builtin_role_rules() |> Map.fetch!("member") |> Map.keys() |> MapSet.new()

      own = Scope.for_user(member).permissions |> Map.keys() |> MapSet.new()
      bound = MapSet.intersection(vocabulary, own)

      # Positive control: the agent can do something, so the subset is not
      # vacuously true of an empty scope.
      assert MapSet.size(agent_perms) > 0
      assert MapSet.subset?(agent_perms, bound), inspect(MapSet.difference(agent_perms, bound))
      refute "agents.manage_all" in agent_perms
      refute Access.holds_anywhere?(Scope.for_runtime(runtime), "agents.manage_all")
    end
  end

  test "the agents table has no owner_user_id column" do
    refute :owner_user_id in Agent.__schema__(:fields)

    %{rows: rows} =
      Repo.query!(
        "SELECT 1 FROM information_schema.columns WHERE table_name = 'agents' AND column_name = 'owner_user_id'"
      )

    assert rows == []

    # Positive control: ownership lives on the runtime.
    assert :owner_user_id in AgentRuntime.__schema__(:fields)
  end

  describe "the member's Advanced chooser" do
    test "everyone: Federate and Run on this server open; Import, Custom, External locked with one line",
         %{conn: conn} do
      member = person!("member")
      :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})
      {:ok, view, _html} = live(as(conn, member), ~p"/control")
      render_click(view, "open_onboarding_chooser", %{})
      view |> element("#ba-advanced") |> render_click()

      for flow <- ~w(native federate) do
        assert has_element?(
                 view,
                 ~s(#choose-#{flow}[phx-click="choose_onboarding"][phx-value-flow="#{flow}"])
               )
      end

      for flow <- ~w(import create external) do
        assert has_element?(view, ~s(#choose-#{flow}[aria-disabled="true"][data-locked]))
        assert has_element?(view, ~s(#choose-#{flow}[aria-describedby="add-chooser-admin-line"]))
        refute has_element?(view, "#choose-#{flow}[phx-click]")
      end

      assert text(view, "#add-chooser-admin-line") == @chooser_line
      refute has_element?(view, "#add-chooser-restricted-line")
    end

    test "admins: everything is locked, with the admins-only reason only", %{conn: conn} do
      member = person!("member")
      set!("admins")
      :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})
      {:ok, view, _html} = live(as(conn, member), ~p"/control")
      # Add is locked; a forged ownerless pick falls back to the chooser.
      render_click(view, "choose_onboarding", %{"flow" => "import"})

      for flow <- ~w(native federate import create external) do
        assert has_element?(view, ~s(#choose-#{flow}[aria-disabled="true"][data-locked]))

        assert has_element?(
                 view,
                 ~s(#choose-#{flow}[aria-describedby="add-chooser-restricted-line"])
               )

        refute has_element?(view, "#choose-#{flow}[phx-click]")
      end

      assert text(view, "#add-chooser-restricted-line") == @restricted
      refute has_element?(view, "#add-chooser-admin-line")
    end
  end

  describe "the member's empty-state grid" do
    setup do
      # The grid renders only on an empty list.
      Repo.delete_all(AgentRuntime)
      Repo.delete_all(Agent)
      :ok
    end

    test "everyone: Create and Federate open; Import and Custom locked with one line", %{
      conn: conn
    } do
      {:ok, view, _html} = live(as(conn, person!("member")), ~p"/control")

      assert has_element?(view, ~s(#empty-state-create-agent[phx-click]))
      assert has_element?(view, ~s(#empty-state-add-grid button[phx-value-flow="federate"]))

      for id <- ~w(empty-state-import empty-state-create) do
        assert has_element?(view, ~s(##{id}[aria-disabled="true"]))
        assert has_element?(view, ~s(##{id}[aria-describedby="empty-state-admin-line"]))
      end

      assert text(view, "#empty-state-admin-line") ==
               ~s(Only admins can use "Import" and "Create Custom".)
    end

    test "admins: every tile is locked with the admins-only reason", %{conn: conn} do
      set!("admins")
      {:ok, view, _html} = live(as(conn, person!("member")), ~p"/control")

      for id <-
            ~w(empty-state-create-agent empty-state-federate empty-state-import empty-state-create) do
        assert has_element?(view, ~s(##{id}[aria-disabled="true"]))
        assert has_element?(view, ~s(##{id}[aria-describedby="empty-state-restricted-line"]))
      end

      assert text(view, "#empty-state-restricted-line") == @restricted
      refute has_element?(view, "#empty-state-admin-line")
    end
  end
end
