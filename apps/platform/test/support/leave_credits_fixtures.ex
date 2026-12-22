defmodule Platform.LeaveCreditsFixtures do
  @moduledoc """
  For tests of leaving agent credits (task 01a29eec): credits agents, an agent
  host and a gateway that tell the test what reached them, and relay calls as an
  engine makes them. Callers are `async: false`. All keys are fake.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]
  import Phoenix.ConnTest
  import Platform.AgentUsageFixtures
  import Plug.Conn, only: [put_req_header: 3]

  alias Platform.AgentHost
  alias Platform.AgentHost.{FakeHost, Reconciler}
  alias Platform.Agents.{Character, NativeAgents, StartState}
  alias Platform.Hosting.AgentGuard
  alias Platform.Hosting.AgentUsage.RelayKey
  alias Platform.Repo
  alias Platform.Vault

  @endpoint PlatformWeb.Endpoint

  @own_key "sk-ant-api03-" <> String.duplicate("a", 60)
  @anthropic_routes [
    {:post, "/api/agents/llm/v1/messages"},
    {:post, "/api/agents/llm/v1/messages/count_tokens"},
    {:get, "/api/agents/llm/v1/models"}
  ]
  @codex_route {:post, "/api/agents/llm/openai/v1/responses"}
  @routes @anthropic_routes ++ [@codex_route]

  def own_key, do: @own_key
  def anthropic_routes, do: @anthropic_routes
  def codex_route, do: @codex_route
  def routes, do: @routes

  @doc """
  A hosted install with credits on, a host and a gateway. Returns `%{admin: _}`.
  Each push to the host reaches the test as `{:agent_host_push, event,
  payload}`, each gateway call as `{:gateway_call, path}`.
  """
  def leave_credits_setup(_context \\ %{}) do
    put_env!(:agent_host_token, "agent-host-token-01a29eec")
    test_pid = self()

    Req.Test.stub(PlatformWeb.AgentLlmRelayController, fn conn ->
      send(test_pid, {:gateway_call, conn.request_path})

      Req.Test.json(conn, %{
        "type" => "message",
        "content" => [],
        "usage" => %{"input_tokens" => 2000, "output_tokens" => 1000}
      })
    end)

    host_joins!()
    credits_on!()
    %{admin: Platform.TenancyFixtures.root_admin!()}
  end

  def put_env!(key, value) do
    previous = Application.fetch_env(:platform, key)
    Application.put_env(:platform, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:platform, key, old)
        :error -> Application.delete_env(:platform, key)
      end
    end)
  end

  @doc """
  An agent host that forwards every push to the test and answers a Claude
  sign-in as `FakeHost.claude_login_reply/3` does, in `sign_in!/1`'s mode. On a
  good code it first reports the agent running, as the real host restarts the
  agent with its old environment before it answers.
  """
  def host_joins! do
    test_pid = self()
    host = spawn_link(fn -> host_loop(test_pid, :ok) end)

    :ok =
      Reconciler.host_joined(host, %{"profile" => "contained", "features" => ["claude_login"]})

    host
  end

  @doc "The host goes away, comes back and reports `agents` stopped."
  def host_rejoins!(agents) do
    old = Reconciler.host_pid()
    ref = Process.monitor(old)
    send(old, :stop)
    assert_receive {:DOWN, ^ref, :process, ^old, _reason}
    host = host_joins!()

    :ok =
      Reconciler.inventory(host, %{
        "profile" => "contained",
        "agents" => for(a <- agents, do: %{"agent_id" => a.id, "state" => "stopped"})
      })
  end

  @doc "How the host answers a good code: `:ok`, `:no_subscription` or `:timeout`."
  def sign_in!(mode), do: send(Reconciler.host_pid(), {:sign_in, mode})

  defp host_loop(test_pid, mode) do
    receive do
      :stop ->
        :ok

      {:sign_in, mode} ->
        host_loop(test_pid, mode)

      {:sync, from, ref} ->
        send(from, {:synced, ref})
        host_loop(test_pid, mode)

      {:agent_host_push, event, payload} = push ->
        send(test_pid, push)

        if String.starts_with?(event, "agent.claude_log"),
          do: answer_sign_in(event, payload, mode)

        host_loop(test_pid, mode)
    end
  end

  defp answer_sign_in(event, %{"agent_id" => id, "ref" => ref} = payload, mode) do
    reply = FakeHost.claude_login_reply(event, payload, mode)

    if event == "agent.claude_login_code" and reply["result"] == "ok",
      do: Reconciler.agent_state(self(), %{"agent_id" => id, "state" => "running"})

    if reply do
      PlatformWeb.AgentHostChannel.handle_in(
        "agent.claude_login",
        Map.merge(%{"ref" => ref, "agent_id" => id}, reply),
        %Phoenix.Socket{}
      )
    end
  end

  @doc "Every start or restart pushed for `agent` so far, oldest first."
  def pushed_starts(agent) do
    # The host forwards in order, so after its answer nothing is under way.
    ref = make_ref()
    send(Reconciler.host_pid(), {:sync, self(), ref})
    assert_receive {:synced, ^ref}, 3_000
    take_starts(agent.id)
  end

  defp take_starts(id) do
    receive do
      {:agent_host_push, event, %{"agent_id" => ^id, "env" => env}} ->
        [{event, env} | take_starts(id)]
    after
      0 -> []
    end
  end

  @doc "A credits agent that is not a character, on `model`, and running. `{agent, key}`."
  def running_credits_agent!(admin, model \\ "fake-claude", name \\ nil) do
    name = name || "Wren #{System.unique_integer([:positive])}"

    {:ok, agent, _runtime} =
      NativeAgents.create(admin.id, %{name: name, usage: :metered, model: model})

    on_exit(fn -> AgentGuard.clear(agent.id) end)
    agent = Repo.reload!(agent)
    key = start!(agent)
    report!(agent, "running")
    {Repo.reload!(agent), key}
  end

  def credits_on!, do: link_codex!()
  def credits_off!, do: link!(%{agent_credits: false}, %{})

  def credits_character!(admin, model \\ "fake-claude") do
    {:ok, %{agent: agent}} =
      Character.create(
        %{Character.new("scout") | n: "Wren #{System.unique_integer([:positive])}"},
        admin,
        way: {:native, :metered, model}
      )

    on_exit(fn -> AgentGuard.clear(agent.id) end)
    Repo.reload!(agent)
  end

  # Start it for real; the relay key its process holds.
  def start!(agent) do
    :ok = AgentHost.start_agent(agent)
    env = pushed_env("agent.start", agent)
    key = relay_key(env)
    works? = match?({:ok, _}, RelayKey.verify(key))
    assert works?, "the credits agent was started without a working relay key"
    key
  end

  # Stopped before it ever connected, which is when its page offers Connect.
  def start_and_stop!(agent) do
    key = start!(agent)
    :ok = AgentHost.stop_agent(Repo.reload!(agent))
    report!(agent, "stopped")
    assert StartState.of(Repo.reload!(agent)) == :unconnected
    key
  end

  @doc "The host reports `agent` in `state`."
  def report!(agent, state, extra \\ %{}) do
    payload = Map.merge(%{"agent_id" => agent.id, "state" => state}, extra)
    :ok = Reconciler.agent_state(Reconciler.host_pid(), payload)
  end

  def pushed_env(event, %{id: id}) do
    receive do
      {:agent_host_push, ^event, %{"agent_id" => ^id, "env" => env}} -> env
    after
      3_000 -> flunk("no #{event} reached the agent host")
    end
  end

  # The names only on a failure, never a key.
  def assert_off_credits(agent) do
    refute Map.has_key?(Repo.reload!(agent).metadata, "usage")
    refute relay_key_stored?(agent)
  end

  @doc "Still on credits, on the same model, and `key` still works on its route."
  def assert_on_credits(agent, key) do
    usage = Repo.reload!(agent).metadata["usage"]
    assert usage["mode"] == "metered"
    assert usage["model"] == agent.metadata["usage"]["model"]

    route = if usage["model"] == "fake-gpt", do: @codex_route, else: hd(@anthropic_routes)
    assert %{status: 200, gateway_calls: [_one]} = relay(route, key)
    AgentGuard.clear(agent.id)
  end

  @doc "The relay key in a start environment, or nil."
  def relay_key(env), do: env["CODEX_RELAY_KEY"] || env["ANTHROPIC_API_KEY"]

  def relay_key_stored?(agent),
    do: Enum.any?(Vault.list(scope: {:agent, agent.id}), &(&1.slug == RelayKey.slug()))

  def own_key_in_vault!(agent) do
    {:ok, _} =
      Vault.put("anthropic-api-key", :api_key, @own_key,
        scope: {:agent, agent.id},
        provider: "anthropic",
        name: "Anthropic API key"
      )
  end

  def assert_refused_everywhere(key) do
    for {_method, path} = route <- @routes do
      answer = relay(route, key)
      assert {path, answer.status} == {path, 401}
      assert answer.gateway_calls == []

      if route == @codex_route,
        do: assert(answer.body["error"]["code"] == "invalid_api_key"),
        else: assert(answer.body["error"]["message"] == "Invalid relay key.")
    end
  end

  # One call as an engine makes it, and the gateway calls it caused.
  def relay({method, path}, key) do
    conn = put_req_header(build_conn(), "x-api-key", key)

    body = %{"model" => "any", "max_tokens" => 10, "messages" => [], "input" => []}

    conn =
      case method do
        :get ->
          get(conn, path)

        :post ->
          conn
          |> put_req_header("content-type", "application/json")
          |> post(path, Jason.encode!(body))
      end

    %{status: conn.status, body: decoded(conn.resp_body), gateway_calls: gateway_calls()}
  end

  defp decoded(body) do
    case Jason.decode(body) do
      {:ok, map} -> map
      _ -> body
    end
  end

  defp gateway_calls do
    receive do
      {:gateway_call, path} -> [path | gateway_calls()]
    after
      0 -> []
    end
  end
end
