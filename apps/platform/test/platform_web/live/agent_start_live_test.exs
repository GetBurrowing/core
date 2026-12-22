defmodule PlatformWeb.AgentStartLiveTest do
  @moduledoc """
  Task 01a285ef stage 3: honest DM and Agents-list statuses for character
  agents, and the finish-setting-up treatment for legacy builder agents
  (direction canvas 01a285f7 rev 4: B-unconnected, B-starting, B-ready,
  B-startfail, B-noway).

  A legacy builder agent is made the way main makes it today:
  `Character.create/3` with no way (built_in, no runtime, no owner).

  Mutants these name:

    * drop the `manage?` gate on Connect (DM or list row) -> "a member sees
      the line only" goes red;
    * drop the runtime-row condition from the selector -> see
      `Platform.Agents.StartStateTest`;
    * let a federated runtime fall back into the clock (stage 4) -> the
      "federated, never connected" DM and list tests go red;
    * gate an existing agent's ways on `may_add?/1` again (stage 4) -> "a
      member owner under admins only still connects and retries" goes red;
    * offer an existing agent's owner the install-run ways without
      `may_add?/1` (review fix) -> the three "leads to federate alone" /
      "offers the owner federate alone" tests go red; the domain half
      (`NativeAgents.connect/3`) is `NativeCharacterTest`'s "under admins".
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.ChannelTest, only: [socket: 3, subscribe_and_join: 4]
  import Phoenix.LiveViewTest

  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.{AddPolicy, Agent, AgentRuntime, Character, StartState}
  alias Platform.Chat
  alias Platform.ExternalUserFixtures, as: World
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias Platform.Tenancy.Org

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a285ef-s3")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    admin = Platform.TenancyFixtures.root_admin!()
    member = World.create_user!()
    World.plain_member!(member, Repo.get!(Org, Platform.TenancyFixtures.acme_org_id()))
    Platform.AgentUsageFixtures.unlink!()
    %{admin: admin, member: member}
  end

  defp as(conn, user), do: init_test_session(conn, current_user_id: user.id)
  defp host!, do: :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})
  defp name, do: "Wren #{System.unique_integer([:positive])}"

  defp q(view, selector),
    do: view |> render() |> LazyHTML.from_document() |> LazyHTML.query(selector)

  defp text(view, selector),
    do: view |> q(selector) |> LazyHTML.text() |> String.split() |> Enum.join(" ")

  defp legacy!(admin) do
    {:ok, %{agent: agent}} = Character.create(%{Character.new("scout") | n: name()}, admin)
    agent
  end

  defp federated!(admin) do
    {:ok, %{agent: agent, runtime: runtime}} =
      Character.create(%{Character.new("scout") | n: name()}, admin, way: :federate)

    {agent, runtime}
  end

  # A runtime this install runs, asked to run (the agent host's start).
  defp native!(admin) do
    {:ok, %{agent: agent, runtime: runtime}} =
      Character.create(%{Character.new("scout") | n: name()}, admin, way: :native)

    runtime = runtime |> AgentRuntime.changeset(%{desired_state: "running"}) |> Repo.update!()
    {agent, runtime}
  end

  defp later(ms), do: DateTime.add(DateTime.utc_now(), ms, :millisecond)

  defp import! do
    n = System.unique_integer([:positive])

    %Agent{}
    |> Agent.changeset(%{name: "Imported #{n}", slug: "imported-#{n}", status: "active"})
    |> Repo.insert!()
  end

  defp failed!(runtime) do
    past = DateTime.add(DateTime.utc_now(), -(StartState.start_limit_ms() + 60_000), :millisecond)

    runtime
    |> AgentRuntime.changeset(%{
      metadata: Map.put(runtime.metadata || %{}, "start_requested_at", DateTime.to_iso8601(past))
    })
    |> Repo.update!()
  end

  defp dm(conn, user, agent) do
    {:ok, space} = Chat.find_or_create_dm(user.id, "agent", agent.id)
    {:ok, view, _html} = live(as(conn, user), ~p"/chat/#{space.id}")
    view
  end

  # ── The DM ──────────────────────────────────────────────────────────

  describe "DM, legacy builder agent (B-unconnected)" do
    test "an admin sees Not connected yet and Connect into B-choose; no composer", %{
      conn: conn,
      admin: a
    } do
      agent = legacy!(a)
      view = dm(conn, a, agent)

      assert has_element?(view, "#agent-start[data-state=unconnected]")
      assert has_element?(view, "#agent-start-status[role=status]")
      assert text(view, "#agent-start-status") == "#{agent.name} · Not connected yet"

      assert view |> q("#agent-start-connect") |> LazyHTML.attribute("href") ==
               ["/control/#{agent.slug}?connect=1"]

      assert has_element?(view, "#agent-start-connect.btn-primary", "Connect")

      assert text(view, "#agent-start-composer-line") ==
               "#{agent.name} can't reply until it's connected."

      refute has_element?(view, "#compose-form")
      refute render(view) =~ "Online"
    end

    test "a member sees the line only", %{conn: conn, admin: a, member: m} do
      agent = legacy!(a)
      view = dm(conn, m, agent)

      assert text(view, "#agent-start-status") == "#{agent.name} · Not connected yet"

      assert text(view, "#agent-start-composer-line") ==
               "#{agent.name} can't reply until it's connected."

      refute has_element?(view, "#agent-start-connect")
      refute has_element?(view, "#agent-start-retry")
      refute has_element?(view, "#agent-start-another")
      refute has_element?(view, "#compose-form")
    end

    test "an Import agent's DM shows none of these states", %{conn: conn, admin: a} do
      view = dm(conn, a, import!())
      refute has_element?(view, "#agent-start")
      refute has_element?(view, "#agent-start-composer")
      assert has_element?(view, "#compose-form")
    end

    test "a member owner on an install with no way open gets the B-noway line", %{
      conn: conn,
      admin: a,
      member: m
    } do
      {:ok, _} = AddPolicy.update(a, %{who_can_add: "everyone"})

      {:ok, %{agent: agent}} =
        Character.create(%{Character.new("scout") | n: name()}, m, way: :federate)

      # Hosted, agent credits off, no agent host: no way at all.
      Platform.AgentUsageFixtures.link!(%{agent_credits: false}, %{})
      view = dm(conn, m, agent)

      assert text(view, "#agent-start-composer-line") ==
               "No way to connect #{agent.name} is open to you right now. Ask an admin to set one up."

      refute has_element?(view, "#agent-start-retry")
      refute has_element?(view, "#agent-start-connect")
    end
  end

  describe "DM and list, federated and never connected (stage 4)" do
    test "B-unconnected with no Retry, also after the start limit", %{conn: conn, admin: a} do
      {agent, runtime} = federated!(a)

      for _round <- [:fresh, :past_the_limit] do
        view = dm(conn, a, agent)

        assert has_element?(view, "#agent-start[data-state=unconnected]")
        assert text(view, "#agent-start-status") == "#{agent.name} · Not connected yet"

        assert text(view, "#agent-start-composer-line") ==
                 "#{agent.name} can't reply until it's connected."

        refute render(view) =~ "is starting"
        refute render(view) =~ "didn't start"
        refute render(view) =~ "once it has started"
        refute has_element?(view, "#agent-start-retry")
        refute has_element?(view, "#compose-form")

        {:ok, list, _html} = live(as(conn, a), ~p"/control")

        assert has_element?(
                 list,
                 "#agent-row-#{agent.slug} [data-role=row-tag]",
                 "· Not connected yet"
               )

        refute has_element?(list, "#agent-row-#{agent.slug}-retry")

        # The start limit passes (as Retry or a stale clock would leave it).
        failed!(runtime)
      end

      assert StartState.of(agent, now: later(StartState.start_limit_ms() * 2)) == :unconnected
    end

    test "once the runtime connects, B-ready and the composer, as before", %{
      conn: conn,
      admin: a
    } do
      {agent, runtime} = federated!(a)
      view = dm(conn, a, agent)
      refute has_element?(view, "#compose-form")

      RuntimePresence.track(runtime.runtime_id)
      on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)
      StartState.broadcast(agent.id)

      assert has_element?(view, "#compose-form")
      assert text(view, "#agent-start-status[role=status]") == "#{agent.name} is ready."
    end
  end

  describe "a member owner under admins only (stage 4)" do
    test "still connects their own agent: ways in the DM, the row and B-choose agree", %{
      conn: conn,
      admin: a,
      member: m
    } do
      {:ok, _} = AddPolicy.update(a, %{who_can_add: "everyone"})

      {:ok, %{agent: agent, runtime: first}} =
        Character.create(%{Character.new("scout") | n: name()}, m, way: :federate)

      {:ok, _} = AddPolicy.update(a, %{who_can_add: "admins"})

      view = dm(conn, m, agent)
      refute render(view) =~ "No way to connect"
      assert has_element?(view, "#agent-start-connect", "Connect")

      {:ok, list, _html} = live(as(conn, m), ~p"/control")
      refute render(list) =~ "No way to connect"
      assert has_element?(list, "#agent-row-#{agent.slug}-connect")

      {:ok, list, _html} = live(as(conn, m), ~p"/control/#{agent.slug}?connect=1")
      assert has_element?(list, "#character-connect-ways-federate")
      list |> form("#character-connect-form", %{"way" => "federate"}) |> render_submit()

      assert has_element?(list, "#character-connect-federate-runtime-id")

      [runtime] =
        Repo.all(
          from(r in AgentRuntime,
            where: r.agent_id == ^agent.id and r.id != ^first.id and r.status == "active"
          )
        )

      assert runtime.owner_user_id == m.id
    end

    test "still retries their own install-run agent that didn't start", %{
      conn: conn,
      admin: a,
      member: m
    } do
      {:ok, _} = AddPolicy.update(a, %{who_can_add: "everyone"})
      {agent, runtime} = native!(m)
      failed!(runtime)
      {:ok, _} = AddPolicy.update(a, %{who_can_add: "admins"})

      view = dm(conn, m, agent)
      assert text(view, "#agent-start-status") == "#{agent.name} didn't start."
      assert has_element?(view, "#agent-start-retry")
      refute render(view) =~ "No way to connect"

      {:ok, list, _html} = live(as(conn, m), ~p"/control")
      assert has_element?(list, "#agent-row-#{agent.slug}-retry")
      refute render(list) =~ "No way to connect"
    end

    # Moore's ruling at review: running it on this install spends the
    # install's host and credits, so it needs `may_add?/1` too. The owner
    # is offered "Connect an agent you run" alone, on every surface.
    defp owned_under_admins!(a, m) do
      host!()
      {:ok, _} = AddPolicy.update(a, %{who_can_add: "everyone"})

      {:ok, %{agent: agent}} =
        Character.create(%{Character.new("scout") | n: name()}, m, way: :federate)

      agent
    end

    defp assert_federate_only(view) do
      assert has_element?(
               view,
               ~s(label[for="character-connect-ways-federate"]),
               "Connect an agent you run"
             )

      refute has_element?(view, ~s(label[for="character-connect-ways-install"]))
      refute has_element?(view, ~s(label[for="character-connect-ways-metered"]))
      refute render(view) =~ "Run it on this install"
    end

    test "B-choose offers the owner federate alone (install offered under everyone)", %{
      conn: conn,
      admin: a,
      member: m
    } do
      agent = owned_under_admins!(a, m)

      {:ok, list, _html} = live(as(conn, m), ~p"/control/#{agent.slug}?connect=1")

      assert has_element?(
               list,
               ~s(label[for="character-connect-ways-install"]),
               "Run it on this install"
             )

      {:ok, _} = AddPolicy.update(a, %{who_can_add: "admins"})
      {:ok, list, _html} = live(as(conn, m), ~p"/control/#{agent.slug}?connect=1")
      assert_federate_only(list)

      before = Repo.aggregate(AgentRuntime, :count)
      list |> form("#character-connect-form", %{"way" => "federate"}) |> render_submit()
      assert has_element?(list, "#character-connect-federate-runtime-id")
      assert Repo.aggregate(AgentRuntime, :count) == before + 1
    end

    test "the DM's Connect leads to federate alone", %{conn: conn, admin: a, member: m} do
      agent = owned_under_admins!(a, m)
      {:ok, _} = AddPolicy.update(a, %{who_can_add: "admins"})

      view = dm(conn, m, agent)
      assert has_element?(view, "#agent-start-connect", "Connect")

      {:ok, chooser, _html} =
        view |> element("#agent-start-connect") |> render_click() |> follow_redirect(as(conn, m))

      assert_federate_only(chooser)
    end

    test "the list row's Connect leads to federate alone", %{conn: conn, admin: a, member: m} do
      agent = owned_under_admins!(a, m)
      {:ok, _} = AddPolicy.update(a, %{who_can_add: "admins"})

      {:ok, list, _html} = live(as(conn, m), ~p"/control")
      assert has_element?(list, "#agent-row-#{agent.slug}-connect")
      list |> element("#agent-row-#{agent.slug}-connect") |> render_click()
      assert_federate_only(list)
    end

    test "a forged install way is refused and writes no runtime", %{
      conn: conn,
      admin: a,
      member: m
    } do
      agent = owned_under_admins!(a, m)
      {:ok, _} = AddPolicy.update(a, %{who_can_add: "admins"})
      {:ok, list, _html} = live(as(conn, m), ~p"/control/#{agent.slug}?connect=1")
      before = Repo.aggregate(AgentRuntime, :count)

      render_hook(list, "character_connect_submit", %{"way" => "install"})
      render_hook(list, "character_connect_submit", %{"way" => "metered"})

      assert Repo.aggregate(AgentRuntime, :count) == before
      refute Platform.Agents.NativeAgents.managed?(Repo.reload!(agent))
    end

    test "a member who does not own the agent still gets no Connect", %{
      conn: conn,
      admin: a,
      member: m
    } do
      {:ok, _} = AddPolicy.update(a, %{who_can_add: "admins"})
      {agent, _runtime} = federated!(a)
      view = dm(conn, m, agent)
      refute has_element?(view, "#agent-start-connect")
      refute has_element?(view, "#agent-start-retry")
    end
  end

  describe "DM, starting to ready (B-starting, B-ready)" do
    test "no composer while starting; a connected runtime brings it, said once", %{
      conn: conn,
      admin: a
    } do
      {agent, runtime} = native!(a)
      view = dm(conn, a, agent)

      assert has_element?(view, "#agent-start[data-state=starting]")
      assert text(view, "#agent-start-status") == "#{agent.name} is starting…"

      assert text(view, "#agent-start-composer-line") ==
               "#{agent.name} can reply once it has started."

      refute has_element?(view, "#compose-form")
      refute has_element?(view, "#agent-start-retry")

      RuntimePresence.track(runtime.runtime_id)
      on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)
      StartState.broadcast(agent.id)

      assert has_element?(view, "#compose-form")
      refute has_element?(view, "#agent-start-composer")
      assert text(view, "#agent-start-status[role=status]") == "#{agent.name} is ready."
      refute render(view) =~ "is alive"
    end
  end

  describe "DM, didn't start (B-startfail)" do
    test "the owner sees ✕, Retry, and Choose another way when another way exists", %{
      conn: conn,
      admin: a
    } do
      host!()
      {agent, runtime} = native!(a)
      failed!(runtime)
      view = dm(conn, a, agent)

      assert text(view, "#agent-start-status") == "#{agent.name} didn't start."
      assert has_element?(view, "#agent-start .hero-x-circle-solid.text-error")
      assert has_element?(view, "#agent-start-retry.btn-primary", "Retry")
      assert has_element?(view, "#agent-start-another", "Choose another way")
      refute has_element?(view, "#compose-form")

      view |> element("#agent-start-retry") |> render_click()
      assert text(view, "#agent-start-status") == "#{agent.name} is starting…"
    end

    test "Choose another way is hidden when the failed way is the only one", %{
      conn: conn,
      admin: a
    } do
      {agent, runtime} = native!(a)
      failed!(runtime)
      view = dm(conn, a, agent)

      assert has_element?(view, "#agent-start-retry")
      refute has_element?(view, "#agent-start-another")
    end

    test "a member sees didn't start alone, and a forged Retry is refused", %{
      conn: conn,
      admin: a,
      member: m
    } do
      {agent, runtime} = native!(a)
      runtime = failed!(runtime)
      view = dm(conn, m, agent)

      assert text(view, "#agent-start-status") == "#{agent.name} didn't start."
      refute has_element?(view, "#agent-start-retry")
      refute has_element?(view, "#agent-start-another")

      render_hook(view, "agent_start_retry", %{})
      assert render(view) =~ "Only someone who can connect #{agent.name} can retry it."
      assert Repo.reload!(runtime).metadata == runtime.metadata
      assert StartState.of(agent) == :startfail
    end
  end

  describe "a start that outlasts the start limit (task 01a29e5b)" do
    defp observe!(agent, state, detail) do
      :ok =
        Reconciler.agent_state(self(), %{
          "agent_id" => agent.id,
          "state" => state,
          "detail" => detail
        })
    end

    # The runtime's own join through the real channel, as an engine that is up does it.
    defp join!(runtime) do
      {:ok, _reply, socket} =
        PlatformWeb.RuntimeSocket
        |> socket("runtime:#{runtime.runtime_id}", %{
          runtime_id: runtime.runtime_id,
          runtime_pk: runtime.id,
          agent_id: runtime.agent_id
        })
        |> subscribe_and_join(
          PlatformWeb.RuntimeChannel,
          "runtime:#{runtime.runtime_id}",
          %{}
        )

      socket
    end

    test "the open pages leave Didn't start by themselves once the agent is up", %{
      conn: conn,
      admin: a
    } do
      host!()
      {agent, runtime} = native!(a)
      observe!(agent, "starting", "waiting_for_burrow")

      dm = dm(conn, a, agent)
      {:ok, list, _html} = live(as(conn, a), ~p"/control/#{agent.slug}")
      row = "#agent-row-#{agent.slug}"
      assert text(dm, "#agent-start-status") == "#{agent.name} is starting…"
      assert has_element?(list, "#{row} [data-role=row-tag]", "· Starting…")

      # The limit passes while the start still waits: each page's own timer fires.
      failed!(runtime)
      for view <- [dm, list], do: send(view.pid, {:agent_start_limit, agent.id})
      assert text(dm, "#agent-start-status") == "#{agent.name} didn't start."
      assert has_element?(list, "#{row} [data-role=row-tag]", "· Didn't start")

      # Burrow answers, the engine starts and joins. Nobody touches the pages.
      observe!(agent, "running", nil)
      join!(runtime)

      assert text(dm, "#agent-start-status[role=status]") == "#{agent.name} is ready."
      assert has_element?(dm, "#compose-form")
      refute has_element?(dm, "#agent-start-retry")
      assert has_element?(list, "#{row}[data-row-state=running] .bg-success")
      refute has_element?(list, "#{row} [data-role=row-tag]")
      refute has_element?(list, "#{row}-retry")
      refute render(list) =~ "Didn&#39;t start"
    end
  end

  # ── The Agents list ─────────────────────────────────────────────────

  describe "Agents list rows" do
    test "an admin's legacy row: Not connected yet + Connect, into B-choose, owned on connect", %{
      conn: conn,
      admin: a
    } do
      agent = legacy!(a)
      imported = import!()
      {:ok, view, _html} = live(as(conn, a), ~p"/control")

      assert has_element?(
               view,
               "#agent-row-#{agent.slug} [data-role=row-tag]",
               "· Not connected yet"
             )

      refute has_element?(view, "#agent-row-#{agent.slug} .bg-success")
      refute has_element?(view, "#agent-row-#{imported.slug}-connect")
      refute has_element?(view, "#agent-row-#{imported.slug}[data-row-state=unconnected]")

      view |> element("#agent-row-#{agent.slug}-connect") |> render_click()
      assert has_element?(view, "#character-connect-strip", agent.name)
      view |> form("#character-connect-form", %{"way" => "federate"}) |> render_submit()

      [runtime] = Repo.all(from(r in AgentRuntime, where: r.agent_id == ^agent.id))
      assert runtime.owner_user_id == a.id
      # A federated runtime waits on the person to run it (stage 4).
      assert StartState.of(Repo.reload!(agent)) == :unconnected

      {:ok, view, _html} = live(as(conn, a), ~p"/control")

      assert has_element?(
               view,
               "#agent-row-#{agent.slug} [data-role=row-tag]",
               "· Not connected yet"
             )
    end

    test "a member sees the row's words only; ?connect=1 opens nothing", %{
      conn: conn,
      admin: a,
      member: m
    } do
      agent = legacy!(a)
      {:ok, view, _html} = live(as(conn, m), ~p"/control")

      assert has_element?(
               view,
               "#agent-row-#{agent.slug} [data-role=row-tag]",
               "· Not connected yet"
             )

      refute has_element?(view, "#agent-row-#{agent.slug}-connect")

      {:ok, view, _html} = live(as(conn, m), ~p"/control/#{agent.slug}?connect=1")
      refute has_element?(view, "#character-connect")
    end

    test "Didn't start + Retry for the owner; a member's forged Retry is refused", %{
      conn: conn,
      admin: a,
      member: m
    } do
      {agent, runtime} = native!(a)
      runtime = failed!(runtime)

      {:ok, view, _html} = live(as(conn, m), ~p"/control")
      assert has_element?(view, "#agent-row-#{agent.slug} [data-role=row-tag]", "· Didn't start")
      refute has_element?(view, "#agent-row-#{agent.slug}-retry")
      render_hook(view, "agent_start_retry", %{"agent_id" => agent.id})
      assert Repo.reload!(runtime).metadata == runtime.metadata

      {:ok, view, _html} = live(as(conn, a), ~p"/control")
      view |> element("#agent-row-#{agent.slug}-retry", "Retry") |> render_click()
      assert has_element?(view, "#agent-row-#{agent.slug} [data-role=row-tag]", "· Starting…")
    end
  end
end
