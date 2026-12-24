defmodule PlatformWeb.ConnectAiLeaveCreditsTest do
  @moduledoc """
  A Codex agent's way from agent credits to ChatGPT on `/setup/connect-ai`, and
  what core does with an agent that still runs on its old credits login (task
  01a2a006). The agent host is a stand-in that hands every push to the test.

  Mutants these name:

    * M13 "Connected to ChatGPT" on `running` alone -> P1 and P4
      (`ConnectAiLiveTest`), P2;
    * M14 count the old credits login as a connection -> P2;
    * M15 count a host without the field as not connected -> P3 (there);
    * M16 call an own API key ChatGPT -> P4 (there);
    * M17 drop the restart of an agent switched while its host was away -> P6;
    * M18 restart without asking whether the agent is on credits -> P6;
    * M19 keep any word a host sends -> P7 (`CodexDeviceLoginTest`);
    * M20 restart also an agent core has just started -> "exactly one restart";
    * M21 restart on every converge or report -> "exactly one restart".
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.LeaveCreditsFixtures

  alias Platform.AgentHost
  alias Platform.AgentHost.{Condition, Reconciler}
  alias Platform.Agents.{Burrow, NativeAgents}
  alias Platform.Repo

  @code %{
    "detail" => "device_code",
    "login" => %{
      "step" => "device_code",
      "url" => "https://auth.openai.com/codex/device",
      "code" => "FAKE-1234"
    }
  }
  @late %{"login_kind" => "relay"}
  @reasons ~w(logout_failed config_unreadable config_is_a_link config_multiline_text config_not_written)

  setup %{conn: conn} do
    %{admin: admin} = context = leave_credits_setup()
    Map.put(context, :conn, init_test_session(conn, current_user_id: admin.id))
  end

  # Burrow on credits with Codex, and running.
  defp credits_burrow!(admin) do
    {agent, key} = running_credits_agent!(admin, "fake-gpt", "Burrow")
    assert agent.id == Burrow.get().id
    {agent, key}
  end

  defp page(conn) do
    {:ok, view, _html} = live(conn, "/setup/connect-ai")
    view
  end

  defp choose_chatgpt(view), do: render_change(view, "select", %{"provider" => "codex"})
  defp shown(view), do: view |> tap(&:sys.get_state(&1.pid)) |> render()
  defp code?(view), do: shown(view) =~ "FAKE-1234"

  # A host that goes away and comes back; its inventory is the test's to send.
  defp host_reconnects! do
    host_leaves!()
    host_joins!()
  end

  defp host_leaves! do
    old = Reconciler.host_pid()
    ref = Process.monitor(old)
    send(old, :stop)
    assert_receive {:DOWN, ^ref, :process, ^old, _reason}
  end

  defp inventory!(host, observations),
    do: :ok = Reconciler.inventory(host, %{"profile" => "contained", "agents" => observations})

  defp running(agent, extra),
    do: Map.merge(%{"agent_id" => agent.id, "state" => "running"}, extra)

  test "P2 a credits agent whose owner chooses ChatGPT is asked to sign in",
       %{conn: conn, admin: admin} do
    {agent, _key} = credits_burrow!(admin)
    view = page(conn)
    choose_chatgpt(view)
    assert_off_credits(agent)

    # The first report can still be of the process before the click.
    for {state, extra} <- [{"running", @late}, {"starting", %{}}] do
      report!(agent, state, extra)
      html = shown(view)
      refute html =~ "is connected"
      refute html =~ "Connected to ChatGPT"
      assert html =~ "Sign in to ChatGPT."
      assert html =~ "Getting a fresh code..."
      assert html =~ "Waiting for sign-in..."
    end

    report!(agent, "needs_login", @code)
    assert code?(view)

    report!(agent, "running", %{"login_kind" => "chatgpt"})
    assert shown(view) =~ "Connected to ChatGPT"
  end

  test "P5 opening the page changes nothing for a credits agent, and does not name ChatGPT",
       %{conn: conn, admin: admin} do
    {agent, key} = credits_burrow!(admin)
    report!(agent, "running", @late)

    html = conn |> page() |> shown()
    assert html =~ "Burrow is connected."
    refute html =~ "Connected to ChatGPT"
    assert_on_credits(agent, key)
    assert pushed_starts(agent) == []
  end

  test "P8 a stopped credits agent whose owner chooses ChatGPT starts without credits",
       %{conn: conn, admin: admin} do
    {agent, _key} = credits_burrow!(admin)
    report!(agent, "stopped")
    view = page(conn)
    choose_chatgpt(view)

    assert pushed_starts(agent) == [{"agent.restart", %{}}]
    report!(agent, "needs_login", @code)
    assert code?(view)
  end

  describe "exactly one restart after the click" do
    test "a late report of the old login starts nothing again, whatever is asked after it",
         %{conn: conn, admin: admin} do
      {agent, _key} = credits_burrow!(admin)
      view = page(conn)
      choose_chatgpt(view)
      report!(agent, "running", @late)

      # The owner looks again, clicks again, and something converges every agent.
      _ = page(conn)
      choose_chatgpt(view)
      :ok = AgentHost.start_agent(Repo.reload!(agent))
      :ok = Reconciler.converge(:all)
      report!(agent, "needs_login", @code)
      assert code?(view)
      report!(agent, "running", @late)

      assert pushed_starts(agent) == [{"agent.restart", %{}}]
    end

    test "nor does an inventory made before the click and read after it",
         %{conn: conn, admin: admin} do
      {agent, _key} = credits_burrow!(admin)
      view = page(conn)
      host = host_reconnects!()
      choose_chatgpt(view)
      inventory!(host, [running(agent, @late)])
      report!(agent, "needs_login", @code)
      assert code?(view)

      assert pushed_starts(agent) == [{"agent.restart", %{}}]
    end
  end

  describe "P6 an agent switched while its host was away" do
    test "is restarted once when the host is back, without credits", %{admin: admin} do
      {agent, _key} = credits_burrow!(admin)
      host_leaves!()
      {:ok, :left, _} = NativeAgents.leave_credits(agent)

      inventory!(host_joins!(), [running(agent, @late)])
      assert pushed_starts(agent) == [{"agent.restart", %{}}]

      # Its own sign-in is not disturbed by the next reconnect.
      inventory!(host_reconnects!(), [
        Map.merge(%{"agent_id" => agent.id, "state" => "needs_login"}, @code)
      ])

      assert pushed_starts(agent) == []
    end

    test "and so is one that was stuck when its host was updated; its page asks to sign in",
         %{conn: conn, admin: admin} do
      {agent, _key} = credits_burrow!(admin)
      {:ok, :left, _} = NativeAgents.leave_credits(agent)

      # The older host says only that it runs.
      report!(agent, "running")
      view = page(conn)
      assert shown(view) =~ "Burrow is connected."
      assert pushed_starts(agent) == []

      # The updated host's daemon joins and has worked out the login.
      host = host_reconnects!()
      inventory!(host, [running(agent, @late)])
      html = shown(view)
      refute html =~ "is connected"
      assert html =~ "Sign in to ChatGPT."
      assert pushed_starts(agent) == [{"agent.restart", %{}}]

      report!(agent, "needs_login", @code)
      assert code?(view)
    end

    test "but never one on credits, on another login, meant to be stopped, or of an older host",
         %{admin: admin} do
      {on_credits, _key} = running_credits_agent!(admin, "fake-gpt")
      {:ok, own, runtime} = NativeAgents.create(admin.id, %{name: "Wren", harness: "codex"})
      {:ok, runtime} = NativeAgents.set_desired_state(runtime, "running")

      for kind <- ["chatgpt", "api_key", "unknown", nil] do
        extra = if kind, do: %{"login_kind" => kind}, else: %{}
        inventory!(host_reconnects!(), [running(on_credits, @late), running(own, extra)])
        assert {kind, pushed_starts(own)} == {kind, []}
        assert {kind, pushed_starts(on_credits)} == {kind, []}
      end

      {:ok, _} = NativeAgents.set_desired_state(runtime, "stopped")
      inventory!(host_reconnects!(), [running(own, @late)])
      assert pushed_starts(own) == []
    end
  end

  describe "an agent whose old credits login could not be removed" do
    test "every reason shows the one sentence, never the reason itself",
         %{conn: conn, admin: admin} do
      {:ok, agent, runtime} = NativeAgents.create(admin.id, %{name: "Burrow", harness: "codex"})
      {:ok, _} = NativeAgents.set_desired_state(runtime, "running")

      sentence =
        "Burrow can't start because its old Burrow credits login couldn't be removed. " <>
          "Ask whoever runs this install for help."

      for reason <- @reasons do
        report!(agent, "crashed", %{"detail" => "credits_login_left: #{reason}"})
        assert AgentHost.status(agent).detail == "credits_login_left: #{reason}"

        connect_ai = conn |> page() |> element("#connect-ai-failed") |> render() |> words()
        assert connect_ai =~ sentence

        {:ok, view, html} = live(conn, "/control/#{agent.slug}")
        condition = view |> element("#native-agent-condition") |> render() |> words()
        assert condition =~ "Burrow can't start because its old Burrow credits login"
        assert condition =~ "Ask whoever runs this install for help."

        {:ok, list, list_html} = live(conn, "/control")

        assert has_element?(
                 list,
                 "#agent-row-#{agent.slug} [data-role=row-tag]",
                 "Can't start"
               )

        for text <- [connect_ai, words(html), words(list_html)],
            shown <- [reason, "credits_login_left"],
            do: refute(text =~ shown)
      end
    end

    test "another crash still shows today's line, and only a crash is this condition",
         %{conn: conn, admin: admin} do
      {:ok, agent, _runtime} = NativeAgents.create(admin.id, %{name: "Burrow", harness: "codex"})
      report!(agent, "crashed", %{"detail" => "the agent kept exiting"})

      assert conn |> page() |> element("#connect-ai-failed") |> render() |> words() =~
               "Burrow stopped unexpectedly while starting."

      assert Condition.of(%{state: :crashed, detail: "credits_login_left"}) ==
               {:credits_login_left, nil}

      assert Condition.of(%{state: :crashed, detail: "credits_login_leftover"}) == nil
      assert Condition.of(%{state: :starting, detail: "credits_login_left: logout_failed"}) == nil
    end
  end

  defp words(html) do
    html |> LazyHTML.from_fragment() |> LazyHTML.text() |> String.split() |> Enum.join(" ")
  end
end
